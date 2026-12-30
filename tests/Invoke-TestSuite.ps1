#Requires -Version 7.0
<#
.SYNOPSIS
    Automated verification suite for Undervolty (no Administrator privileges required).
    Validates PowerShell AST syntax, portability (zero personal paths), SmuCtl CLI (all-core bench,
    single-core bench, pulse, SMT-off pinning), Dual-CCD x2APIC WHEA attribution, X3D auto thermal
    clamping, Multi-Vendor BIOS guide generation, Express & Quick simulated E2E runs, Killer-First
    Phase 4 stage ordering, Overnight Fast-Fail pre-screen, non-zero BIOS CO & Refine mode,
    two-process crash-reboot recovery, Phase 0 RAM gate & coMax ceiling guards, Pre-Flight System
    Doctor, Boot Overclock status, and Live Web Control Center self-test — with zero repo pollution.
#>
[CmdletBinding()]
param(
    [switch]$SkipLiveBench
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repoRoot 'scripts\lib\Config.ps1')
. (Join-Path $repoRoot 'scripts\lib\QrCode.ps1')
. (Join-Path $repoRoot 'scripts\lib\SmuBridge.ps1')
. (Join-Path $repoRoot 'scripts\lib\Watchdog.ps1')
. (Join-Path $repoRoot 'scripts\lib\StressRunners.ps1')
. (Join-Path $repoRoot 'scripts\lib\ReportGenerator.ps1')
. (Join-Path $repoRoot 'scripts\lib\Telemetry.ps1')
. (Join-Path $repoRoot 'scripts\lib\ProfileVault.ps1')
. (Join-Path $repoRoot 'scripts\lib\SiliconIntelligence.ps1')
. (Join-Path $repoRoot 'scripts\lib\HardwareAdvisor.ps1')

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

# ==============================================================================
# 1. PowerShell AST Syntax Validation (All Scripts Including v2 Additions)
# ==============================================================================
Write-Host "=== 1. PowerShell AST Syntax Validation ===" -ForegroundColor Cyan
$psFiles = @(Get-ChildItem -Path (Join-Path $repoRoot 'scripts'), (Join-Path $repoRoot 'tests') -Filter '*.ps1' -Recurse)
$requiredScripts = @(
    'Test-SystemDoctor.ps1',
    'Install-BootOverclock.ps1',
    'Start-WebDashboard.ps1',
    'Open-DashboardOnLogon.ps1',
    'Show-MenuBanner.ps1',
    'Submit-Telemetry.ps1',
    'Manage-Profiles.ps1',
    'Start-OverclockFinder.ps1',
    'Setup-Environment.ps1',
    'Configure-AutoLogon.ps1',
    'Restore-SystemSettings.ps1',
    'Show-Status.ps1'
)
$foundNames = @($psFiles | ForEach-Object { $_.Name })
foreach ($req in $requiredScripts) {
    Assert-True ($foundNames -contains $req) "Required script exists: $req"
}
$badCStyleCmds = [System.Collections.Generic.List[string]]::new()
foreach ($f in $psFiles) {
    $tokens = $null
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
    Assert-True ($errs.Count -eq 0) "Valid PowerShell syntax: $($f.Name)"
    $cStyleNodes = @($ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -and ($n.GetCommandName() -in @('/*', '//'))
    }, $true))
    foreach ($cn in $cStyleNodes) {
        $badCStyleCmds.Add("$($f.Name):$($cn.Extent.StartLineNumber)")
    }
}
Assert-True ($badCStyleCmds.Count -eq 0) "Zero invalid C-style /* or // comment commands in PowerShell AST (hits=$($badCStyleCmds -join ','))"

# ==============================================================================
# 2. Portability Audit (Zero Personal Paths Anywhere in Public Repo Files)
# ==============================================================================
Write-Host "`n=== 2. Portability Audit (Zero Personal Paths) ===" -ForegroundColor Cyan
$portableFiles = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
foreach ($rel in @('config\config.json', 'README.md', 'Run-Undervolty.bat')) {
    $p = Join-Path $repoRoot $rel
    if (Test-Path $p) { $portableFiles.Add((Get-Item $p)) }
}
foreach ($dirRel in @('docs', 'scripts', 'cloud')) {
    $dp = Join-Path $repoRoot $dirRel
    if (Test-Path $dp) {
        foreach ($fi in (Get-ChildItem -Path $dp -File -Recurse)) {
            if ($fi.FullName -match '[\\/](\.cloudflare|\.wrangler|node_modules)[\\/]') { continue }
            $portableFiles.Add($fi)
        }
    }
}
$personalPathHits = [System.Collections.Generic.List[string]]::new()
$personalRegex = 'Users[\\/]+danie|\\bdanie\\b|daniel\.kaspo|kasprofessional'
foreach ($fi in $portableFiles) {
    $raw = Get-Content -Path $fi.FullName -Raw -ErrorAction SilentlyContinue
    if ($null -ne $raw -and $raw -imatch $personalRegex) {
        $personalPathHits.Add($fi.FullName.Substring($repoRoot.Length + 1))
    }
}
Assert-True ($personalPathHits.Count -eq 0) "Zero personal path/email references across config, README, docs, launcher, scripts, and cloud (hits=$($personalPathHits -join ', '))"

$rawConfigJson = Get-Content -Path (Join-Path $repoRoot 'config\config.json') -Raw | ConvertFrom-Json
Assert-True ([string]::IsNullOrEmpty([string](Get-Prop $rawConfigJson.tools 'fallbackYCruncherDir' ''))) "config.json fallbackYCruncherDir is empty/portable"
Assert-True ([string]::IsNullOrEmpty([string](Get-Prop $rawConfigJson.tools 'fallbackPrime95Dir' ''))) "config.json fallbackPrime95Dir is empty/portable"

# Pure ASCII check on Run-Undervolty.bat (prevents Windows cmd.exe CP437/CP1252 mojibake)
$batBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'Run-Undervolty.bat'))
$nonAsciiBat = @($batBytes | Where-Object { $_ -gt 127 }).Count
Assert-True ($nonAsciiBat -eq 0) "Run-Undervolty.bat is 100% pure ASCII (nonAsciiBytes=$nonAsciiBat)"

# ==============================================================================
# 3. Config Profiles, Affinity, Watchdog & Dual-CCD x2APIC WHEA Unit Tests
# ==============================================================================
Write-Host "`n=== 3. Config, Affinity, Dual-CCD x2APIC & Watchdog Unit Tests ===" -ForegroundColor Cyan
$cfg = Get-UndervoltConfig -ProfileName Quick
$cfgExpress = Get-UndervoltConfig -ProfileName Express
$cfgStandard = Get-UndervoltConfig -ProfileName Standard
$cfgOvernight = Get-UndervoltConfig -ProfileName Overnight
$cfgFullWeek = Get-UndervoltConfig -ProfileName FullWeek

Assert-True ($cfg.Safety.safetyBufferCo -eq 1) "Base Enthusiast safetyBufferCo == 1"
Assert-True ($cfgExpress.EffectiveSafetyBufferCo -eq 2 -and (-not $cfgExpress.IncludeCinebench)) "Express profile uses +2 safety buffer and skips Cinebench"
Assert-True ($cfgStandard.EffectiveSafetyBufferCo -eq 2 -and (-not $cfgStandard.IncludeCinebench)) "Standard profile uses +2 safety buffer and skips Cinebench"
Assert-True ($cfgOvernight.EffectiveSafetyBufferCo -eq 1 -and (-not $cfgOvernight.IncludeCinebench)) "Overnight profile uses +1 safety buffer and skips Cinebench"
Assert-True ($cfgFullWeek.EffectiveSafetyBufferCo -eq 1 -and (-not $cfgFullWeek.IncludeCinebench) -and (-not $cfg.IncludeCinebench)) "FullWeek & Quick profiles default includeCinebench to false (Session-0 safe; +1 safety buffer on FullWeek)"

# Verify nominal profile duration math (matching Update-RunProgress) stays genuinely fast: Express <= 40m, Standard <= 160m on 6C & 8C
function Measure-NominalProfileMinutes {
    param([Parameter(Mandatory)]$ProfileCfg, [int]$PhysCores = 6)
    $p = $ProfileCfg.Profile
    $cbOn = [bool]$ProfileCfg.IncludeCinebench
    $allCoreSec = [int](Get-Prop $p 'baselineAllCoreBenchSec' 8)
    $microSec = [int](Get-Prop $p 'baselineMicroBenchSec' 5)
    $cbBase = if ($cbOn) { [Math]::Max(1, [int](Get-Prop $p 'baselineCinebenchRepeats' 1)) * 180 } else { 0 }
    $cbFin  = if ($cbOn) { [Math]::Max(1, [int](Get-Prop $p 'finalCinebenchRepeats' 1)) * 180 } else { 0 }
    $p0 = [int](Get-Prop $p 'baselineRamGateYcruncherSec' 30) + [int](Get-Prop $p 'baselineRamGatePrime95Sec' 30) + $allCoreSec + ($PhysCores * $microSec) + 20 + $cbBase
    $p1 = if ([bool](Get-Prop $ProfileCfg.PboSweep 'enabled' $false)) { @($ProfileCfg.PboSweep.limitCandidates).Count * ([int](Get-Prop $p 'pboSweepBenchSec' 15) + 8) } else { 0 }
    $bsGran = [Math]::Max(1, [int](Get-Prop $p 'binarySearchStepGranularity' 2))
    $estProbes = if ($bsGran -ge 5) { 3.0 } elseif ($bsGran -ge 4) { 3.5 } else { 4.5 }
    $canarySec = [Math]::Max(0, [int](Get-Prop $ProfileCfg.Safety 'preStressCanarySec' 2))
    $bsKizSec = [int](Get-Prop $p 'binarySearchYcruncherSec' 60)
    $bsKagRaw = Get-Prop $p 'binarySearchYcruncherKagariSec' $null
    $bsKagSec = if ($null -ne $bsKagRaw) { [Math]::Max(0, [int]$bsKagRaw) } else { [Math]::Max(8, [int][Math]::Floor($bsKizSec * 0.4)) }
    $p2 = $PhysCores * $estProbes * ($canarySec + $bsKagSec + $bsKizSec + [int](Get-Prop $p 'binarySearchPrime95Sec' 60) + [int](Get-Prop $p 'binarySearchPulseSec' 30))
    $p3 = $PhysCores * 4.0 * [int](Get-Prop $p 'perfCurveBenchSec' 5)
    $p4 = $PhysCores * ([int](Get-Prop $p 'deepYcruncherKagariSec' 180) + [int](Get-Prop $p 'deepYcruncherKizunaSec' 180) + [int](Get-Prop $p 'deepPrime95SseSec' 180) + [int](Get-Prop $p 'deepPrime95Avx2Sec' 120) + [int](Get-Prop $p 'deepPulseSec' 120))
    $partialCnt = if ($PhysCores -gt 8) { 6 } else { 4 }
    $p5 = [int](Get-Prop $p 'combinedAllCoreYcruncherSec' 300) + [int](Get-Prop $p 'combinedAllCorePrime95Sec' 300) + ($partialCnt * [int](Get-Prop $p 'combinedPartialLoadSecEach' 90)) + ($PhysCores * [int](Get-Prop $p 'combinedPerCoreCycleSec' 120)) + [int](Get-Prop $p 'combinedCliffDropSec' 30)
    $p6 = [double](Get-Prop $p 'soakTotalHours' 0.5) * 3600.0
    $p7 = $allCoreSec + ($PhysCores * $microSec) + 20 + $cbFin
    return [Math]::Round(($p0 + $p1 + $p2 + $p3 + $p4 + $p5 + $p6 + $p7) / 60.0, 1)
}
$expMin6 = Measure-NominalProfileMinutes -ProfileCfg $cfgExpress -PhysCores 6
$expMin8 = Measure-NominalProfileMinutes -ProfileCfg $cfgExpress -PhysCores 8
$stdMin6 = Measure-NominalProfileMinutes -ProfileCfg $cfgStandard -PhysCores 6
$stdMin8 = Measure-NominalProfileMinutes -ProfileCfg $cfgStandard -PhysCores 8
Assert-True ($expMin6 -ge 15.0 -and $expMin6 -le 40.0 -and $expMin8 -le 40.0) "Express nominal duration is genuinely ~25-35m (6C=${expMin6}m, 8C=${expMin8}m <= 40m)"
Assert-True ($stdMin6 -ge 60.0 -and $stdMin6 -le 160.0 -and $stdMin8 -le 160.0) "Standard nominal duration is genuinely ~1.8-2.5h (6C=${stdMin6}m, 8C=${stdMin8}m <= 160m)"

# Verify Phase 0 RAM gate runs VT3 first and does not starve VT3 on 20s Express runs (perTestSec <= 10, floor == 8)
$orchSrc = Get-Content -Path (Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1') -Raw
$ycRunnerSrc = Get-Content -Path (Join-Path $repoRoot 'scripts\lib\StressRunners.ps1') -Raw
$expRamSec = [int]$cfgExpress.Profile.baselineRamGateYcruncherSec
$expMaxTests = [Math]::Max(1, [int][Math]::Floor($expRamSec / 8))
$expPerTest = [Math]::Max(8, [int][Math]::Floor($expRamSec / [Math]::Min(2, $expMaxTests)))
Assert-True ($ycRunnerSrc -match '\[Math\]::Max\(8,\s*\[int\]\[Math\]::Floor\(\$DurationSec' -and $ycRunnerSrc -notmatch '\[Math\]::Max\(20,\s*\[int\]\[Math\]::Floor\(\$DurationSec') "StressRunners.ps1 uses 8s per-test floor (no 20s VT3 starvation)"
Assert-True ($orchSrc -match "Phase0_Baseline" -and $orchSrc -match "-Tests @\('VT3', 'N63'\)" -and $expPerTest -le 10 -and $expMaxTests -ge 2) "Phase 0 RAM gate puts VT3 first and schedules <=10s/test on ${expRamSec}s Express (perTestSec=${expPerTest}s, tests=${expMaxTests})"

Assert-True ($cfg.Safety.maxTempC -eq 92.0) "Standard maxTempC == 92.0C"
Assert-True ((-not [bool]$cfg.PboSweep.enabled) -and (-not [bool]$cfg.Safety.enableThermalPptStepDown) -and ([double]$cfg.Safety.emergencyThermalAbortMarginC -eq 4.0)) "Defaults disable automatic PPT capping (pboSweep.enabled=false, enableThermalPptStepDown=false, emergencyThermalAbortMarginC=4.0)"
Assert-True ([bool]$cfg.CurveShaper.enabled -and [int]$cfg.CurveShaper.stepSize -eq 3 -and [int]$cfg.CurveShaper.maxNegativeMedFreq -eq -15 -and [int]$cfg.CurveShaper.maxNegativeHighFreq -eq -15 -and [int]$cfg.CurveShaper.maxNegativeMaxFreq -eq -12 -and [int]$cfg.CurveShaper.safetyBackoff -eq 3) "Config exposes curveShaper defaults (enabled=true, step=3, Med=-15, High=-15, Max=-12, backoff=3)"
Assert-True ($cfg.Safety.coMin -eq -40) "Safe enthusiast coMin == -40"
Assert-True ($cfg.Safety.binarySearchInitialProbe -eq -6) "CPPC-aware conservative binarySearchInitialProbe == -6"
Assert-True ($cfg.Safety.binarySearchMaxStep -eq 6) "Decelerating binarySearchMaxStep == 6"
Assert-True ($cfg.Safety.binarySearchPreferredMaxStep -eq 3 -and [double]$cfg.Safety.binarySearchSiblingSeedRatio -eq 0.5 -and [int]$cfg.Safety.binarySearchSiblingSeedMaxNeg -eq -16) "Config exposes CPPC preferred step (3) & conservative sibling seed cap (0.5 / -16)"
Assert-True ([int]$cfg.Safety.fmaxHandoffClampMhz -eq 3800 -and [bool]$cfg.Safety.c0WarmHandoffEnabled -and (-not [bool]$cfg.Safety.allowFmaxClampWithPboBoost) -and [double]$cfg.Safety.opsPerAperfDropPct -eq 3.0 -and [int]$cfg.Safety.opsPerAperfWindows -eq 3) "Config exposes FMax handoff clamp (3800 MHz), C0 warm handoff (true), PBO boost clamp protection (allowFmaxClampWithPboBoost=false), & ops_per_APERF windowing (3.0% / 3 windows)"
Assert-True ((Get-AffinityMaskForCores -Cores @(0) -ThreadsPerCore 2 -UseSmt $true) -eq 3) "Core 0 SMT affinity == 0x3"
Assert-True ((Get-AffinityMaskForCores -Cores @(1) -ThreadsPerCore 2 -UseSmt $true) -eq 12) "Core 1 SMT affinity == 0xC"
Assert-True ((Get-AffinityMaskForCores -Cores @(5) -ThreadsPerCore 2 -UseSmt $true) -eq 3072) "Core 5 SMT affinity == 0xC00"
Assert-True ((Get-AffinityMaskForCores -Cores @(2) -ThreadsPerCore 2 -UseSmt $false) -eq 16) "Core 2 1T (2T/core) affinity == 0x10"
Assert-True ((Get-AffinityMaskForCores -Cores @(2) -ThreadsPerCore 1 -UseSmt $false) -eq 4) "Core 2 SMT-off (1T/core) affinity == 0x4"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 0 -ThreadsPerCore 2 -PhysicalCores 6) -eq 0) "Fallback APIC 0 -> Core 0"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 11 -ThreadsPerCore 2 -PhysicalCores 6) -eq 5) "Fallback APIC 11 -> Core 5"

# Dual-CCD x2APIC WHEA mapping test: CCD1 APIC IDs jump to 16..27 on 12C Dual-CCD (so APIC 18 == Core 7, NOT Floor(18/2)=9!)
try {
    Initialize-SmuSimulation -DualCcd -IsX3d -ArchGeneration Zen4
    $dualInfo = Get-SmuInfo -Config $cfg
    $apicMap = @{}
    foreach ($c in $dualInfo.cores) {
        foreach ($aid in @($c.apicIds)) {
            $apicMap["$aid"] = [int]$c.logicalCore
        }
    }
    $naiveCore18 = Convert-ApicIdToLogicalCore -ApicId 18 -ThreadsPerCore 2 -PhysicalCores 12
    $mappedCore18 = Convert-ApicIdToLogicalCore -ApicId 18 -ThreadsPerCore 2 -PhysicalCores 12 -ApicToCoreMap $apicMap
    $mappedCore16 = Convert-ApicIdToLogicalCore -ApicId 16 -ThreadsPerCore 2 -PhysicalCores 12 -ApicToCoreMap $apicMap
    Assert-True ($dualInfo.topology.ccds -eq 2 -and $dualInfo.topology.physicalCores -eq 12) "Dual-CCD simulator emits 2 CCDs / 12 physical cores"
    Assert-True ($dualInfo.cpu.isX3d -and $dualInfo.cpu.recommendedMaxTempC -eq 87.0) "Zen 4 X3D simulator emits isX3d=true & recommendedMaxTempC=87.0C"
    Assert-True ($mappedCore16 -eq 6) "Dual-CCD x2APIC map resolves ApicId=16 -> Core 6 (actual=$mappedCore16)"
    Assert-True ($mappedCore18 -eq 7 -and $naiveCore18 -ne 7) "Dual-CCD x2APIC map resolves ApicId=18 -> Core 7 instead of naive Floor(18/2)=$naiveCore18"

    # Multi-CCD thermal max helper picks hottest die across tctlC, ccd0TempC, ccd1TempC
    $hotCcd1Sample = [PSCustomObject]@{ tctlC = 84.0; ccd0TempC = 82.5; ccd1TempC = 88.5 }
    $maxDie = Get-MaxDieTempC -TelemetryLatest $hotCcd1Sample
    Assert-True ($maxDie -eq 88.5) "Get-MaxDieTempC catches hotter CCD1 (88.5C > Tctl 84.0C)"
}
finally {
    Disable-SmuSimulation
}

# Verify y-cruncher error pattern catches real-world BBP Checksum Mismatch / AlgorithmFailedException logs
$ycErrSample = "Exception Encountered: AlgorithmFailedException`nChecksum Mismatch`nError(s) encountered on logical core 1.`nStressTestFailedException"
$ycPatternMatch = [regex]::Match($ycRunnerSrc, "\`$errorPatterns\s*=\s*'([^']+)'")
Assert-True ($ycPatternMatch.Success -and ($ycErrSample -match $ycPatternMatch.Groups[1].Value)) "y-cruncher error regex catches AlgorithmFailedException / Checksum Mismatch"

# StrictMode regression check: Get-Prop safely handles missing/null JSON properties
$sparseObj = ('{"logicalCore":0,"reportedClockMhz":4200}' | ConvertFrom-Json)
Assert-True ((Get-Prop $sparseObj 'stretchRatio' 1.0) -eq 1.0) "Get-Prop handles omitted stretchRatio safely under StrictMode"
Assert-True ((Get-Prop $sparseObj 'reportedClockMhz' 0.0) -eq 4200) "Get-Prop reads present JSON property accurately"

$tmpAtomic = Join-Path ([System.IO.Path]::GetTempPath()) "uf_test_atomic_$PID.json"
Save-JsonAtomic -Path $tmpAtomic -Data @{ hello = 'world'; n = 42 }
$loadedAtomic = Get-Content -Path $tmpAtomic -Raw | ConvertFrom-Json
Assert-True ($loadedAtomic.hello -eq 'world' -and $loadedAtomic.n -eq 42) "Save-JsonAtomic roundtrip succeeds"
Remove-Item $tmpAtomic -Force -ErrorAction SilentlyContinue

# ==============================================================================
# 4. SmuCtl CLI Binary Tests (Single-Core, All-Core, Pulse & SMT-Off Pinning)
# ==============================================================================
Write-Host "`n=== 4. SmuCtl CLI Binary Tests ===" -ForegroundColor Cyan
Assert-True (Test-Path $cfg.Paths.SmuCtlExe) "SmuCtl.exe exists at $($cfg.Paths.SmuCtlExe)"

$helpOut = & $cfg.Paths.SmuCtlExe --help 2>&1 | Out-String
Assert-True ($LASTEXITCODE -eq 0 -and $helpOut -match 'isolate-co' -and $helpOut -match '--all-cores' -and $helpOut -match '--threads-per-core') "SmuCtl --help exits 0 and documents isolate-co, --all-cores, and --threads-per-core"

if (-not $SkipLiveBench) {
    $benchJson = (& $cfg.Paths.SmuCtlExe bench --core 0 --duration-sec 1 2>&1 | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $benchJson.ok -and (-not $benchJson.allCores) -and $benchJson.checksumValid -and $benchJson.scoreOpsPerSec -gt 50) "SmuCtl bench --core 0 passes with valid checksum ($($benchJson.scoreOpsPerSec) ops/s)"

    $allBenchJson = (& $cfg.Paths.SmuCtlExe bench --all-cores --duration-sec 1 2>&1 | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $allBenchJson.ok -and $allBenchJson.allCores -and $allBenchJson.checksumValid -and $allBenchJson.coreCount -ge 1 -and $allBenchJson.totalScoreOpsPerSec -gt 50 -and @($allBenchJson.perCoreOpsPerSec).Count -eq [int]$allBenchJson.coreCount) "SmuCtl bench --all-cores passes across $($allBenchJson.coreCount) cores ($($allBenchJson.totalScoreOpsPerSec) ops/s)"

    $pulseJson = (& $cfg.Paths.SmuCtlExe pulse --core 0 --duration-sec 3 2>&1 | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $pulseJson.ok -and $pulseJson.burstsCompleted -ge 3 -and $pulseJson.errorCount -eq 0) "SmuCtl pulse --core 0 completes $($pulseJson.burstsCompleted) transient bursts cleanly"

    # SMT-off (--threads-per-core 1) pinning verification: core 2 must pin to OS thread 2 (NOT core*2=4!)
    $smtOffBench = (& $cfg.Paths.SmuCtlExe bench --core 2 --duration-sec 1 --threads-per-core 1 2>&1 | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $smtOffBench.ok -and $smtOffBench.checksumValid -and [int]$smtOffBench.threadsPerCore -eq 1 -and [int]$smtOffBench.osThread -eq 2) "SmuCtl bench --threads-per-core 1 pins core 2 -> OS thread 2 (actual=$($smtOffBench.osThread))"

    $smtOffPulse = (& $cfg.Paths.SmuCtlExe pulse --core 2 --duration-sec 2 --threads 2 --threads-per-core 1 2>&1 | Out-String) | ConvertFrom-Json
    $smtOffThreads = @($smtOffPulse.threadIds)
    Assert-True ($LASTEXITCODE -eq 0 -and $smtOffPulse.ok -and [int]$smtOffPulse.threadsPerCore -eq 1 -and $smtOffThreads.Count -eq 1 -and [int]$smtOffThreads[0] -eq 2) "SmuCtl pulse --threads-per-core 1 clamps to 1T and pins core 2 -> OS thread 2 (threadIds=[$($smtOffThreads -join ',')])"
}
else {
    Write-Host "  [SKIP] Live CPU SmuCtl bench/pulse load tests skipped (-SkipLiveBench)." -ForegroundColor Gray
}

# Invalid --core range validation must return exit code 4 (INVALID_CORE), never silently clamp!
$badCoreBenchRaw = (& $cfg.Paths.SmuCtlExe bench --core 99 --duration-sec 1 2>&1 | Out-String)
$badCoreBenchExit = $LASTEXITCODE
$badCoreBenchJson = $badCoreBenchRaw | ConvertFrom-Json
Assert-True ($badCoreBenchExit -eq 4 -and (-not $badCoreBenchJson.ok) -and $badCoreBenchJson.error -eq 'INVALID_CORE') "SmuCtl bench --core 99 returns exit 4 INVALID_CORE (actualExit=$badCoreBenchExit)"

$badCorePulseRaw = (& $cfg.Paths.SmuCtlExe pulse --core 99 --duration-sec 1 2>&1 | Out-String)
$badCorePulseExit = $LASTEXITCODE
$badCorePulseJson = $badCorePulseRaw | ConvertFrom-Json
Assert-True ($badCorePulseExit -eq 4 -and (-not $badCorePulseJson.ok) -and $badCorePulseJson.error -eq 'INVALID_CORE') "SmuCtl pulse --core 99 returns exit 4 INVALID_CORE (actualExit=$badCorePulseExit)"

$negCoreBenchRaw = (& $cfg.Paths.SmuCtlExe bench --core -1 --duration-sec 1 2>&1 | Out-String)
$negCoreBenchExit = $LASTEXITCODE
$negCoreBenchJson = $negCoreBenchRaw | ConvertFrom-Json
Assert-True ($negCoreBenchExit -eq 4 -and (-not $negCoreBenchJson.ok) -and $negCoreBenchJson.error -eq 'INVALID_CORE') "SmuCtl bench --core -1 returns exit 4 INVALID_CORE (actualExit=$negCoreBenchExit)"

# Snapshot live repo events.jsonl & state.json before ALL isolated E2E tests to assert ZERO pollution!
$repoEventsPath = $cfg.Paths.EventsLog
$repoEventsExistedBefore = Test-Path $repoEventsPath
$repoEventsLenBefore = if ($repoEventsExistedBefore) { (Get-Item $repoEventsPath).Length } else { -1 }
$repoStatePath = $cfg.Paths.StateFile
$repoStateExistedBefore = Test-Path $repoStatePath
$repoStateWriteBefore = if ($repoStateExistedBefore) { (Get-Item $repoStatePath).LastWriteTimeUtc } else { [DateTime]::MinValue }

$orch = Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1'

# ==============================================================================
# 5. Express Profile Simulated E2E Run (Fast All-Core Bench, Zero Cinebench Clutter)
# ==============================================================================
Write-Host "`n=== 5. Express Profile E2E Run (Built-In All-Core Bench & Clean Report) ===" -ForegroundColor Cyan
$simExpressDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-express-$PID"
try {
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -RuntimeRootOverride $simExpressDir | Out-Null
    $expExit = $LASTEXITCODE
    Assert-True ($expExit -eq 0) "Express simulated E2E exited 0 (actual=$expExit)"

    $expState = Get-Content -Path (Join-Path $simExpressDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($expState.status -eq 'COMPLETED' -and $expState.profileName -eq 'Express') "Express run reached COMPLETED with profileName=Express"
    Assert-True ([int](Get-Prop $expState.progress 'percentComplete' 0) -eq 100) "Express progress.percentComplete reached 100%"

    $acBase = [double](Get-Prop (Get-Prop $expState.baseline 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    $acFin  = [double](Get-Prop (Get-Prop $expState.finalBench 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    Assert-True ($acBase -gt 0 -and $acFin -gt $acBase) "Express built-in allCoreBench improved over baseline ($([Math]::Round($acBase,0)) -> $([Math]::Round($acFin,0)) ops/s)"
    Assert-True ($null -eq (Get-Prop $expState.baseline 'cinebenchMulti' $null) -and $null -eq (Get-Prop $expState.finalBench 'cinebenchMulti' $null)) "Express cleanly skipped Cinebench (null in baseline & finalBench)"

    $expCore2 = $expState.cores.'2'
    Assert-True (([int]$expCore2.finalRecommendedCo - [int]$expCore2.combinedLimit) -eq 2) "Express applied +2 safety buffer (combined=$($expCore2.combinedLimit), final=$($expCore2.finalRecommendedCo))"

    $expMd = Get-Content -Path (Join-Path $simExpressDir 'reports\FINAL_REPORT.md') -Raw
    $expHtml = Get-Content -Path (Join-Path $simExpressDir 'reports\dashboard.html') -Raw
    Assert-True ($expMd -match 'Built-in All-Core MicroBench') "Express FINAL_REPORT.md includes Built-in All-Core MicroBench row"
    Assert-True ($expMd -notmatch '\| Cinebench 2024' -and $expMd -notmatch '\|\s*0\s*\|\s*0\s*\|') "Express FINAL_REPORT.md omits Cinebench cleanly with zero '0 | 0' clutter"
    Assert-True ($expHtml -match 'All-Core MicroBench' -and $expHtml -notmatch '0\s*->\s*0') "Express dashboard.html renders All-Core MicroBench with zero '0 -> 0' clutter"
}
finally {
    Remove-Item $simExpressDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 6. Two-Process Crash-Reboot Recovery + Killer-First Phase 4 Stage Ordering
# ==============================================================================
Write-Host "`n=== 6. Two-Process Crash-Reboot Recovery & Killer-First Phase 4 Ordering ===" -ForegroundColor Cyan
$simRuntimeDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-test-$PID"
if (Test-Path $simRuntimeDir) { Remove-Item $simRuntimeDir -Recurse -Force -ErrorAction SilentlyContinue }
$simStateFile = Join-Path $simRuntimeDir 'state\state.json'
$simEventsLog = Join-Path $simRuntimeDir 'logs\events.jsonl'
$simReportsDir = Join-Path $simRuntimeDir 'reports'

try {
    # Process 1: Start fresh Quick run with explicit -IncludeCinebench, inject simulated hard reboot inside Phase 4 Deep Gauntlet!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Fresh -Simulate -IncludeCinebench `
        -SimInjectRebootPhase 'Phase4_DeepIsolated' -RuntimeRootOverride $simRuntimeDir | Out-Null
    $p1Exit = $LASTEXITCODE
    Assert-True ($p1Exit -eq 99) "Process 1 exited with simulated hard-reboot code 99 (actual=$p1Exit)"

    $midState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($null -ne $midState.activeTest -and $midState.activeTest.simulatedReboot -eq $true) "Crash state atomically persisted activeTest before reboot"

    # Simulate the hard crash occurring during canonical Stage 2 (Prime95 SSE_Huge) to verify Killer-First promotion!
    $midState.activeTest['stageCanonicalIdx'] = 2
    $midState.activeTest['testName'] = "Deep-Core0-CO$($midState.activeTest.candidateOffset)-Prime95-SSE-Huge"
    $midState.cores.'0'['deepStageIdx'] = 2
    Save-JsonAtomic -Path $simStateFile -Data $midState

    # Process 2: Simulate Windows startup resume -> should recover crash, promote Stage 2 FIRST, back off, and finish all phases!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Simulate `
        -RuntimeRootOverride $simRuntimeDir | Out-Null
    $p2Exit = $LASTEXITCODE
    Assert-True ($p2Exit -eq 0) "Process 2 resumed cleanly after simulated crash and exited 0 (actual=$p2Exit)"

    $finalState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($finalState.status -eq 'COMPLETED') "State machine reached status == COMPLETED"
    Assert-True ($finalState.currentPhase -eq 'Phase7_FinalBenchmarkAndReport') "Final phase == Phase7_FinalBenchmarkAndReport"
    Assert-True (@($finalState.crashHistory).Count -ge 1) "Crash forensics recorded recovered hard reboot(s) (count=$(@($finalState.crashHistory).Count))"
    Assert-True ($null -ne $finalState.pboEnvelope -and $finalState.pboEnvelope.selectedName -eq 'BIOS_Current' -and $null -eq $finalState.pboEnvelope.ppt) "Default pboSweep.enabled=false preserves BIOS_Current PBO envelope without PPT capping ($($finalState.pboEnvelope.selectedName))"

    # Verify Killer-First promoted Stage 2 to front of Core 0's stageOrder and executed [KILLER-FIRST] first!
    $core0Final = $finalState.cores.'0'
    $c0OrderStr = (@($core0Final.stageOrder)) -join ','
    Assert-True ([int]$core0Final.lastFailedStageIdx -eq 2 -and $c0OrderStr -eq '2,0,1,3,4') "Killer-First promoted Stage 2 to front of Core 0 stageOrder (lastFailed=$($core0Final.lastFailedStageIdx), order=[$c0OrderStr])"
    $simEvents = @(Get-Content -Path $simEventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $killerStageEv = $simEvents | Where-Object { $_.phase -eq 'Phase4_DeepIsolated' -and $_.eventType -eq 'GAUNTLET_STAGE' -and $_.message -match 'Core 0 .*Stage 1/5: Prime95-SSE-Huge \[KILLER-FIRST\]' } | Select-Object -First 1
    Assert-True ($null -ne $killerStageEv) "Killer-First executed Prime95-SSE-Huge as Stage 1/5 with [KILLER-FIRST] tag after crash backoff"

    # Verify isolated CO=0 anchor + CPPC-aware decelerating descending staircase on non-preferred Core 2 (0 -> -6 -> -12 -> -16..., all drops <= 6)
    $core2Probes = @($simEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 2 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    $gradualOk = ($core2Probes.Count -ge 4 -and $core2Probes[0] -eq 0 -and $core2Probes[1] -eq -6 -and $core2Probes[2] -eq -12 -and $core2Probes[3] -eq -16)
    for ($pi = 1; $pi -lt $core2Probes.Count; $pi++) {
        $drop = $core2Probes[$pi - 1] - $core2Probes[$pi]
        if ($drop -gt 6) { $gradualOk = $false }
    }
    Assert-True $gradualOk "Phase 2 CO=0 anchor & CPPC-aware decelerating stepping capped downward jumps <= 6 (Core 2 probes: $($core2Probes -join ', '))"

    # Verify clock-stretching knee protection on Core 2 (trueCrash=-38, stretchKnee=-32, combinedPenalty=+2)
    $core2 = $finalState.cores.'2'
    Assert-True ([int]$core2.perfKnee -ge -32) "Core 2 clock-stretch knee capped above stretch cliff (knee=$($core2.perfKnee), trueKnee=-32)"
    Assert-True ([int]$core2.finalRecommendedCo -gt [int]$core2.combinedLimit) "Core 2 finalRecommendedCo ($($core2.finalRecommendedCo)) applies +1 safety buffer over combinedLimit ($($core2.combinedLimit))"

    # Verify Quick profile Cinebench Multi-Core improvement vs baseline
    $cbDelta = [double]$finalState.finalBench.cinebenchMulti.avgScore - [double]$finalState.baseline.cinebenchMulti.avgScore
    Assert-True ($cbDelta -gt 0) "Quick profile Cinebench Multi-Core improved over baseline (+$([Math]::Round($cbDelta,1)) pts)"

    # Verify generated reports exist inside isolated temp dir and contain expected content
    $mdPath = Join-Path $simReportsDir 'FINAL_REPORT.md'
    $htmlPath = Join-Path $simReportsDir 'dashboard.html'
    $applyPath = Join-Path $simReportsDir 'Apply-FinalOverclock.ps1'
    $ccPath = Join-Path $simReportsDir 'CoreCycler-Export.ini'

    Assert-True ((Test-Path $mdPath) -and (Get-Content $mdPath -Raw) -match 'Ai Tweaker -> Precision Boost Overdrive') "Generated isolated reports\FINAL_REPORT.md with ASUS BIOS guide"
    Assert-True ((Test-Path $htmlPath) -and (Get-Content $htmlPath -Raw) -match 'renderCoChart') "Generated isolated offline reports\dashboard.html"
    Assert-True ((Test-Path $applyPath) -and (Get-Content $applyPath -Raw) -match 'set-co --map') "Generated isolated reports\Apply-FinalOverclock.ps1"
    Assert-True ((Test-Path $ccPath) -and (Get-Content $ccPath -Raw) -match 'startValues') "Generated isolated reports\CoreCycler-Export.ini"
}
finally {
    Remove-Item $simRuntimeDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 7. Dual-CCD X3D (87C Cap), Non-Zero BIOS CO, Refine Mode & Overnight Fast-Fail
# ==============================================================================
Write-Host "`n=== 7. Dual-CCD X3D 87C Cap, Non-Zero BIOS CO, Refine Mode & Fast-Fail ===" -ForegroundColor Cyan
$simX3dDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-x3d-$PID"
$simNonZeroDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-nz-$PID"
$simRefineDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-refine-$PID"
$simOvernightDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-overnight-$PID"
try {
    # 7a. Dual-CCD Zen 4 X3D on Gigabyte board -> auto 87C thermal clamp, 12 cores, APIC 18 -> Core 7, V-Cache CCD0 badge
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimIsX3d -SimDualCcd -SimMbVendor 'GIGABYTE' -SimMbName 'X870E AORUS MASTER' `
        -RuntimeRootOverride $simX3dDir | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "Dual-CCD X3D Express simulated run exited 0"
    $x3dState = Get-Content -Path (Join-Path $simX3dDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($x3dState.hardware.isX3d -eq $true -and [int]$x3dState.hardware.ccds -eq 2 -and [int]$x3dState.hardware.physicalCores -eq 12) "Dual-CCD X3D state persisted isX3d=true, ccds=2, physicalCores=12"
    Assert-True ([double]$x3dState.hardware.effectiveMaxTempC -eq 87.0) "Zen 4 X3D auto-clamped effectiveMaxTempC to 87.0C (actual=$($x3dState.hardware.effectiveMaxTempC))"
    Assert-True ([int]$x3dState.hardware.apicToCoreMap.'18' -eq 7) "Dual-CCD X3D state persisted exact x2APIC map (APIC 18 -> Core 7)"
    Assert-True ($null -ne $x3dState.pboEnvelope -and $x3dState.pboEnvelope.selectedName -eq 'BIOS_Current' -and $null -eq $x3dState.pboEnvelope.ppt) "Dual-CCD default preserves BIOS_Current PBO envelope without automatic PPT capping"
    $orchAst7a = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $pboCandAst7a = $orchAst7a.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-EffectivePboCandidates' }, $true)
    $dualCandNames = @(& ([scriptblock]::Create("Set-StrictMode -Version Latest; `$cfg = `$args[0]; function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }; $($pboCandAst7a.Extent.Text); @(Get-EffectivePboCandidates -State `$args[1] | ForEach-Object { `$_.name })")) $cfgExpress $x3dState)
    Assert-True (($dualCandNames -contains 'High_200W') -and ($dualCandNames -contains 'Uncapped_230W')) "Dual-CCD Get-EffectivePboCandidates dynamically includes High_200W & Uncapped_230W when Phase 1 is enabled"
    $x3dMd = Get-Content -Path (Join-Path $simX3dDir 'reports\FINAL_REPORT.md') -Raw
    Assert-True ($x3dMd -match '87°C' -and $x3dMd -match 'CCD 0 \(V-Cache\)' -and $x3dMd -match 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive') "Dual-CCD X3D report displays 87C X3D cap, CCD 0 (V-Cache), and Gigabyte BIOS guide"

    # 7b. Non-zero BIOS CO detection warning (without -StartFromCurrentCo)
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimInitialOffsets '-15,-10,-15,-10,-15,-10' -RuntimeRootOverride $simNonZeroDir | Out-Null
    $nzEvents = @(Get-Content -Path (Join-Path $simNonZeroDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ($LASTEXITCODE -eq 0 -and @($nzEvents | Where-Object { $_.eventType -eq 'NONZERO_BIOS_CO_DETECTED' }).Count -ge 1) "Non-zero BIOS CO emits WARN NONZERO_BIOS_CO_DETECTED when -StartFromCurrentCo is unset"

    # 7c. Refine mode (-StartFromCurrentCo) seeds from detected CO instead of resetting
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimInitialOffsets '-15,-10,-15,-10,-15,-10' -StartFromCurrentCo -RuntimeRootOverride $simRefineDir | Out-Null
    $refEvents = @(Get-Content -Path (Join-Path $simRefineDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ($LASTEXITCODE -eq 0 -and @($refEvents | Where-Object { $_.eventType -eq 'REFINE_FROM_CURRENT_CO' }).Count -ge 1) "-StartFromCurrentCo Refine mode logs REFINE_FROM_CURRENT_CO and completes cleanly"

    # 7d. Overnight profile triggers Phase 4 Fast-Fail Pre-Screen (45s+45s) before long stages
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Overnight -Fresh -Simulate `
        -RuntimeRootOverride $simOvernightDir | Out-Null
    $ovEvents = @(Get-Content -Path (Join-Path $simOvernightDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $fsStartCount = @($ovEvents | Where-Object { $_.eventType -eq 'FAST_SCREEN_START' }).Count
    $fsPassCount = @($ovEvents | Where-Object { $_.eventType -eq 'FAST_SCREEN_PASS' }).Count
    Assert-True ($LASTEXITCODE -eq 0 -and $fsStartCount -ge 6 -and $fsPassCount -ge 6) "Overnight profile executes Phase 4 Fast-Fail Pre-Screen (starts=$fsStartCount, passes=$fsPassCount)"
}
finally {
    Remove-Item $simX3dDir, $simNonZeroDir, $simRefineDir, $simOvernightDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 8. Multi-Vendor BIOS Guide Generation (ASUS, MSI, Gigabyte, ASRock & Generic)
# ==============================================================================
Write-Host "`n=== 8. Multi-Vendor BIOS Guide Generation (ASUS / MSI / Gigabyte / ASRock) ===" -ForegroundColor Cyan
$vendorMatrix = @(
    @{ Vendor = 'ASUSTeK COMPUTER INC.'; Board = 'ROG CROSSHAIR X870E HERO';   ExpectedVendor = 'ASUS';        ExpectedPath = 'Ai Tweaker -> Precision Boost Overdrive' },
    @{ Vendor = 'Micro-Star International Co., Ltd.'; Board = 'MAG B650 TOMAHAWK WIFI'; ExpectedVendor = 'MSI'; ExpectedPath = 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive' },
    @{ Vendor = 'Gigabyte Technology Co., Ltd.'; Board = 'B650E AORUS MASTER'; ExpectedVendor = 'Gigabyte';    ExpectedPath = 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive' },
    @{ Vendor = 'ASRock';                Board = 'X870E Taichi';               ExpectedVendor = 'ASRock';      ExpectedPath = 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive' },
    @{ Vendor = 'Unknown OEM';           Board = 'Generic AM5 Mainboard';      ExpectedVendor = 'Generic AM5'; ExpectedPath = 'Advanced -> AMD Overclocking -> Precision Boost Overdrive' }
)
$simVendorDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-vendors-$PID"
try {
    foreach ($vm in $vendorMatrix) {
        $g = Get-VendorBiosGuide -MbVendor $vm.Vendor -MbName $vm.Board
        Assert-True ($g.Vendor -eq $vm.ExpectedVendor -and $g.PboPath -eq $vm.ExpectedPath) "Get-VendorBiosGuide resolves $($vm.ExpectedVendor): $($g.PboPath)"

        # Verify full artifact rendering (FINAL_REPORT.md + dashboard.html) in isolated folder
        $vDir = Join-Path $simVendorDir ($vm.ExpectedVendor -replace '\s+', '_')
        $vCfg = Get-UndervoltConfig -ProfileName Express
        $vCfg.Paths.ReportsDir = Join-Path $vDir 'reports'
        $vCfg.Paths.StateDir   = Join-Path $vDir 'state'
        $vCfg.Paths.LogsDir    = Join-Path $vDir 'logs'
        $vCfg.Paths.WorkDir    = Join-Path $vDir 'work'
        Initialize-WorkingDirectories -Config $vCfg

        $mockState = @{
            status = 'COMPLETED'
            profileName = 'Express'
            currentPhase = 'Phase7_FinalBenchmarkAndReport'
            startedUtc = [DateTime]::UtcNow.AddMinutes(-25).ToString('O')
            completedUtc = [DateTime]::UtcNow.ToString('O')
            hardware = @{
                cpuName = 'AMD Ryzen 7 9800X3D 8-Core Processor'
                codeName = 'GraniteRidge'
                archGeneration = 'Zen5'
                mbVendor = $vm.Vendor
                mbName = $vm.Board
                biosVersion = '1.00'
                agesaVersion = 'ComboAM5PI'
                physicalCores = 1
                threadsPerCore = 2
                ccds = 1
                isX3d = $true
                effectiveMaxTempC = 90.0
                recommendedMaxTempC = 90.0
                stockFmaxMhz = 5225
            }
            pboEnvelope = @{ selectedName = 'Tuned_125W'; ppt = 125; tdc = 95; edc = 165; scalar = 1; fmaxMhz = 5425 }
            cores = @{
                '0' = @{
                    logicalCore = 0; physicalSlot = 0; ccd = 0
                    roughLimit = -28; perfKnee = -26; deepIsolatedLimit = -26; combinedLimit = -24; finalRecommendedCo = -22
                    hardCrashes = 0; softErrors = 0
                }
            }
            baseline = @{ allCoreBench = @{ totalScoreOpsPerSec = 40000; peakTempC = 82.0 }; cinebenchMulti = $null; cinebenchSingle = $null }
            finalBench = @{ allCoreBench = @{ totalScoreOpsPerSec = 43500; peakTempC = 78.0 }; cinebenchMulti = $null; cinebenchSingle = $null }
            crashHistory = @()
            soak = @{ cleanSecondsElapsed = 900 }
            progress = @{ phaseIndex = 7; totalPhases = 8; percentComplete = 100; estimatedRemainingMin = 0; activeStageLabel = 'Completed' }
        }
        $art = Export-FinalArtifacts -Config $vCfg -State $mockState
        $vMd = Get-Content -Path $art.MarkdownReport -Raw
        $vHtml = Get-Content -Path $art.HtmlDashboard -Raw
        $vApply = Get-Content -Path $art.ApplyScript -Raw
        $expectedHtmlPath = $vm.ExpectedPath.Replace('>', '\u003e')
        Assert-True (($vMd -like "*$($vm.ExpectedPath)*") -and ($vHtml -like "*$expectedHtmlPath*")) "Export-FinalArtifacts renders $($vm.ExpectedVendor) BIOS path in FINAL_REPORT.md & safe-escaped dashboard.html"
        if ($vm.ExpectedVendor -eq 'ASUS') {
            Assert-True (($vApply -match '--tctl 90') -and ($vApply -match '\$PSScriptRoot')) "Generated Apply-FinalOverclock.ps1 enforces --tctl 90 thermal cap and resolves SmuCtl relative to `$PSScriptRoot"
        }
    }

    # XSS / script-break escaping & empty ROWS guard in ReportGenerator.ps1
    $xssDir = Join-Path $simVendorDir 'XSS_Check'
    $xssCfg = Get-UndervoltConfig -ProfileName Express
    $xssCfg.Paths.ReportsDir = Join-Path $xssDir 'reports'
    $xssCfg.Paths.StateDir   = Join-Path $xssDir 'state'
    $xssCfg.Paths.LogsDir    = Join-Path $xssDir 'logs'
    $xssCfg.Paths.WorkDir    = Join-Path $xssDir 'work'
    Initialize-WorkingDirectories -Config $xssCfg
    $xssState = @{
        status = 'COMPLETED'
        profileName = 'Express'
        currentPhase = 'Phase7_FinalBenchmarkAndReport'
        startedUtc = [DateTime]::UtcNow.ToString('O')
        completedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = @{
            cpuName = 'AMD <Ryzen> & X3D'
            codeName = 'GraniteRidge'
            archGeneration = 'Zen5'
            mbVendor = 'ASUSTeK'
            mbName = 'Evil </script><script>alert(1)</script> Board'
            biosVersion = '1.00'
            agesaVersion = 'ComboAM5PI'
            physicalCores = 0
            threadsPerCore = 2
            ccds = 1
            isX3d = $true
            effectiveMaxTempC = 90.0
            recommendedMaxTempC = 90.0
            stockFmaxMhz = 5225
        }
        pboEnvelope = $null
        cores = @{}
        baseline = $null
        finalBench = $null
        crashHistory = @()
        soak = @{ cleanSecondsElapsed = 0 }
        progress = @{ phaseIndex = 7; totalPhases = 8; percentComplete = 100; estimatedRemainingMin = 0; activeStageLabel = 'Completed' }
    }
    $xssArt = Export-FinalArtifacts -Config $xssCfg -State $xssState
    $xssHtml = Get-Content -Path $xssArt.HtmlDashboard -Raw
    Assert-True ((-not ($xssHtml -like '*</script><script>alert(1)*')) -and ($xssHtml -like '*\u003c/script\u003e\u003cscript\u003ealert(1)\u003c/script\u003e*')) "ReportGenerator.ps1 safely escapes </script> to \u003c/script\u003e in embedded JSON"
    Assert-True ($xssHtml -match 'ROWS\.length') "ReportGenerator.ps1 guards empty ROWS array in dashboard.html"
}
finally {
    Remove-Item $simVendorDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 9. Baseline RAM Gate & coMax (+5) Ceiling Infinite-Loop Guard Tests
# ==============================================================================
Write-Host "`n=== 9. Baseline RAM Gate & coMax (+5) Ceiling Infinite-Loop Guard Tests ===" -ForegroundColor Cyan
$simAbortDir1 = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-abort-ram-$PID"
$simAbortDir2 = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-abort-ceil-$PID"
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

# ==============================================================================
# 9b. -ResumeOnly Guard & Graceful Cross-Elevation USER_STOP -> PAUSED -> Resume
# ==============================================================================
Write-Host "`n=== 9b. -ResumeOnly Guard & Graceful USER_STOP -> PAUSED -> Resume ===" -ForegroundColor Cyan
$simResumeEmptyDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-resumeonly-$PID"
$simStopDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-stop-$PID"
try {
    # 9b.1: -ResumeOnly with NO state.json must exit 0 immediately without creating state.json!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -ResumeOnly `
        -RuntimeRootOverride $simResumeEmptyDir | Out-Null
    $roExit = $LASTEXITCODE
    Assert-True ($roExit -eq 0 -and (-not (Test-Path (Join-Path $simResumeEmptyDir 'state\state.json')))) "-ResumeOnly exits 0 with zero side effects when state.json is absent (exit=$roExit)"

    # 9b.2: Create an active RUNNING run (paused via injected Phase 2 reboot), drop stop.requested -> must transition cleanly to PAUSED!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimInjectRebootPhase 'Phase2_BinarySearch' -RuntimeRootOverride $simStopDir | Out-Null
    Assert-True ($LASTEXITCODE -eq 99) "Stop-test Process 1 exited 99 mid-run in Phase 2"

    Set-Content -Path (Join-Path $simStopDir 'state\stop.requested') -Value ([DateTime]::UtcNow.ToString('O')) -Encoding utf8NoBOM
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Simulate `
        -RuntimeRootOverride $simStopDir | Out-Null
    $stopExit = $LASTEXITCODE
    $pausedState = Get-Content -Path (Join-Path $simStopDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($stopExit -eq 0 -and $pausedState.status -eq 'PAUSED' -and $null -eq $pausedState.activeTest -and (-not (Test-Path (Join-Path $simStopDir 'state\stop.requested')))) "stop.requested cleanly transitions active run to PAUSED, clears activeTest & removes sentinel (exit=$stopExit)"

    # 9b.3: -ResumeOnly on a PAUSED run must exit 0 without resuming it!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -ResumeOnly -Simulate `
        -RuntimeRootOverride $simStopDir | Out-Null
    $roPausedExit = $LASTEXITCODE
    $stillPaused = Get-Content -Path (Join-Path $simStopDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($roPausedExit -eq 0 -and $stillPaused.status -eq 'PAUSED') "-ResumeOnly exits 0 and leaves PAUSED run untouched"

    # 9b.4: Manual resume (without -ResumeOnly) flips PAUSED -> RUNNING and completes cleanly!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Simulate `
        -RuntimeRootOverride $simStopDir | Out-Null
    $resumedExit = $LASTEXITCODE
    $resumedState = Get-Content -Path (Join-Path $simStopDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    $resumedEvs = @(Get-Content -Path (Join-Path $simStopDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ($resumedExit -eq 0 -and $resumedState.status -eq 'COMPLETED' -and @($resumedEvs | Where-Object { $_.eventType -eq 'STATE_RESUMED_FROM_PAUSE' }).Count -ge 1) "Manual resume from PAUSED logs STATE_RESUMED_FROM_PAUSE and completes cleanly (exit=$resumedExit)"

    # 9b.5: Profile mismatch & legacy coMin (-50) safety clamping + Open-DashboardOnLogon.ps1 DryRun check!
    $simGuardDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-staleguard-$PID"
    try {
        New-Item -ItemType Directory -Force -Path (Join-Path $simGuardDir 'state') | Out-Null
        $legacySt = [ordered]@{
            profileName  = 'FullWeek'
            status       = 'RUNNING'
            currentPhase = 'Phase2_BinarySearch'
            startedUtc   = '2026-12-01T06:00:00Z'
            updatedUtc   = [DateTime]::UtcNow.ToString('O')
            hardware     = [ordered]@{ physicalCores = 6; coMin = -50; coMax = 5 }
            cores        = [ordered]@{ '0' = [ordered]@{ bsFailBound = -51; bsPassBound = 5 } }
        }
        Save-JsonAtomic -Path (Join-Path $simGuardDir 'state\state.json') -Data $legacySt
        # DryRun logon opener on active RUNNING state must return OPEN_RUNNING
        $logonScript = Join-Path $repoRoot 'scripts\Open-DashboardOnLogon.ps1'
        $logonOut1 = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $logonScript -RuntimeRootOverride $simGuardDir -DryRun | Out-String).Trim()
        Assert-True ($logonOut1 -eq 'OPEN_RUNNING') "Open-DashboardOnLogon -DryRun triggers OPEN_RUNNING on active state (actual=$logonOut1)"

        # Launching -Profile Express over a FullWeek state.json (without -Fresh!) must auto-archive FullWeek & run Express cleanly with coMin=-40!
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Simulate -RuntimeRootOverride $simGuardDir | Out-Null
        $swExit = $LASTEXITCODE
        $swState = Get-Content -Path (Join-Path $simGuardDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
        $bakFiles = @(Get-ChildItem -Path (Join-Path $simGuardDir 'state') -Filter 'state.json.bak.*' -File)
        Assert-True ($swExit -eq 0 -and $swState.profileName -eq 'Express' -and $swState.status -eq 'COMPLETED' -and [int]$swState.hardware.coMin -eq -40 -and $bakFiles.Count -ge 1) "Profile switch (FullWeek -> Express) auto-archives stale state and enforces coMin=-40 (exit=$swExit, profile=$($swState.profileName), coMin=$($swState.hardware.coMin), baks=$($bakFiles.Count))"

        # DryRun logon opener on fresh COMPLETED state must return OPEN_FINISHED_ONCE (when tray is not active)
        $logonOut2 = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $logonScript -RuntimeRootOverride $simGuardDir -IgnoreHostTrayCheck -DryRun | Out-String).Trim()
        Assert-True ($logonOut2 -eq 'OPEN_FINISHED_ONCE') "Open-DashboardOnLogon -DryRun triggers OPEN_FINISHED_ONCE on newly completed run (actual=$logonOut2)"
    }
    finally {
        Remove-Item $simGuardDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 9b.6: Legacy coMin (-50) clamping when resuming same-profile state (never allows probing -47!)
    $simClampDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-clamp-$PID"
    try {
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
            -SimInjectRebootPhase 'Phase2_BinarySearch' -RuntimeRootOverride $simClampDir | Out-Null
        $clStPath = Join-Path $simClampDir 'state\state.json'
        $clSt = Get-Content -Path $clStPath -Raw | ConvertFrom-Json -AsHashtable
        $clSt.hardware['coMin'] = -50
        $clSt.cores.'0'['bsFailBound'] = -51
        Save-JsonAtomic -Path $clStPath -Data $clSt

        & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Simulate -RuntimeRootOverride $simClampDir | Out-Null
        $clExit = $LASTEXITCODE
        $clFin = Get-Content -Path $clStPath -Raw | ConvertFrom-Json -AsHashtable
        $clEvs = @(Get-Content -Path (Join-Path $simClampDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-True ($clExit -eq 0 -and [int]$clFin.hardware.coMin -eq -40 -and @($clEvs | Where-Object { $_.eventType -eq 'SAFETY_BOUNDS_CLAMPED' }).Count -ge 1) "Resumed legacy state with coMin=-50 clamps safely to -40 and logs SAFETY_BOUNDS_CLAMPED (exit=$clExit, coMin=$($clFin.hardware.coMin))"
    }
    finally {
        Remove-Item $simClampDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
finally {
    Remove-Item $simResumeEmptyDir, $simStopDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10. Pre-Flight System Doctor, Boot Overclock Guard & Web Control Center Security
# ==============================================================================
Write-Host "`n=== 10. Pre-Flight System Doctor, Boot Overclock Guard & Web Control Center ===" -ForegroundColor Cyan
$doctorRaw = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Test-SystemDoctor.ps1') -Json 2>&1 | Out-String
$doctorExit = $LASTEXITCODE
$doctorObj = $doctorRaw | ConvertFrom-Json
$doctorCheckNames = @($doctorObj.checks | ForEach-Object { [string]$_.name })
Assert-True ($doctorExit -eq 0 -and $null -ne $doctorObj.ok -and [int]$doctorObj.score -ge 0 -and [int]$doctorObj.score -le 100 -and @($doctorObj.checks).Count -ge 7) "Test-SystemDoctor.ps1 -Json succeeded (ok=$($doctorObj.ok), score=$($doctorObj.score), checks=$(@($doctorObj.checks).Count))"
Assert-True (($doctorCheckNames -contains 'PowerShell & OS') -and ($doctorCheckNames -contains 'Core Binaries')) "System Doctor includes PowerShell & OS and Core Binaries checks"

$ssrBiosDumpPath = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-ssr-bios-$PID.html"
$webSelfTestOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Start-WebDashboard.ps1') -SelfTest -SelfTestDumpBiosPath $ssrBiosDumpPath 2>&1 | Out-String
$webSelfTestExit = $LASTEXITCODE
Assert-True ($webSelfTestExit -eq 0 -and $webSelfTestOut -match 'CSP/XFO' -and $webSelfTestOut -match 'DNS-rebinding/CSRF 403' -and $webSelfTestOut -match 'POST /api/stop sentinel') "Start-WebDashboard.ps1 -SelfTest passed (CSP/XFO, DNS-rebinding Host 403, cross-origin CSRF 403, POST /api/stop sentinel)"

$bootStatusOut = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1') -Status 2>&1 | Out-String
$bootStatusExit = $LASTEXITCODE
Assert-True ($bootStatusExit -eq 0 -and $bootStatusOut -match 'Boot Overclock Auto-Apply' -and $bootStatusOut -match 'Anti-Bootloop') "Install-BootOverclock.ps1 -Status runs cleanly non-elevated (exit=$bootStatusExit)"

# Verify generated Invoke-BootProfileSafe.ps1 under StrictMode (clean pure-PS run + ARMED -> TRIPPED anti-bootloop!)
$simBootGuardDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-bootguard-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simBootGuardDir | Out-Null
    $bootAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'), [ref]$null, [ref]$null)
    $fnAst = $bootAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-SafeBootWrapper' }, $true)
    Assert-True ($null -ne $fnAst) "Located Write-SafeBootWrapper generator in Install-BootOverclock.ps1"

    $dummyMarker = Join-Path $simBootGuardDir 'applied.marker'
    $dummyApply  = Join-Path $simBootGuardDir 'Dummy-Apply.ps1'
    $genWrapper  = Join-Path $simBootGuardDir 'Invoke-BootProfileSafe.ps1'
    $genGuard    = Join-Path $simBootGuardDir 'boot_apply_guard.json'
    $genLog      = Join-Path $simBootGuardDir 'boot_apply.log'

    # Pure-PS apply script with ZERO native .exe calls -> proves StrictMode $LASTEXITCODE handling works cleanly!
    Set-Content -Path $dummyApply -Value "Set-Content -Path '$($dummyMarker.Replace("'", "''"))' -Value 'APPLIED' -Encoding utf8NoBOM" -Encoding utf8NoBOM

    # Invoke only the extracted Write-SafeBootWrapper function in an isolated child scope
    $genSb = [scriptblock]::Create($fnAst.Extent.Text + "`nWrite-SafeBootWrapper -TargetWrapperPath `$args[0] -TargetApplyScript `$args[1] -TargetGuardPath `$args[2] -TargetLogPath `$args[3] -WindowMinutes 1")
    & $genSb $genWrapper $dummyApply $genGuard $genLog

    $wErrs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($genWrapper, [ref]$null, [ref]$wErrs)
    Assert-True ($wErrs.Count -eq 0) "Generated Invoke-BootProfileSafe.ps1 passes PowerShell AST validation"

    # Shorten sleep window only (60 -> 0s) while keeping all StrictMode & guard logic untouched
    $wrapperText = (Get-Content -Path $genWrapper -Raw) -replace '\$guardSec\s*=\s*60', '$guardSec = 0'
    Set-Content -Path $genWrapper -Value $wrapperText -Encoding utf8NoBOM

    # Run A: Clean boot -> pure-PS apply succeeds under StrictMode and clears guard file
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $genWrapper -SkipSystemTaskCheck -SkipEventLogForensics | Out-Null
    $wrapCleanExit = $LASTEXITCODE
    $cleanLog = if (Test-Path $genLog) { Get-Content -Path $genLog -Raw } else { '' }
    Assert-True ($wrapCleanExit -eq 0 -and (Test-Path $dummyMarker) -and (-not (Test-Path $genGuard)) -and $cleanLog -match 'anti-bootloop guard cleared cleanly') "Invoke-BootProfileSafe.ps1 clean StrictMode run applied pure-PS script & cleared guard (exit=$wrapCleanExit)"

    # Run B: Simulated crash (stale ARMED sentinel) -> must skip apply, mark guard TRIPPED & write post_crash_alert.json!
    Remove-Item -Path $dummyMarker -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $genGuard -Data @{ status = 'ARMED'; appliedUtc = [DateTime]::UtcNow.AddMinutes(-1).ToString('O') }
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $genWrapper -SkipSystemTaskCheck -SkipEventLogForensics | Out-Null
    $wrapTripExit = $LASTEXITCODE
    $trippedGuard = Get-Content -Path $genGuard -Raw | ConvertFrom-Json
    $tripLog = Get-Content -Path $genLog -Raw
    Assert-True ($wrapTripExit -eq 0 -and (-not (Test-Path $dummyMarker)) -and $trippedGuard.status -eq 'TRIPPED' -and $tripLog -match 'ANTI-BOOTLOOP GUARD TRIGGERED') "Invoke-BootProfileSafe.ps1 ARMED -> TRIPPED anti-bootloop guard skipped apply safely (exit=$wrapTripExit)"

    # Run C: Simulated CPU swap (apply script exits 42 CPU_SWAP_DETECTED) -> must NOT retry, skip apply, mark CPU_CHANGED!
    Remove-Item -Path $genGuard -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $dummyMarker -Force -ErrorAction SilentlyContinue
    Set-Content -Path $dummyApply -Value "Write-Error '[CPU_SWAP_DETECTED] Expected Ryzen 5 8400F, found Ryzen 9 9950X3D'; exit 42" -Encoding utf8NoBOM
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $genWrapper -SkipSystemTaskCheck -SkipEventLogForensics 2>&1 | Out-Null
    $wrapSwapExit = $LASTEXITCODE
    $swapGuard = Get-Content -Path $genGuard -Raw | ConvertFrom-Json
    $swapMetaPath = Join-Path $simBootGuardDir 'boot_auto_apply.json'
    $swapMeta = if (Test-Path $swapMetaPath) { Get-Content -Path $swapMetaPath -Raw | ConvertFrom-Json } else { $null }
    Assert-True ($wrapSwapExit -eq 0 -and (-not (Test-Path $dummyMarker)) -and $swapGuard.status -eq 'CPU_CHANGED' -and $null -ne $swapMeta -and $swapMeta.status -eq 'DISABLED_CPU_CHANGED') "Invoke-BootProfileSafe.ps1 CPU swap exit 42 immediately aborts without retry and records CPU_CHANGED"
}
finally {
    Remove-Item $simBootGuardDir -Recurse -Force -ErrorAction SilentlyContinue
}

# Verify Terminal QR Code encoder (ISO 18004 V2-M 25x25 + half-block ANSI output) & cross-elevation active-run heartbeat
$qrMat = Get-QrCodeMatrix -Text 'http://192.168.1.50:8484'
$qrLines = Get-TerminalQrCodeLines -Text 'http://192.168.1.50:8484' -Indent '  '
$qrFindersOk = ($qrMat.Length -eq 25 -and $qrMat[0][0] -and $qrMat[3][3] -and $qrMat[0][24] -and $qrMat[24][0] -and $qrMat[17][8])
Assert-True ($qrFindersOk -and $qrLines.Count -eq 15) "Terminal QR encoder builds ISO V2-M 25x25 matrix with valid finders/dark module & 15 ANSI lines (size=$($qrMat.Length), lines=$($qrLines.Count))"

$simHbDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-hb-$PID"
try {
    $hbCfg = Get-UndervoltConfig -ProfileName Express
    $hbCfg.Paths.StateDir  = Join-Path $simHbDir 'state'
    $hbCfg.Paths.StateFile = Join-Path $simHbDir 'state\state.json'
    New-Item -ItemType Directory -Force -Path $hbCfg.Paths.StateDir | Out-Null
    Set-ActiveRunHeartbeat -Config $hbCfg -ProfileName 'Express' -Stage 'Auto-Setup'
    $hbInfo = Get-ActiveRunInfo -Config $hbCfg
    Assert-True ($hbInfo.IsActive -and $hbInfo.ProfileName -eq 'Express' -and $hbInfo.Stage -eq 'Auto-Setup') "Cross-elevation active_run.json heartbeat reports IsActive=true even before state.json exists (src=$($hbInfo.Source))"
    Clear-ActiveRunHeartbeat -Config $hbCfg
    $hbCleared = Get-ActiveRunInfo -Config $hbCfg
    Assert-True (-not $hbCleared.IsActive) "Clear-ActiveRunHeartbeat cleanly resets IsActive=false"

    # Regression: idle -NoExit console window left open after run COMPLETED must NOT report active, while newly launched run MUST
    $doneUtc = [DateTime]::UtcNow
    Save-JsonAtomic -Path $hbCfg.Paths.StateFile -Data @{
        status       = 'COMPLETED'
        profileName  = 'Standard'
        updatedUtc   = $doneUtc.ToString('O')
        completedUtc = $doneUtc.ToString('O')
    }
    $mockFinishedWindow = [PSCustomObject]@{
        ProcessId    = 999991
        CommandLine  = 'pwsh.exe -NoExit -File Start-OverclockFinder.ps1'
        CreationDate = $doneUtc.AddHours(-2)
    }
    $mockNewLaunch = [PSCustomObject]@{
        ProcessId    = 999992
        CommandLine  = 'pwsh.exe -NoExit -File Start-OverclockFinder.ps1'
        CreationDate = $doneUtc.AddSeconds(10)
    }
    $mockOtherRoot = [PSCustomObject]@{
        ProcessId    = 999993
        CommandLine  = 'pwsh.exe -File Start-OverclockFinder.ps1 -Simulate -RuntimeRootOverride "C:\Temp\unrelated-test-root"'
        CreationDate = $doneUtc.AddSeconds(12)
    }
    $wmiOldOnly = @(Get-LiveOrchestratorWmiProcesses -Config $hbCfg -CandidateProcesses @($mockFinishedWindow))
    $wmiNewOnly = @(Get-LiveOrchestratorWmiProcesses -Config $hbCfg -CandidateProcesses @($mockNewLaunch))
    $wmiBoth    = @(Get-LiveOrchestratorWmiProcesses -Config $hbCfg -CandidateProcesses @($mockFinishedWindow, $mockNewLaunch, $mockOtherRoot))
    $wmiOtherOnly = @(Get-LiveOrchestratorWmiProcesses -Config $hbCfg -CandidateProcesses @($mockOtherRoot))
    Assert-True ($wmiOldOnly.Count -eq 0) "Get-LiveOrchestratorWmiProcesses filters out finished -NoExit console window when active_run.json is gone and state is COMPLETED"
    Assert-True ($wmiOtherOnly.Count -eq 0) "Get-LiveOrchestratorWmiProcesses excludes isolated -RuntimeRootOverride processes belonging to a different DataRoot"
    Assert-True ($wmiNewOnly.Count -eq 1 -and $wmiBoth.Count -eq 1 -and [int]$wmiBoth[0].ProcessId -eq 999992) "Get-LiveOrchestratorWmiProcesses retains newly launched orchestrator started after previous COMPLETED state"
}
finally {
    Remove-Item $simHbDir -Recurse -Force -ErrorAction SilentlyContinue
}

$webScriptRaw = Get-Content -Path (Join-Path $repoRoot 'scripts\Start-WebDashboard.ps1') -Raw
Assert-True ($webScriptRaw -match 'RUNNING NOW' -and $webScriptRaw -match 'Active Run Control' -and $webScriptRaw -match 'userPickedProfile') "Web Control Center dynamically highlights the actively running profile with RUNNING NOW badge"

# ==============================================================================
# 10b. Progressive Profile Deepening (Express -> Standard, Skips Phases 0-3!)
# ==============================================================================
Write-Host "`n=== 10b. Progressive Profile Deepening (Express -> Standard) ===" -ForegroundColor Cyan
$simUpgRoot = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-upgrade-$PID"
try {
    & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1') `
        -Profile Express -Fresh -Simulate -SkipBootGrace -RuntimeRootOverride $simUpgRoot | Out-Null
    $expExit = $LASTEXITCODE
    $expStatePath = Join-Path $simUpgRoot 'state\state.json'
    $expEventsPath = Join-Path $simUpgRoot 'logs\events.jsonl'
    $expState = Get-Content -Path $expStatePath -Raw | ConvertFrom-Json -AsHashtable
    $expBaseTs = [string](Get-Prop $expState.baseline 'timestampUtc' '')
    $expEventLineCount = @(Get-Content -Path $expEventsPath).Count

    Assert-True ($expExit -eq 0 -and $expState.status -eq 'COMPLETED' -and $expState.profileName -eq 'Express') "Baseline simulated Express run completed cleanly before upgrade (exit=$expExit)"

    $canUpgStd = Test-CanUpgradeStateToProfile -State $expState -TargetProfile 'Standard'
    $canUpgExp = Test-CanUpgradeStateToProfile -State $expState -TargetProfile 'Express'
    Assert-True ($canUpgStd.CanUpgrade -and $canUpgStd.SourceProfile -eq 'Express') "Test-CanUpgradeStateToProfile allows Express -> Standard"
    Assert-True (-not $canUpgExp.CanUpgrade) "Test-CanUpgradeStateToProfile rejects non-deeper Express -> Express"

    # Deepen completed Express run into Standard (must skip Phases 0-3 and jump straight to Phase 4!)
    & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1') `
        -Profile Standard -UpgradeFromPrevious -Simulate -SkipBootGrace -RuntimeRootOverride $simUpgRoot | Out-Null
    $stdExit = $LASTEXITCODE
    $stdState = Get-Content -Path $expStatePath -Raw | ConvertFrom-Json -AsHashtable
    $allEventLines = @(Get-Content -Path $expEventsPath)
    $newEventLines = if ($allEventLines.Count -gt $expEventLineCount) { @($allEventLines[$expEventLineCount..($allEventLines.Count - 1)]) } else { @() }
    $newEvents = @($newEventLines | ForEach-Object { $_ | ConvertFrom-Json })
    $newPhaseStarts = @($newEvents | Where-Object { $_.eventType -eq 'PHASE_START' } | ForEach-Object { [string]$_.phase })
    $hadUpgEvent = @($newEvents | Where-Object { $_.eventType -eq 'STATE_UPGRADED_PROFILE' }).Count -ge 1
    $preUpgBaks = @(Get-ChildItem -Path (Join-Path $simUpgRoot 'state') -Filter 'state.json.pre-upgrade.Express.*' -ErrorAction SilentlyContinue)

    Assert-True ($stdExit -eq 0 -and $stdState.status -eq 'COMPLETED' -and $stdState.profileName -eq 'Standard') "Deepened Standard run completed cleanly (exit=$stdExit, profile=$($stdState.profileName))"
    Assert-True ($hadUpgEvent -and [string](Get-Prop $stdState 'upgradedFromProfile' '') -eq 'Express' -and @(Get-Prop $stdState 'upgradeHistory' @()).Count -eq 1) "Upgrade lineage recorded (STATE_UPGRADED_PROFILE, upgradedFromProfile=Express, upgradeHistory=1)"
    Assert-True ([string](Get-Prop $stdState.baseline 'timestampUtc' '') -eq $expBaseTs) "Original Phase 0 baseline timestamp preserved untouched across upgrade"
    Assert-True (($newPhaseStarts -notcontains 'Phase0_Baseline') -and ($newPhaseStarts -notcontains 'Phase1_PboEnvelope') -and ($newPhaseStarts -notcontains 'Phase2_BinarySearch') -and ($newPhaseStarts -notcontains 'Phase3_ClockStretchMap')) "Upgrade skipped Phases 0-3 completely (new PHASE_STARTs=$($newPhaseStarts -join ','))"
    Assert-True (($newPhaseStarts -contains 'Phase4_DeepIsolated') -and ($newPhaseStarts -contains 'Phase5_CombinedValidation') -and ($newPhaseStarts -contains 'Phase6_LongSoak') -and ($newPhaseStarts -contains 'Phase7_FinalBenchmarkAndReport')) "Upgrade executed full Phases 4-7 validation pipeline"
    Assert-True ($preUpgBaks.Count -ge 1) "Pre-upgrade Express state snapshot archived safely ($($preUpgBaks.Count) backup)"

    $upgMd = Get-Content -Path (Join-Path $simUpgRoot 'reports\FINAL_REPORT.md') -Raw
    $upgHtml = Get-Content -Path (Join-Path $simUpgRoot 'reports\dashboard.html') -Raw
    Assert-True ($upgMd -match 'Deepened from `Express`' -and $upgHtml -match 'Deepened from Express') "Generated FINAL_REPORT.md and dashboard.html render Express -> Standard deepening lineage"

    # ==============================================================================
    # 10c. Anonymous Telemetry PII Audit, Opt-Out Guard & Silicon Lottery Card
    # ==============================================================================
    Write-Host "`n=== 10c. Anonymous Telemetry PII Audit, Opt-Out Guard & Silicon Lottery Card ===" -ForegroundColor Cyan
    $tCfg = Get-UndervoltConfig -ProfileName Standard
    $tCfg.Paths.StateDir                 = Join-Path $simUpgRoot 'state'
    $tCfg.Paths.StateFile                = $expStatePath
    $tCfg.Paths.TelemetryConsentFile     = Join-Path $simUpgRoot 'state\telemetry_consent.json'
    $tCfg.Paths.LogsDir                  = Join-Path $simUpgRoot 'logs'
    $tCfg.Paths.TelemetryCsv             = Join-Path $simUpgRoot 'logs\telemetry.csv'
    $tCfg.Paths.TelemetryLastPayloadFile = Join-Path $simUpgRoot 'logs\telemetry_last_payload.json'
    $tCfg.Paths.ReportsDir               = Join-Path $simUpgRoot 'reports'

    # Default consent must be unset & opted-out (zero network calls!)
    $defConsent = Get-TelemetryConsent -Config $tCfg
    Assert-True ((-not $defConsent.HasDecision) -and (-not $defConsent.OptedIn)) "Telemetry consent defaults to unset & opted-out"
    $optOutRes = Send-UndervoltyTelemetry -Config $tCfg -State $stdState
    Assert-True ((-not $optOutRes.Sent) -and $optOutRes.Reason -eq 'OptedOut') "Send-UndervoltyTelemetry refuses to transmit when opted out (Sent=$($optOutRes.Sent), Reason=$($optOutRes.Reason))"

    # Build anonymous payload & verify zero PII
    $anonPayload = Build-AnonymousTelemetryPayload -Config $tCfg -State $stdState
    $anonJson = $anonPayload | ConvertTo-Json -Depth 8 -Compress
    $hasNoUsername = [string]::IsNullOrWhiteSpace($env:USERNAME) -or ($anonJson.IndexOf($env:USERNAME, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)
    $hasNoCompName = [string]::IsNullOrWhiteSpace($env:COMPUTERNAME) -or ($anonJson.IndexOf($env:COMPUTERNAME, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)
    $hasNoUserPath = ($anonJson -notmatch '[A-Z]:\\\\Users\\\\|/Users/|/home/')
    Assert-True (($anonPayload.chipHash -match '^[0-9a-f]{32}$') -and $anonPayload.cores.Count -gt 0 -and $anonPayload.upgradedFrom -eq 'Express') "Anonymous telemetry payload has valid 32-hex chipHash, per-core metrics, and upgradedFrom lineage"
    Assert-True ($hasNoUsername -and $hasNoCompName -and $hasNoUserPath) "Anonymous telemetry payload contains ZERO username, hostname, or local filesystem paths"

    $piiBlocked = $false
    try { Assert-TelemetryPayloadHasNoPii -JsonText ('{"leak":"C:\\Users\\' + $env:USERNAME + '\\secret"}') } catch { $piiBlocked = $true }
    Assert-True $piiBlocked "Assert-TelemetryPayloadHasNoPii throws on leaked local username/path"

    # Simulated runs must be blocked from live submission even when opted-in
    Set-TelemetryConsent -Config $tCfg -OptedIn $true -Source 'TestSuite' | Out-Null
    $simBlockRes = Send-UndervoltyTelemetry -Config $tCfg -State $stdState
    Assert-True ((-not $simBlockRes.Sent) -and $simBlockRes.Reason -eq 'SimulatedRun') "Send-UndervoltyTelemetry blocks simulated dry-runs from live D1 upload"

    # Verify Silicon Lottery Community Ranking card renders cleanly in FINAL_REPORT.md and dashboard.html
    $stdState['siliconLottery'] = [ordered]@{
        percentile      = 93
        topPercent      = 7
        tier            = 'Diamond Silicon'
        yourAvgCo       = -35.0
        yourMinCo       = -38
        yourMaxCo       = -29
        cohortLabel     = 'AMD Ryzen 5 8400F 6-Core Processor (Zen 4 AM5 Reference Cohort)'
        cohortType      = 'am5_reference_calibrated'
        liveSampleCount = 12
        cohortMeanCo    = -24.5
        cohortTop10Co   = -32.8
        summary         = 'Top 7% (93rd percentile, Diamond Silicon) vs Zen 4 AM5 Reference Cohort.'
    }
    Export-FinalArtifacts -Config $tCfg -State $stdState | Out-Null
    $slMd = Get-Content -Path (Join-Path $simUpgRoot 'reports\FINAL_REPORT.md') -Raw
    $slHtml = Get-Content -Path (Join-Path $simUpgRoot 'reports\dashboard.html') -Raw
    Assert-True ($slMd -match 'Silicon Lottery Community Ranking' -and $slMd -match 'Diamond Silicon' -and $slMd -match 'Top 7%') "FINAL_REPORT.md renders Silicon Lottery Community Ranking tier & percentile"
    Assert-True ($slHtml -match 'siliconLotteryBanner' -and $slHtml -match 'Diamond Silicon' -and $slHtml -match 'sl-gauge') "dashboard.html embeds Silicon Lottery card & percentile gauge cleanly"
    Assert-True ($slHtml -match 'nextStepsBanner' -and $slHtml -match 'Option A: Windows Boot Auto-Apply' -and $slHtml -match 'biosCheatSheetQrSvg' -and $slHtml -match 'BIOS Cheat Sheet QR Code') "dashboard.html renders Run Complete Next-Steps hero card with embedded Phone BIOS Cheat-Sheet SVG QR"
    $genApplyPath = Join-Path $simUpgRoot 'reports\Apply-FinalOverclock.ps1'
    $genApplyRaw = Get-Content -Path $genApplyPath -Raw
    Assert-True ($genApplyRaw -match 'CPU_SWAP_DETECTED' -and $genApplyRaw -match 'ForceCpuMismatch' -and $genApplyRaw -match 'IgnoreSiliconVector' -and $genApplyRaw -match 'expectedSiliconVector' -and $genApplyRaw -match 'exit 42') "Generated Apply-FinalOverclock.ps1 embeds 4-layer CPU-swap silicon guard with exit 42"

    # End-to-end StrictMode execution tests of generated Apply-FinalOverclock.ps1 against exact top-level 'cores' SmuCtl info JSON!
    $testApplyCopy = Join-Path $simUpgRoot 'reports\Apply-TestExec.ps1'
    Set-Content -Path $testApplyCopy -Value ($genApplyRaw -replace '(?m)^#Requires -RunAsAdministrator\r?\n?', '') -Encoding utf8NoBOM
    $mockLog = Join-Path $simUpgRoot 'mock_smu.log'
    $mockJsonFile = Join-Path $simUpgRoot 'mock_info.json'
    $mockSmuScript = Join-Path $simUpgRoot 'mock_smuctl.ps1'
    Set-Content -Path $mockSmuScript -Value @"
param([Parameter(ValueFromRemainingArguments=`$true)][string[]]`$Rest)
if (`$Rest.Count -gt 0 -and `$Rest[0] -eq 'info') {
    Get-Content -Path '$($mockJsonFile.Replace("'", "''"))' -Raw
    exit 0
}
Add-Content -Path '$($mockLog.Replace("'", "''"))' -Value (`$Rest -join ' ') -Encoding utf8NoBOM
Write-Output '{"ok":true}'
exit 0
"@ -Encoding utf8NoBOM

    $stdHw = $stdState['hardware']
    $stdCoresCount = [int]$stdHw['physicalCores']
    $buildMockInfo = {
        param([string]$cName, [string]$cId, [int]$nCores, [int]$cppcBump = 0)
        $cArr = for ($ci = 0; $ci -lt $nCores; $ci++) {
            $csObj = $stdState['cores']["$ci"]
            [ordered]@{
                logicalCore  = $ci
                ccd          = [int](Get-Prop $csObj 'ccd' 0)
                physicalSlot = [int](Get-Prop $csObj 'physicalSlot' $ci)
                cppcPerfRank = ([int](Get-Prop $csObj 'cppcPerfRank' 180)) + $cppcBump
            }
        }
        # Matches real SmuCtl.exe info schema: 'cores' at TOP LEVEL, NOT inside 'topology'!
        return [ordered]@{
            ok       = $true
            cpu      = [ordered]@{ name = $cName; cpuid = $cId }
            topology = [ordered]@{ physicalCores = $nCores; logicalThreads = ($nCores * 2) }
            cores    = $cArr
        }
    }

    # Case 1: Exact matching CPU -> exits 0 under StrictMode and invokes set-co with full core map
    Remove-Item $mockLog -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $mockJsonFile -Data (& $buildMockInfo ([string]$stdHw['cpuName']) ([string]$stdHw['cpuid']) $stdCoresCount 0)
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $testApplyCopy -SmuCtlPathOverride $mockSmuScript 2>&1 | Out-Null
    $c1Exit = $LASTEXITCODE
    $c1Log = if (Test-Path $mockLog) { Get-Content $mockLog -Raw } else { '' }
    Assert-True ($c1Exit -eq 0 -and $c1Log -match 'set-co --map 0:') "Apply-FinalOverclock.ps1 executes cleanly under StrictMode on matching CPU (top-level cores, exit=$c1Exit)"

    # Case 2: BIOS Game Mode (half cores parked on same CPU/CPUID) -> exits 0 and remaps CO strictly to active slots!
    $halfCores = [Math]::Max(2, [int]($stdCoresCount / 2))
    Remove-Item $mockLog -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $mockJsonFile -Data (& $buildMockInfo ([string]$stdHw['cpuName']) ([string]$stdHw['cpuid']) $halfCores 0)
    $c2Out = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $testApplyCopy -SmuCtlPathOverride $mockSmuScript 2>&1 | Out-String)
    $c2Exit = $LASTEXITCODE
    $c2Log = if (Test-Path $mockLog) { Get-Content $mockLog -Raw } else { '' }
    Assert-True ($c2Exit -eq 0 -and $c2Out -match 'BIOS Game Mode' -and $c2Log -match 'set-co --map 0:' -and $c2Log -notmatch "set-co --map .*${halfCores}:") "Apply-FinalOverclock.ps1 detects BIOS Game Mode ($halfCores/$stdCoresCount cores) and remaps CO strictly to active physical slots (exit=$c2Exit)"

    # Case 3: Different CPU swapped in (e.g. 9950X3D) -> exits 42 CPU_SWAP_DETECTED and writes ZERO SMU commands!
    Remove-Item $mockLog -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $mockJsonFile -Data (& $buildMockInfo 'AMD Ryzen 9 9950X3D 16-Core Processor' '0x00B40F40' 16 0)
    $c3Out = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $testApplyCopy -SmuCtlPathOverride $mockSmuScript 2>&1 | Out-String)
    $c3Exit = $LASTEXITCODE
    Assert-True ($c3Exit -eq 42 -and $c3Out -match 'CPU_SWAP_DETECTED' -and (-not (Test-Path $mockLog))) "Apply-FinalOverclock.ps1 blocks swapped CPU (9950X3D) with exit 42 and ZERO SMU writes (exit=$c3Exit)"

    # Case 4: Same-model RMA die swap (different CPPC vector) -> exits 42, and succeeds with -IgnoreSiliconVector
    Remove-Item $mockLog -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $mockJsonFile -Data (& $buildMockInfo ([string]$stdHw['cpuName']) ([string]$stdHw['cpuid']) $stdCoresCount 5)
    $c4Out = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $testApplyCopy -SmuCtlPathOverride $mockSmuScript 2>&1 | Out-String)
    $c4Exit = $LASTEXITCODE
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $testApplyCopy -SmuCtlPathOverride $mockSmuScript -IgnoreSiliconVector 2>&1 | Out-Null
    $c4OvExit = $LASTEXITCODE
    Assert-True ($c4Exit -eq 42 -and $c4Out -match 'CPU_SWAP_DETECTED' -and $c4OvExit -eq 0) "Apply-FinalOverclock.ps1 catches same-model RMA CPPC swap (exit=$c4Exit) and respects -IgnoreSiliconVector (exit=$c4OvExit)"
}
finally {
    Remove-Item $simUpgRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10d. QuickEdit Freeze Guard, Smart RAM/BIOS Advisory & BIOS Cheat-Sheet QR
# ==============================================================================
Write-Host "`n=== 10d. QuickEdit Guard, Smart RAM/BIOS Pre-Flight & Phone BIOS QR ===" -ForegroundColor Cyan
$qeNoThrow = $true
try { [void](Disable-ConsoleQuickEdit) } catch { $qeNoThrow = $false }
Assert-True $qeNoThrow "Disable-ConsoleQuickEdit runs cleanly without throwing in console or redirected environments"

$adv4Dimm = Get-Am5RamAndBiosAdvisory -DimmCount 4 -TotalGb 64 -ConfiguredMts 6000 -CpuName 'AMD Ryzen 9 9950X3D' -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E'
Assert-True ($adv4Dimm.RamLevel -eq 'WARN' -and $adv4Dimm.RamAdvice -match 'DDR5-3600' -and $adv4Dimm.RamAdvice -match '5200') "Smart RAM advisory flags 4-DIMM 6000 MT/s with 4-DIMM IMC warning"

$advDr6000 = Get-Am5RamAndBiosAdvisory -DimmCount 2 -TotalGb 64 -ConfiguredMts 6000 -CpuName 'AMD Ryzen 5 8400F' -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E'
Assert-True ($advDr6000.RamLevel -eq 'WARN' -and $advDr6000.IsDualRank -and $advDr6000.RamAdvice -match 'EXPO II still defaults to 6000' -and $advDr6000.RamAdvice -match '5600 or 5400') "Smart RAM advisory explains EXPO II defaults to 6000 & suggests manual 5600/5400 step-down on 2x32 GB Dual-Rank"

$advDr5400 = Get-Am5RamAndBiosAdvisory -DimmCount 2 -TotalGb 64 -ConfiguredMts 5400 -CpuName 'AMD Ryzen 5 8400F' -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E'
Assert-True ($advDr5400.RamLevel -eq 'OK' -and $advDr5400.RamHeadline -match 'Dual-Rank Stability Sweet Spot') "Smart RAM advisory recognizes 2x32 GB @ 5400 MT/s as Dual-Rank sweet spot (OK)"

$advSr4800 = Get-Am5RamAndBiosAdvisory -DimmCount 2 -TotalGb 32 -ConfiguredMts 4800 -CpuName 'AMD Ryzen 7 7800X3D' -MbVendor 'MSI' -MbName 'MAG B650 TOMAHAWK'
Assert-True ($advSr4800.RamLevel -eq 'TIP' -and $advSr4800.RamAdvice -match 'BEFORE CPU undervolting' -and $advSr4800.CpuBiosTip -match '7000X3D') "Smart RAM advisory catches 2x16 GB @ 4800 JEDEC (TIP to enable EXPO first) & emits 7000X3D Boost tip"

$qr6Text = Get-BiosCheatSheetQrPayload -Vendor 'ASUS' -CoreOffsets @(-35, -35, -35, -35, -35, -35) -PboPpt $null -ThermalCapC 92
$qr6Svg = Get-QrCodeSvg -Text $qr6Text
Assert-True (([System.Text.Encoding]::UTF8.GetByteCount($qr6Text) -le 106) -and $qr6Svg -match '<svg ' -and $qr6Svg -match 'BIOS Cheat Sheet QR Code') "6-core Phone BIOS Cheat-Sheet QR payload fits V1-V5 (bytes=$([System.Text.Encoding]::UTF8.GetByteCount($qr6Text))) and renders crisp SVG"

$qr16Text = Get-BiosCheatSheetQrPayload -Vendor 'Gigabyte' -CoreOffsets @(-28,-30,-26,-32,-29,-31,-27,-30,-25,-28,-24,-29,-26,-30,-27,-28) -PboPpt 200 -ThermalCapC 90
$qr16Svg = Get-QrCodeSvg -Text $qr16Text
Assert-True (([System.Text.Encoding]::UTF8.GetByteCount($qr16Text) -le 106) -and $qr16Svg -match '<svg ') "16-core Dual-CCD Phone BIOS Cheat-Sheet QR payload fits V1-V5 (bytes=$([System.Text.Encoding]::UTF8.GetByteCount($qr16Text))) and renders crisp SVG"

$qr6Url = Get-BiosCheatSheetQrUrl -Vendor 'ASUS' -CoreOffsets @(-36, -36, -36, -36, -36, -36) -PboPpt $null -ThermalCapC 92
$qr6UrlSvg = Get-QrCodeSvg -Text $qr6Url
Assert-True ($qr6Url -match '^https://undervolty-api\.undervolty\.workers\.dev/b\?v=A&t=92&c=-36x6$' -and ([System.Text.Encoding]::UTF8.GetByteCount($qr6Url) -le 104) -and $qr6UrlSvg -match '<svg ') "6-core Mobile HTTPS BIOS QR URL packs uniformly (-36x6, bytes=$([System.Text.Encoding]::UTF8.GetByteCount($qr6Url))) and renders crisp SVG"

$qr16Url = Get-BiosCheatSheetQrUrl -Vendor 'Gigabyte' -CoreOffsets @(-28,-30,-26,-32,-29,-31,-27,-30,-25,-28,-24,-29,-26,-30,-27,-28) -PboPpt 200 -ThermalCapC 90
$qr16UrlSvg = Get-QrCodeSvg -Text $qr16Url
Assert-True ($qr16Url -match '^https://undervolty-api\.undervolty\.workers\.dev/b\?v=G&t=90&p=200&h=[0-9a-f]{32}$' -and ([System.Text.Encoding]::UTF8.GetByteCount($qr16Url) -le 104) -and $qr16UrlSvg -match '<svg ') "16-core Dual-CCD Mobile HTTPS BIOS QR URL hex-packs cleanly (bytes=$([System.Text.Encoding]::UTF8.GetByteCount($qr16Url))) <= 104B"

# Verify Saved Local Tune History backfill & Web Control Center next-step / post-FullWeek guards
$simHistDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-hist-test-$PID"
try {
    $hCfg = Get-UndervoltConfig -ProfileName Standard
    $hCfg.Paths.StateDir   = Join-Path $simHistDir 'state'
    $hCfg.Paths.StateFile  = Join-Path $simHistDir 'state\state.json'
    $hCfg.Paths.ReportsDir = Join-Path $simHistDir 'reports'
    New-Item -ItemType Directory -Force -Path $hCfg.Paths.StateDir, $hCfg.Paths.ReportsDir | Out-Null

    $mkHistState = {
        param([string]$prof, [string]$ts, [int]$coVal)
        return [ordered]@{
            status = 'COMPLETED'; simulated = $false; profileName = $prof; safetyBufferCo = 1
            startedUtc = $ts; updatedUtc = $ts; completedUtc = $ts
            hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'; physicalCores = 2; coMax = 5 }
            cores = [ordered]@{
                '0' = [ordered]@{ physicalSlot = 0; cppcPerfRank = 208; finalRecommendedCo = $coVal; hardCrashes = 0; softErrors = 0 }
                '1' = [ordered]@{ physicalSlot = 1; cppcPerfRank = 196; finalRecommendedCo = $coVal; hardCrashes = 0; softErrors = 0 }
            }
            soak = [ordered]@{ cleanSecondsElapsed = 1800 }
            finalBench = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 34500.0 }; ycruncherMulti = [ordered]@{ computeTimeSec = 6.01 } }
        }
    }
    Save-JsonAtomic -Path (Join-Path $hCfg.Paths.StateDir 'state.json.pre-upgrade.Express.20261210-180000') -Data (& $mkHistState 'Express' '2026-12-10T11:49:14Z' -35)
    Save-JsonAtomic -Path $hCfg.Paths.StateFile -Data (& $mkHistState 'Overnight' '2026-12-11T04:33:53Z' -36)
    $histSynced = @(Sync-CompletedRunHistory -Config $hCfg)
    Assert-True ($histSynced.Count -eq 2 -and $histSynced[0].profileName -eq 'Overnight' -and $histSynced[1].profileName -eq 'Express' -and (Test-Path (Join-Path $hCfg.Paths.StateDir 'run_history.json'))) "Sync-CompletedRunHistory backfills Express & Overnight into state\run_history.json newest-first"
}
finally {
    Remove-Item $simHistDir -Recurse -Force -ErrorAction SilentlyContinue
}

Assert-True ($webScriptRaw -match 'getNextDeeperProfile' -and $webScriptRaw -match 'FullWeek Tune Complete' -and $webScriptRaw -match 'Saved Local Tune History') "Web Control Center auto-selects next deeper profile, locks launch after FullWeek, and renders Saved Local Tune History"

# Verify Phase 3 OS-jitter immunity (exact Reddit 7800X3D Core 6 1.515% blip at ratio=0.9983 must NOT cap at -5!) & real stretch detection
$redditX3dCurve = @(
    [PSCustomObject]@{ co =   0; scoreOpsPerSec = 5861.393; stretchRatio = 0.9975 }
    [PSCustomObject]@{ co =  -5; scoreOpsPerSec = 5873.512; stretchRatio = 0.9976 }
    [PSCustomObject]@{ co = -10; scoreOpsPerSec = 5784.509; stretchRatio = 0.9983 }
    [PSCustomObject]@{ co = -20; scoreOpsPerSec = 5865.100; stretchRatio = 0.9970 }
    [PSCustomObject]@{ co = -39; scoreOpsPerSec = 5731.849; stretchRatio = 0.9869 }
)
$redditKnee = Select-ClockStretchKnee -CurvePoints $redditX3dCurve -RoughLimit -39 -MinStretchRatio 0.965 -PerfDropPct 1.5
Assert-True ($redditKnee.KneeCo -eq -39 -and $null -eq $redditKnee.TriggeredAt) "Select-ClockStretchKnee ignores 1.515% unstretched OS jitter blip on 7800X3D (ratio=0.9983 -> knee=-39, not -5!)"

$trueStretchCurve = @(
    [PSCustomObject]@{ co =   0; scoreOpsPerSec = 5700.0; stretchRatio = 0.998 }
    [PSCustomObject]@{ co = -20; scoreOpsPerSec = 5790.0; stretchRatio = 0.995 }
    [PSCustomObject]@{ co = -28; scoreOpsPerSec = 5840.0; stretchRatio = 0.992 }
    [PSCustomObject]@{ co = -32; scoreOpsPerSec = 5610.0; stretchRatio = 0.952 }
    [PSCustomObject]@{ co = -36; scoreOpsPerSec = 5420.0; stretchRatio = 0.921 }
)
$trueKnee = Select-ClockStretchKnee -CurvePoints $trueStretchCurve -RoughLimit -36 -MinStretchRatio 0.965 -PerfDropPct 1.5
Assert-True ($trueKnee.KneeCo -eq -28 -and $null -ne $trueKnee.TriggeredAt -and $trueKnee.TriggeredAt.Co -eq -32) "Select-ClockStretchKnee still catches genuine hardware clock stretching (ratio=0.952 at -32 -> caps knee at -28)"

# Verify Microsoft Store WindowsApps pwsh detection & self-healing logon/watch scripts
Assert-True ((Test-IsStoreMsixPwshPath -Path 'C:\Users\alice\AppData\Local\Microsoft\WindowsApps\pwsh.exe') -and (Test-IsStoreMsixPwshPath -Path 'C:\Program Files\WindowsApps\Microsoft.PowerShell_7.7.1.0_x64__8wekyb3d8bbwe\pwsh.exe') -and (-not (Test-IsStoreMsixPwshPath -Path 'C:\Program Files\PowerShell\7\pwsh.exe'))) "Test-IsStoreMsixPwshPath distinguishes Store WindowsApps MSIX pwsh from Win32 Program Files pwsh"

$showStatusRaw = Get-Content -Path (Join-Path $repoRoot 'scripts\Show-Status.ps1') -Raw
$logonHelperRaw = Get-Content -Path (Join-Path $repoRoot 'scripts\Open-DashboardOnLogon.ps1') -Raw
Assert-True ($showStatusRaw -match 'inactivePolls' -and $showStatusRaw -match '-ResumeOnly' -and $logonHelperRaw -match 'runnerActive' -and $logonHelperRaw -match '-ResumeOnly') "Show-Status.ps1 -Watch and Open-DashboardOnLogon.ps1 self-heal orphaned RUNNING states instead of looping forever"

# Verify real completed user state (if present) is cleanly readable by upgrade & telemetry preview helpers (strictly read-only!)
if (Test-Path -Path $repoStatePath) {
    try {
        $liveRoState = Get-Content -Path $repoStatePath -Raw | ConvertFrom-Json -AsHashtable
        if ([string](Get-Prop $liveRoState 'status' '') -eq 'COMPLETED') {
            $roPayload = Build-AnonymousTelemetryPayload -Config $cfg -State $liveRoState
            Assert-True (($roPayload.chipHash -match '^[0-9a-f]{32}$') -and $roPayload.cores.Count -ge 4) "Read-only telemetry payload builder verified cleanly against real completed state.json (avgCO=$($roPayload.avgFinalCo))"
        }
    } catch {
        Assert-True $false "Read-only verification against existing completed state.json failed: $($_.Exception.Message)"
    }
}

# Verify Setup-Environment.ps1 pins a FULL 40-char ZenStates-Core SHA, extracts zero-git HTTPS ZIP cleanly, and rejects short SHAs
$setupPath = Join-Path $repoRoot 'scripts\Setup-Environment.ps1'
$setupRaw = Get-Content -Path $setupPath -Raw
$pinMatch = [regex]::Match($setupRaw, '\$zsPinCommit\s*=\s*''([0-9a-fA-F]+)''')
Assert-True ($pinMatch.Success -and $pinMatch.Groups[1].Value -match '^[0-9a-f]{40}$') "Setup-Environment.ps1 pins a full 40-character ZenStates-Core SHA (got '$($pinMatch.Groups[1].Value)')"

$csprojRaw = Get-Content -Path (Join-Path $repoRoot 'src\SmuCtl\SmuCtl.csproj') -Raw
$smuProgRaw = Get-Content -Path (Join-Path $repoRoot 'src\SmuCtl\Program.cs') -Raw
Assert-True ($csprojRaw -match '<SmuCtlTfm' -and $csprojRaw -match 'net10\.0-windows' -and $csprojRaw -match '<ZenStatesCoreProj' -and $csprojRaw -match '\$\(ZenStatesCoreProj\)' -and $csprojRaw -notmatch 'System\.Diagnostics\.PerformanceCounter') "SmuCtl.csproj parameterizes SmuCtlTfm & ZenStatesCoreProj and drops removed PerformanceCounter package"
Assert-True ($smuProgRaw -match 'PdhAddEnglishCounterW' -and $smuProgRaw -match 'pdh\.dll' -and $smuProgRaw -notmatch 'new PerformanceCounter\(') "SmuCtl Program.cs uses locale-independent Win32 PdhAddEnglishCounterW instead of PerformanceCounter"

$simZsDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-zs-test-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simZsDir | Out-Null
    $setupAst = [System.Management.Automation.Language.Parser]::ParseFile($setupPath, [ref]$null, [ref]$null)
    $zsFnAst = $setupAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-ZenStatesCoreSource' }, $true)
    Assert-True ($null -ne $zsFnAst) "Located Install-ZenStatesCoreSource helper in Setup-Environment.ps1"

    # 1. Verify abbreviated 7-char SHA is rejected immediately
    $shortShaRejected = $false
    try {
        $sbShort = [scriptblock]::Create($zsFnAst.Extent.Text + "`nInstall-ZenStatesCoreSource -DestinationDir `$args[0] -CommitSha '869b7e8'")
        & $sbShort (Join-Path $simZsDir 'dest-short')
    } catch {
        if ($_.Exception.Message -match 'full 40-character') { $shortShaRejected = $true }
    }
    Assert-True $shortShaRejected "Install-ZenStatesCoreSource rejects abbreviated 7-char commit SHAs"

    # 2. Verify zero-git ZIP archive extraction produces DestinationDir\ZenStates-Core.csproj cleanly
    $testSha = '869b7e82572337e5a673e92230edc92bddf0e44b'
    $mockSrcFolder = Join-Path $simZsDir "ZenStates-Core-$testSha"
    New-Item -ItemType Directory -Force -Path $mockSrcFolder | Out-Null
    Set-Content -Path (Join-Path $mockSrcFolder 'ZenStates-Core.csproj') -Value '<Project Sdk="Microsoft.NET.Sdk" />' -Encoding utf8NoBOM
    $mockZip = Join-Path $simZsDir 'mock-zs.zip'
    Compress-Archive -Path $mockSrcFolder -DestinationPath $mockZip -Force
    $mockDest = Join-Path $simZsDir 'vendor\ZenStates-Core-src'
    $sbZip = [scriptblock]::Create($zsFnAst.Extent.Text + "`nInstall-ZenStatesCoreSource -DestinationDir `$args[0] -CommitSha `$args[1] -LocalZipOverride `$args[2]")
    & $sbZip $mockDest $testSha $mockZip
    Assert-True (Test-Path (Join-Path $mockDest 'ZenStates-Core.csproj')) "Install-ZenStatesCoreSource extracts GitHub-style commit ZIP cleanly without requiring git"
}
finally {
    Remove-Item $simZsDir -Recurse -Force -ErrorAction SilentlyContinue
}

# Verify Run-Undervolty.bat remains 100% pure ASCII (<= 127)
$batBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'Run-Undervolty.bat'))
$nonAsciiCount = @($batBytes | Where-Object { $_ -gt 127 }).Count
Assert-True ($nonAsciiCount -eq 0) "Run-Undervolty.bat is 100% pure 7-bit ASCII (non-ASCII bytes=$nonAsciiCount)"

# ==============================================================================
# 10e. CPU-Swap State Mismatch Protection, Zen 5 9950X3D FMax Guard & COMPLETED-Only Apply
# ==============================================================================
Write-Host "`n=== 10e. CPU-Swap Mismatch, Zen 5 9950X3D FMax Guard & COMPLETED-Only Apply ===" -ForegroundColor Cyan

# 1. Get-LiveProcessorIdentity WMI ProcessorId -> CPUID derivation & SmuCtl override
$mockWmi8400 = [PSCustomObject]@{
    Name                      = 'AMD Ryzen 5 8400F 6-Core Processor             '
    ProcessorId               = '178BFBFF00A70F52'
    NumberOfCores             = 6
    NumberOfLogicalProcessors = 12
}
$id8400 = Get-LiveProcessorIdentity -NoCache -MockWmiProcessor $mockWmi8400
Assert-True ($id8400.CpuName -eq 'AMD Ryzen 5 8400F 6-Core Processor' -and $id8400.Cpuid -eq '0x00A70F52' -and $id8400.PhysicalCores -eq 6 -and (-not $id8400.IsX3d)) "Get-LiveProcessorIdentity trims WMI Name & derives exact CPUID 0x00A70F52 from ProcessorId"

$mockSmu9950 = [PSCustomObject]@{
    ok       = $true
    cpu      = [PSCustomObject]@{ name = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40' }
    topology = [PSCustomObject]@{ physicalCores = 16; logicalThreads = 32 }
}
$id9950 = Get-LiveProcessorIdentity -NoCache -MockWmiProcessor $mockWmi8400 -MockSmuInfo $mockSmu9950
Assert-True ($id9950.CpuName -eq 'AMD Ryzen 9 9950X3D 16-Core Processor' -and $id9950.Cpuid -eq '0x00B40F40' -and $id9950.PhysicalCores -eq 16 -and $id9950.IsX3d) "Get-LiveProcessorIdentity SmuCtl override resolves 9950X3D 16C/32T X3D"

# 2. Test-StateMatchesHardware matrix (exact match, BIOS Game Mode subset, CPU swap, core count increase)
$saved8400State = @{
    status = 'COMPLETED'; profileName = 'Express'; simulated = $false
    hardware = @{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6 }
    baseline = @{ allCoreBench = @{ totalScoreOpsPerSec = 30000 } }
    pboEnvelope = @{ selectedName = 'BIOS_Current' }
    cores = @{ '0' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 }; '1' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 }; '2' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 }; '3' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 }; '4' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 }; '5' = @{ roughLimit = -30; perfKnee = -30; finalRecommendedCo = -28 } }
}
$saved9950State = @{
    status = 'COMPLETED'; profileName = 'Standard'; simulated = $false
    hardware = @{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16 }
}
$id9950GameMode = [PSCustomObject]@{ CpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; Cpuid = '0x00B40F40'; PhysicalCores = 8; LogicalThreads = 16 }

$mExact = Test-StateMatchesHardware -State $saved8400State -LiveIdentity $id8400
$mSwap  = Test-StateMatchesHardware -State $saved8400State -LiveIdentity $id9950
$mGm    = Test-StateMatchesHardware -State $saved9950State -LiveIdentity $id9950GameMode
$mInc   = Test-StateMatchesHardware -State @{ simulated = $false; hardware = @{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 8 } } -LiveIdentity $id9950
Assert-True ($mExact.Matches -and (-not $mExact.IsCpuMismatch) -and (-not $mExact.IsGameModeSubset)) "Test-StateMatchesHardware accepts exact matching CPU"
Assert-True ((-not $mSwap.Matches) -and $mSwap.IsCpuMismatch) "Test-StateMatchesHardware flags 8400F -> 9950X3D CPU swap mismatch"
Assert-True ($mGm.Matches -and (-not $mGm.IsCpuMismatch) -and $mGm.IsGameModeSubset) "Test-StateMatchesHardware allows BIOS Game Mode (8C < 16C) when CpuName & Cpuid match"
Assert-True ((-not $mInc.Matches) -and $mInc.IsCpuMismatch) "Test-StateMatchesHardware flags core count increase (8C -> 16C) as mismatch"

$upgMismatch = Test-CanUpgradeStateToProfile -State $saved8400State -TargetProfile 'Standard' -LiveIdentity $id9950
$upgMatch    = Test-CanUpgradeStateToProfile -State $saved8400State -TargetProfile 'Standard' -LiveIdentity $id8400
Assert-True ((-not $upgMismatch.CanUpgrade) -and $upgMismatch.Reason -match 'Hardware mismatch') "Test-CanUpgradeStateToProfile blocks deepening old 8400F state onto 9950X3D"
Assert-True ($upgMatch.CanUpgrade) "Test-CanUpgradeStateToProfile allows deepening matching 8400F state"

# 3. End-to-End CPU Swap Transition + Zen 5 Dual-CCD 9950X3D FMax Guard + Telemetry Rotation
$simSwapDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-cpuswap-9950-$PID"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $simSwapDir 'state'), (Join-Path $simSwapDir 'logs'), (Join-Path $simSwapDir 'reports') | Out-Null
    $old8400Full = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $false
        startedUtc = '2026-12-09T01:00:00Z'; updatedUtc = '2026-12-09T09:00:00Z'; completedUtc = '2026-12-09T09:00:00Z'
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6; coMax = 5 }
        cores = [ordered]@{
            '0' = [ordered]@{ ccd = 0; physicalSlot = 0; cppcPerfRank = 200; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ ccd = 0; physicalSlot = 1; cppcPerfRank = 196; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '2' = [ordered]@{ ccd = 0; physicalSlot = 2; cppcPerfRank = 192; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '3' = [ordered]@{ ccd = 0; physicalSlot = 3; cppcPerfRank = 188; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '4' = [ordered]@{ ccd = 0; physicalSlot = 5; cppcPerfRank = 184; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '5' = [ordered]@{ ccd = 0; physicalSlot = 7; cppcPerfRank = 180; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
        }
        soak = [ordered]@{ cleanSecondsElapsed = 10800 }
        siliconLottery = [ordered]@{ tier = 'Diamond Silicon'; topPercent = 7; percentile = 93 }
    }
    Save-JsonAtomic -Path (Join-Path $simSwapDir 'state\state.json') -Data $old8400Full
    Save-JsonAtomic -Path (Join-Path $simSwapDir 'state\boot_auto_apply.json') -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6; coMap = '0:-36,1:-36,2:-36,3:-36,4:-36,5:-36'
    })
    Set-Content -Path (Join-Path $simSwapDir 'logs\telemetry.csv') -Value "TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV`n2026-12-09T02:00:00Z,Phase2_BinarySearch,OldRun,0,`"0:-36`",65.00,4800.0,4790.0,0.9980,1.1500" -Encoding utf8NoBOM

    # Launch simulated Zen 5 Dual-CCD 9950X3D run over the 8400F state (without -Fresh — auto-detects swap!)
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Simulate `
        -SimIsX3d -SimDualCcd -SimArchGeneration Zen5 -RuntimeRootOverride $simSwapDir | Out-Null
    $swapRunExit = $LASTEXITCODE
    $swapFiles = @(Get-ChildItem -Path (Join-Path $simSwapDir 'state') -Filter 'state.json.cpu-swap.*' -File -ErrorAction SilentlyContinue)
    $rotCsvs   = @(Get-ChildItem -Path (Join-Path $simSwapDir 'logs') -Filter 'telemetry.csv.*.bak' -File -ErrorAction SilentlyContinue)
    $histAfterSwap = Read-JsonShared -Path (Join-Path $simSwapDir 'state\run_history.json')
    $bootAfterSwap = Read-JsonShared -Path (Join-Path $simSwapDir 'state\boot_auto_apply.json')
    $new9950State  = Read-JsonShared -Path (Join-Path $simSwapDir 'state\state.json') -AsHashtable
    $new9950Apply  = Get-Content -Path (Join-Path $simSwapDir 'reports\Apply-FinalOverclock.ps1') -Raw

    Assert-True ($swapRunExit -eq 0 -and $swapFiles.Count -ge 1) "CPU swap auto-archived old 8400F state to state.json.cpu-swap.* and completed 9950X3D run (exit=$swapRunExit)"
    Assert-True ($rotCsvs.Count -ge 1) "CPU swap rotated prior logs\telemetry.csv to telemetry.csv.*.bak"
    Assert-True ($null -ne $histAfterSwap -and @($histAfterSwap).Count -ge 1 -and (@($histAfterSwap | Where-Object { $_.cpuName -match '8400F' }).Count -ge 1)) "CPU swap synced completed 8400F tune into state\run_history.json before archiving"
    Assert-True ($null -ne $bootAfterSwap -and $bootAfterSwap.status -eq 'DISABLED_CPU_CHANGED' -and (-not $bootAfterSwap.installed)) "CPU swap marked stale boot_auto_apply.json as DISABLED_CPU_CHANGED"
    Assert-True ($new9950State.hardware.archGeneration -eq 'Zen5' -and $new9950State.hardware.isX3d -eq $true -and [double]$new9950State.hardware.effectiveMaxTempC -eq 90.0) "Zen 5 Dual-CCD 9950X3D completed with archGeneration=Zen5, isX3d=true, effectiveMaxTempC=90C"
    Assert-True ((-not [string]::IsNullOrWhiteSpace([string](Get-Prop $new9950State 'attemptStartedUtc' ''))) -and ([int](Get-Prop $new9950State 'userSafetyAddCo' -1) -eq 0) -and ($null -ne (Get-Prop $new9950State.cores.'0' 'discoveredFinalCo' $null))) "New state records attemptStartedUtc, userSafetyAddCo=0, and per-core discoveredFinalCo"
    Assert-True (($new9950Apply -notmatch '--fmax') -and ($new9950Apply -match '--tctl 90')) "Zen 5 9950X3D Apply-FinalOverclock.ps1 NEVER emits --fmax and enforces --tctl 90"

    # 4. Non-X3D FMax guard (omit when BIOS_Current or fmaxSteppedDown=false; emit when fmaxSteppedDown=true) + COMPLETED-Only overwrite!
    $fCfg = Get-UndervoltConfig -ProfileName Standard
    $fCfg.Paths.StateDir   = Join-Path $simSwapDir 'fmax_test\state'
    $fCfg.Paths.ReportsDir = Join-Path $simSwapDir 'fmax_test\reports'
    $fCfg.Paths.LogsDir    = Join-Path $simSwapDir 'fmax_test\logs'
    $fCfg.Paths.WorkDir    = Join-Path $simSwapDir 'fmax_test\work'
    Initialize-WorkingDirectories -Config $fCfg

    $nonX3dState = @{
        status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; userSafetyAddCo = 0; simulated = $false
        startedUtc = [DateTime]::UtcNow.ToString('O'); completedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = @{ cpuName = 'AMD Ryzen 5 9600X'; cpuid = '0x00B40F40'; physicalCores = 1; ccds = 1; isX3d = $false; archGeneration = 'Zen5'; effectiveMaxTempC = 92.0; mbVendor = 'ASUS'; mbName = 'ROG STRIX B850-E' }
        pboEnvelope = @{ selectedName = 'Tuned_105W'; ppt = 105; tdc = 85; edc = 155; fmaxMhz = 5450; fmaxSteppedDown = $false; scalar = 1 }
        cores = @{ '0' = @{ logicalCore = 0; ccd = 0; physicalSlot = 0; cppcPerfRank = 200; discoveredFinalCo = -30; finalRecommendedCo = -30; hardCrashes = 0; softErrors = 0 } }
    }
    $artNoDrop = Export-FinalArtifacts -Config $fCfg -State $nonX3dState
    $applyNoDrop = Get-Content -Path $artNoDrop.ApplyScript -Raw
    Assert-True (($applyNoDrop -notmatch '--fmax') -and ($applyNoDrop -match '--ppt 105')) "Non-X3D with fmaxSteppedDown=false omits --fmax while preserving --ppt 105"

    # Mid-run RUNNING status must NOT overwrite existing verified Apply-FinalOverclock.ps1!
    Set-Content -Path $artNoDrop.ApplyScript -Value '# VERIFIED_SENTINEL_DO_NOT_OVERWRITE' -Encoding utf8NoBOM
    $nonX3dState['status'] = 'RUNNING'
    $artMidRun = Export-FinalArtifacts -Config $fCfg -State $nonX3dState
    $applyAfterMidRun = Get-Content -Path $artNoDrop.ApplyScript -Raw
    Assert-True ($null -eq $artMidRun.ApplyScript -and $applyAfterMidRun -match 'VERIFIED_SENTINEL_DO_NOT_OVERWRITE' -and (Test-Path $artMidRun.HtmlDashboard)) "Export-FinalArtifacts skips overwriting Apply-FinalOverclock.ps1 while status=RUNNING (still writes HTML & MD)"

    # Non-X3D with fmaxSteppedDown=true on COMPLETED emits --fmax AND refreshes same-CPU boot_auto_apply.json!
    Save-JsonAtomic -Path (Join-Path $fCfg.Paths.StateDir 'boot_auto_apply.json') -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 5 9600X'; cpuid = '0x00B40F40'; physicalCores = 1; profileName = 'Express'; coMap = '0:-20'; userSafetyAddCo = 0
    })
    $nonX3dState['status'] = 'COMPLETED'
    $nonX3dState.pboEnvelope['fmaxSteppedDown'] = $true
    $nonX3dState.pboEnvelope['fmaxMhz'] = 5350
    $artDropped = Export-FinalArtifacts -Config $fCfg -State $nonX3dState
    $applyDropped = Get-Content -Path $artDropped.ApplyScript -Raw
    $refreshedMeta = Read-JsonShared -Path (Join-Path $fCfg.Paths.StateDir 'boot_auto_apply.json')
    Assert-True (($applyDropped -match '--fmax 5350') -and $refreshedMeta.coMap -eq '0:-30' -and $refreshedMeta.profileName -eq 'Standard') "Non-X3D fmaxSteppedDown=true emits --fmax 5350 on COMPLETED and refreshes same-CPU boot_auto_apply.json"
}
finally {
    Remove-Item $simSwapDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10f. Safety Margin Dial, Unified Boot Status, StartupApproved & Post-Crash Forensics
# ==============================================================================
Write-Host "`n=== 10f. Safety Margin Dial, Unified Boot Status, StartupApproved & Post-Crash Forensics ===" -ForegroundColor Cyan

# 1. Resolve-EffectiveCoreCo exact shared contract math & 0-clamping
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo -36 -UserSafetyAddCo 2 -UserAdjustCo 0) -eq -34) "Resolve-EffectiveCoreCo(-36, +2, 0) == -34"
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo -2 -UserSafetyAddCo 5 -UserAdjustCo 0) -eq 0) "Resolve-EffectiveCoreCo(-2, +5, 0) clamps at 0 (never positive)"
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo -36 -UserSafetyAddCo 0 -UserAdjustCo -2) -eq -38) "Resolve-EffectiveCoreCo(-36, 0, -2) == -38"
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo 2 -UserSafetyAddCo 2 -UserAdjustCo 0) -eq 4) "Resolve-EffectiveCoreCo(+2, +2, 0) == +4"
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo -48 -UserSafetyAddCo 0 -UserAdjustCo -5) -eq -50) "Resolve-EffectiveCoreCo(-48, 0, -5) clamps at -50"

# 2. StartupApproved\Run byte decoding contract
Assert-True (Test-StartupApprovedEnabled -BytesOverride $null -UseBytesOverride) "StartupApproved missing bytes => Enabled"
Assert-True (Test-StartupApprovedEnabled -BytesOverride ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0)) -UseBytesOverride) "StartupApproved even byte (0x02) => Enabled"
Assert-True (-not (Test-StartupApprovedEnabled -BytesOverride ([byte[]](3,0,0,0,0,0,0,0,0,0,0,0)) -UseBytesOverride)) "StartupApproved odd byte (0x03) => Disabled"

# 3. Set-SafetyMarginDial + Install-BootOverclock CLI (-SetSafetyMargin, -DismissCrashAlert, -Status -Json)
$simDialDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-dial-$PID"
try {
    $dCfg = Get-UndervoltConfig -ProfileName Standard
    $dCfg.Paths.StateDir   = Join-Path $simDialDir 'state'
    $dCfg.Paths.StateFile  = Join-Path $simDialDir 'state\state.json'
    $dCfg.Paths.ReportsDir = Join-Path $simDialDir 'reports'
    $dCfg.Paths.LogsDir    = Join-Path $simDialDir 'logs'
    $dCfg.Paths.WorkDir    = Join-Path $simDialDir 'work'
    Initialize-WorkingDirectories -Config $dCfg

    # Legacy state.json WITHOUT discoveredFinalCo -> must backfill & preserve non-destructively!
    Save-JsonAtomic -Path $dCfg.Paths.StateFile -Data ([ordered]@{
        status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true
        startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 9 9950X3D'; cpuid = '0x00B40F40'; physicalCores = 3; ccds = 1; isX3d = $true; archGeneration = 'Zen5'; coMax = 5; effectiveMaxTempC = 90.0 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; ccd = 0; physicalSlot = 0; cppcPerfRank = 200; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ logicalCore = 1; ccd = 0; physicalSlot = 1; cppcPerfRank = 190; finalRecommendedCo = -2; hardCrashes = 0; softErrors = 0 }
            '2' = [ordered]@{ logicalCore = 2; ccd = 0; physicalSlot = 2; cppcPerfRank = 180; finalRecommendedCo = -28; hardCrashes = 0; softErrors = 0 }
        }
    })
    Save-JsonAtomic -Path (Join-Path $dCfg.Paths.StateDir 'post_crash_alert.json') -Data ([ordered]@{
        active = $true; acknowledged = $false; detectedUtc = [DateTime]::UtcNow.ToString('O'); bootTimeUtc = [DateTime]::UtcNow.ToString('O')
        cpuName = 'AMD Ryzen 9 9950X3D'; previousCoMap = '0:-36,1:-2,2:-28'; previousSafetyAddCo = 0; recommendedSafetyAddCo = 2
        attributedCore = 2; hasWhea = $true; bugCheckCount = 0; unexpectedShutdownCount = 1; reason = 'WHEA Core 2'
    })
    Save-JsonAtomic -Path (Join-Path $dCfg.Paths.StateDir 'boot_apply_guard.json') -Data ([ordered]@{ status = 'POST_CRASH_HOLD'; reason = 'WHEA Core 2' })
    Save-JsonAtomic -Path (Join-Path $dCfg.Paths.StateDir 'boot_auto_apply.json') -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 9 9950X3D'; cpuid = '0x00B40F40'; physicalCores = 3; coMap = '0:-36,1:-2,2:-28'; userSafetyAddCo = 0
    })

    # Verify Get-BootAutoApplyStatus truthiness across all edge states!
    $bsHold = Get-BootAutoApplyStatus -Config $dCfg -UseMockTask -MockTask ([PSCustomObject]@{ State = 'Ready' }) -MockIsAdmin $true -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0)) -LiveIdentity $id9950
    Assert-True ((-not $bsHold.isActive) -and $bsHold.effectiveState -eq 'POST_CRASH_HOLD' -and $bsHold.postCrashAlertActive) "Get-BootAutoApplyStatus reports POST_CRASH_HOLD (isActive=false) when crash alert is active"

    # CLI -SetSafetyMargin 2 -CoreAdjustMap "2:3" -NoLiveApply -Json
    $bootCli = Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'
    $dialOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bootCli -SetSafetyMargin 2 -CoreAdjustMap '2:3' -NoLiveApply -Json -RuntimeRootOverride $simDialDir | Out-String).Trim()
    $dialJson = $dialOut | ConvertFrom-Json
    $stDialed = Read-JsonShared -Path $dCfg.Paths.StateFile -AsHashtable
    $alertAfterDial = Read-JsonShared -Path (Join-Path $dCfg.Paths.StateDir 'post_crash_alert.json')
    $metaAfterDial = Read-JsonShared -Path (Join-Path $dCfg.Paths.StateDir 'boot_auto_apply.json')
    Assert-True ($LASTEXITCODE -eq 0 -and $dialJson.ok -and $dialJson.coMap -eq '0:-34,1:0,2:-23') "Install-BootOverclock -SetSafetyMargin 2 -CoreAdjustMap '2:3' computed 0:-34,1:0,2:-23 (actual=$($dialJson.coMap))"
    Assert-True ([int]$stDialed.cores.'0'.discoveredFinalCo -eq -36 -and [int]$stDialed.cores.'1'.discoveredFinalCo -eq -2 -and [int]$stDialed.cores.'2'.discoveredFinalCo -eq -28) "Safety Dial preserved original discoveredFinalCo (-36, -2, -28) non-destructively"
    Assert-True ((-not $alertAfterDial.active) -and $alertAfterDial.acknowledged -and (-not (Test-Path (Join-Path $dCfg.Paths.StateDir 'boot_apply_guard.json'))) -and $metaAfterDial.coMap -eq '0:-34,1:0,2:-23' -and [int]$metaAfterDial.userSafetyAddCo -eq 2) "Safety Dial acknowledged post_crash_alert.json, cleared POST_CRASH_HOLD guard & updated boot_auto_apply.json"

    # Dialing back to 0 + ResetPerCoreAdjustments restores exact discovered limits!
    $dialZeroOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bootCli -SetSafetyMargin 0 -ResetPerCoreAdjustments -NoLiveApply -Json -RuntimeRootOverride $simDialDir | Out-String).Trim()
    $dialZeroJson = $dialZeroOut | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $dialZeroJson.coMap -eq '0:-36,1:-2,2:-28') "Dialing back to +0 with -ResetPerCoreAdjustments restores exact discovered CO (0:-36,1:-2,2:-28)"

    # Elevated task State=Disabled must NEVER show green ACTIVE!
    $id9950Fixture = [PSCustomObject]@{ CpuName = 'AMD Ryzen 9 9950X3D'; Cpuid = '0x00B40F40'; PhysicalCores = 3; LogicalThreads = 6 }
    $bsDis = Get-BootAutoApplyStatus -Config $dCfg -UseMockTask -MockTask ([PSCustomObject]@{ State = 'Disabled' }) -MockIsAdmin $true -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0)) -LiveIdentity $id9950Fixture
    Assert-True ((-not $bsDis.isActive) -and $bsDis.effectiveState -eq 'DISABLED') "Get-BootAutoApplyStatus reports DISABLED (not green ACTIVE) when elevated task State==Disabled"

    # Non-elevated hidden SYSTEM task with boot_auto_apply.json installed=true => ACTIVE; odd StartupApproved => PAUSED_TASK_MANAGER; mismatched CPU => CPU_CHANGED
    $bsNonAdmin = Get-BootAutoApplyStatus -Config $dCfg -UseMockTask -MockTask $null -MockIsAdmin $false -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0)) -LiveIdentity $id9950Fixture
    $bsTmPaused = Get-BootAutoApplyStatus -Config $dCfg -UseMockTask -MockTask $null -MockIsAdmin $false -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](3,0,0,0,0,0,0,0,0,0,0,0)) -LiveIdentity $id9950Fixture
    $bsCpuChanged = Get-BootAutoApplyStatus -Config $dCfg -UseMockTask -MockTask $null -MockIsAdmin $false -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0)) -LiveIdentity $id8400
    Assert-True ($bsNonAdmin.isActive -and $bsNonAdmin.effectiveState -eq 'ACTIVE') "Get-BootAutoApplyStatus reports ACTIVE non-elevated via boot_auto_apply.json when SYSTEM task is hidden"
    Assert-True ((-not $bsTmPaused.isActive) -and $bsTmPaused.effectiveState -eq 'PAUSED_TASK_MANAGER') "Get-BootAutoApplyStatus reports PAUSED_TASK_MANAGER on odd StartupApproved byte"
    Assert-True ((-not $bsCpuChanged.isActive) -and $bsCpuChanged.effectiveState -eq 'CPU_CHANGED' -and $bsCpuChanged.boundCpuMismatch) "Get-BootAutoApplyStatus reports CPU_CHANGED when bound CPU differs from live CPU"

    # CLI -DismissCrashAlert & -Status -Json
    Save-JsonAtomic -Path (Join-Path $dCfg.Paths.StateDir 'post_crash_alert.json') -Data ([ordered]@{ active = $true; acknowledged = $false; reason = 'test' })
    Save-JsonAtomic -Path (Join-Path $dCfg.Paths.StateDir 'boot_apply_guard.json') -Data ([ordered]@{ status = 'POST_CRASH_HOLD'; reason = 'test' })
    $disOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bootCli -DismissCrashAlert -Json -RuntimeRootOverride $simDialDir | Out-String).Trim() | ConvertFrom-Json
    $stJsonOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bootCli -Status -Json -RuntimeRootOverride $simDialDir | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($disOut.ok -and $disOut.alertAcknowledged -and $disOut.guardCleared -and (-not $stJsonOut.postCrashAlertActive)) "Install-BootOverclock -DismissCrashAlert clears alert & POST_CRASH_HOLD; -Status -Json returns valid JSON"
}
finally {
    Remove-Item $simDialDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 4. Invoke-BootProfileSafe.ps1 Active-Run Isolation, StartupApproved Odd-Byte Pause & Post-Crash Forensics (with post-boot-timestamp Kernel-Power 41 + Dual-CCD WHEA 18 + Deduplication!)
$simForensicsDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-forensics-$PID"
$tmpRegRelPath = "Software\UndervoltyTestTmp_$PID"
$tmpRegFullPath = "HKCU:\$tmpRegRelPath"
try {
    New-Item -ItemType Directory -Force -Path $simForensicsDir | Out-Null
    $bootAst2 = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'), [ref]$null, [ref]$null)
    $fnAst2 = $bootAst2.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-SafeBootWrapper' }, $true)
    $fMarker  = Join-Path $simForensicsDir 'applied.marker'
    $fApply   = Join-Path $simForensicsDir 'Dummy-Apply.ps1'
    $fWrapper = Join-Path $simForensicsDir 'Invoke-BootProfileSafe.ps1'
    $fGuard   = Join-Path $simForensicsDir 'boot_apply_guard.json'
    $fMeta    = Join-Path $simForensicsDir 'boot_auto_apply.json'
    $fAlert   = Join-Path $simForensicsDir 'post_crash_alert.json'
    $fLog     = Join-Path $simForensicsDir 'boot_apply.log'
    $fState   = Join-Path $simForensicsDir 'state.json'
    $fMockF   = Join-Path $simForensicsDir 'mock_forensics.json'

    Set-Content -Path $fApply -Value "Set-Content -Path '$($fMarker.Replace("'", "''"))' -Value 'APPLIED' -Encoding utf8NoBOM" -Encoding utf8NoBOM
    $genSb2 = [scriptblock]::Create($fnAst2.Extent.Text + "`nWrite-SafeBootWrapper -TargetWrapperPath `$args[0] -TargetApplyScript `$args[1] -TargetGuardPath `$args[2] -TargetLogPath `$args[3] -WindowMinutes 1 -TargetMetaPath `$args[4]")
    & $genSb2 $fWrapper $fApply $fGuard $fLog $fMeta
    Set-Content -Path $fWrapper -Value ((Get-Content -Path $fWrapper -Raw) -replace '\$guardSec\s*=\s*60', '$guardSec = 0') -Encoding utf8NoBOM

    # Run D: Active-Run Isolation (state.json status=RUNNING < 24h -> must exit 0 WITHOUT applying!)
    Save-JsonAtomic -Path $fState -Data ([ordered]@{ status = 'RUNNING'; updatedUtc = [DateTime]::UtcNow.ToString('O'); hardware = [ordered]@{ threadsPerCore = 2; physicalCores = 12; apicToCoreMap = [ordered]@{ '18' = 7 } } })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $fWrapper -SkipSystemTaskCheck -SkipEventLogForensics | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (-not (Test-Path $fMarker))) "Invoke-BootProfileSafe.ps1 skips apply cleanly when state.json is RUNNING (<24h)"

    # Mark state COMPLETED for subsequent checks
    Save-JsonAtomic -Path $fState -Data ([ordered]@{ status = 'COMPLETED'; updatedUtc = [DateTime]::UtcNow.ToString('O'); hardware = [ordered]@{ threadsPerCore = 2; physicalCores = 12; apicToCoreMap = [ordered]@{ '18' = 7 } } })

    # Run E: Task Manager StartupApproved\Run odd-byte pause
    New-Item -Path $tmpRegFullPath -Force | Out-Null
    Set-ItemProperty -Path $tmpRegFullPath -Name 'Undervolty' -Value ([byte[]](3,0,0,0,0,0,0,0,0,0,0,0)) -Type Binary
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $fWrapper -SkipSystemTaskCheck -SkipEventLogForensics -StartupApprovedRegPathOverride $tmpRegFullPath | Out-Null
    $tmLog = if (Test-Path $fLog) { Get-Content -Path $fLog -Raw } else { '' }
    Assert-True ($LASTEXITCODE -eq 0 -and (-not (Test-Path $fMarker)) -and $tmLog -match 'Paused via Windows Task Manager Startup Apps toggle') "Invoke-BootProfileSafe.ps1 pauses at CO=0 when StartupApproved\Run has odd disabled byte"

    # Run F1: Non-Kernel-Power Event ID 41 must NOT trigger false-positive POST_CRASH_HOLD!
    $tApplied = [DateTime]::UtcNow.AddHours(-2)
    $tBoot    = [DateTime]::UtcNow.AddMinutes(-2)
    $tPostBootLog = $tBoot.AddSeconds(12) # Logged DURING startup of new boot (AFTER bootTimeUtc!)
    Save-JsonAtomic -Path $fMeta -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 9 9950X3D'; coMap = '0:-30,7:-26'
        userSafetyAddCo = 0; lastAppliedUtc = $tApplied.ToString('O'); lastHandledCrashBootUtc = ''
    })
    Save-JsonAtomic -Path $fMockF -Data ([ordered]@{
        wheaEvents   = @()
        systemEvents = @([ordered]@{ eventId = 41; provider = 'SomeNonCrashDriver'; timeUtc = $tPostBootLog.ToString('O') })
    })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $fWrapper -SkipSystemTaskCheck -MockForensicsJsonPath $fMockF -BootTimeUtcOverride ($tBoot.ToString('O')) | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $fMarker) -and (-not (Test-Path $fAlert))) "Invoke-BootProfileSafe.ps1 ignores non-Kernel-Power Event ID 41 (no false-positive POST_CRASH_HOLD)"

    # Run F2: Real post-boot-timestamp Kernel-Power 41 + Dual-CCD WHEA 18 (APIC=18 -> Core 7!) => POST_CRASH_HOLD + post_crash_alert.json!
    Remove-Item -Path $fMarker -Force -ErrorAction SilentlyContinue
    Save-JsonAtomic -Path $fMeta -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 9 9950X3D'; coMap = '0:-30,7:-26'
        userSafetyAddCo = 0; lastAppliedUtc = $tApplied.ToString('O'); lastHandledCrashBootUtc = ''
    })
    Save-JsonAtomic -Path $fMockF -Data ([ordered]@{
        wheaEvents   = @([ordered]@{ apicId = 18; timeUtc = $tPostBootLog.ToString('O') })
        systemEvents = @([ordered]@{ eventId = 41; provider = 'Microsoft-Windows-Kernel-Power'; timeUtc = $tPostBootLog.ToString('O') })
    })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $fWrapper -SkipSystemTaskCheck -MockForensicsJsonPath $fMockF -BootTimeUtcOverride ($tBoot.ToString('O')) | Out-Null
    $pcAlertObj = Read-JsonShared -Path $fAlert
    $pcGuardObj = Read-JsonShared -Path $fGuard
    $pcMetaObj  = Read-JsonShared -Path $fMeta
    Assert-True ($LASTEXITCODE -eq 0 -and (-not (Test-Path $fMarker)) -and $null -ne $pcAlertObj -and $pcAlertObj.active -and (-not $pcAlertObj.acknowledged) -and [int]$pcAlertObj.attributedCore -eq 7 -and $pcAlertObj.hasWhea -and [int]$pcAlertObj.unexpectedShutdownCount -eq 1 -and [int]$pcAlertObj.recommendedSafetyAddCo -eq 2) "Post-crash OS forensics catches post-boot-timestamp Kernel-Power 41 + Dual-CCD WHEA APIC=18 -> Core 7 and writes post_crash_alert.json"
    Assert-True ($null -ne $pcGuardObj -and $pcGuardObj.status -eq 'POST_CRASH_HOLD' -and (Convert-IsoUtcString $pcMetaObj.lastHandledCrashBootUtc) -eq $tBoot.ToString('O')) "Post-crash forensics arms POST_CRASH_HOLD and records lastHandledCrashBootUtc for deduplication"

    # Run F3: Deduplication on same bootTimeUtc after user clears POST_CRASH_HOLD -> applies cleanly!
    Remove-Item -Path $fGuard, $fAlert -Force -ErrorAction SilentlyContinue
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $fWrapper -SkipSystemTaskCheck -MockForensicsJsonPath $fMockF -BootTimeUtcOverride ($tBoot.ToString('O')) | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $fMarker) -and (-not (Test-Path $fAlert))) "Post-crash forensics deduplicates via lastHandledCrashBootUtc and does not re-trigger on same boot"
}
finally {
    Remove-Item -Path $simForensicsDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $tmpRegFullPath -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10g. Auditor P0/P1/P2 Regression Tests (UTC Timestamps, SMT-Off, Arrays, Locale CSV, Prebuilt SmuCtl)
# ==============================================================================
Write-Host "`n=== 10g. Auditor P0/P1/P2 Regressions (UTC, SMT-Off, Arrays, Locale CSV, Prebuilt Release) ===" -ForegroundColor Cyan

# 1. ConvertFrom-UtcTimestamp preserves UTC Kind from PS7 ConvertFrom-Json [DateTime] (never shifts by local timezone!)
$jsonUtcObj = '{"bootTimeUtc":"2026-12-11T03:00:00.0000000Z"}' | ConvertFrom-Json
$parsedBoot = ConvertFrom-UtcTimestamp -Value $jsonUtcObj.bootTimeUtc
Assert-True ($parsedBoot.Kind -eq [System.DateTimeKind]::Utc -and $parsedBoot.Hour -eq 3 -and $parsedBoot.Minute -eq 0 -and (Convert-IsoUtcString $jsonUtcObj.bootTimeUtc) -eq '2026-12-11T03:00:00.0000000Z') "ConvertFrom-UtcTimestamp preserves UTC 03:00Z from PS7 ConvertFrom-Json [DateTime] without local TZ drift"

# 2. Save-JsonAtomic preserves 0-element and 1-element arrays as JSON arrays!
$tmpArr1 = Join-Path ([System.IO.Path]::GetTempPath()) "uf-arr1-$PID.json"
$tmpArr0 = Join-Path ([System.IO.Path]::GetTempPath()) "uf-arr0-$PID.json"
try {
    Save-JsonAtomic -Path $tmpArr1 -Data @([ordered]@{ id = 'single'; profileName = 'Express' })
    Save-JsonAtomic -Path $tmpArr0 -Data @()
    $rawArr1 = (Get-Content -Path $tmpArr1 -Raw).Trim()
    $rawArr0 = (Get-Content -Path $tmpArr0 -Raw).Trim()
    Assert-True ($rawArr1.StartsWith('[') -and $rawArr1.EndsWith(']') -and $rawArr0 -eq '[]') "Save-JsonAtomic serializes 1-element array as [{...}] and empty array as []"
}
finally {
    Remove-Item -Path $tmpArr1, $tmpArr0 -Force -ErrorAction SilentlyContinue
}

# 3. SMT-Off Get-LogicalThreadsForCores returns an array (not scalar [int]!) under StrictMode
$smtOffThreadsRes = Get-LogicalThreadsForCores -Cores @(2) -ThreadsPerCore 1 -UseSmt $false
Assert-True (($smtOffThreadsRes -is [Array]) -and $smtOffThreadsRes.Count -eq 1 -and [int]$smtOffThreadsRes[0] -eq 2) "SMT-Off Get-LogicalThreadsForCores returns [int[]] array (Count=1, [0]=2) under StrictMode"

# 4. Select-ClockStretchKnee handles empty CurvePoints without throwing under StrictMode
$emptyKnee = Select-ClockStretchKnee -CurvePoints @() -RoughLimit -24
Assert-True ($emptyKnee.KneeCo -eq -24 -and $null -eq $emptyKnee.TriggeredAt) "Select-ClockStretchKnee safely handles empty CurvePoints array (KneeCo=-24)"

# 5. Non-US Locale (de-DE) Write-TelemetryRow + attemptStartedUtc filtering in Get-PhaseTemperatureSummary
$simCsvDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-csv-$PID"
$prevCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
try {
    $csvCfg = Get-UndervoltConfig -ProfileName Express
    $csvCfg.Paths.LogsDir = $simCsvDir
    $csvCfg.Paths.TelemetryCsv = Join-Path $simCsvDir 'telemetry.csv'
    New-Item -ItemType Directory -Force -Path $simCsvDir | Out-Null

    # Seed an OLD row from a prior CPU/run before attemptStartedUtc
    Set-Content -Path $csvCfg.Paths.TelemetryCsv -Value "TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV`n2026-12-01T00:00:00.0000000Z,Phase2_BinarySearch,OldCpu,0,`"0:-30`",99.50,4500.0,4490.0,0.9978,1.2500" -Encoding utf8NoBOM

    $attemptStartIso = [DateTime]::UtcNow.AddSeconds(-2).ToString('O')
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
    Write-TelemetryRow -Config $csvCfg -Phase 'Phase2_BinarySearch' -TestName 'NewCpu' -TargetCore '0' -CoMapStr '0:-24' -TctlC 72.5 -ReportedMhz 5200.5 -EffectiveMhz 5180.2 -StretchRatio 0.9961 -VcoreV 1.1825
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture

    $csvRaw = Get-Content -Path $csvCfg.Paths.TelemetryCsv -Raw
    $phSum = Get-PhaseTemperatureSummary -Config $csvCfg -State @{ attemptStartedUtc = $attemptStartIso }
    Assert-True ($csvRaw -match '72\.50,5200\.5,5180\.2,0\.9961,1\.1825' -and $phSum.Contains('Phase2_BinarySearch') -and [double]$phSum['Phase2_BinarySearch'].peakTempC -eq 72.5 -and [int]$phSum['Phase2_BinarySearch'].samples -eq 1) "Write-TelemetryRow writes InvariantCulture dots under de-DE and Get-PhaseTemperatureSummary filters rows by attemptStartedUtc (peak=72.5C, not stale 99.5C)"
}
finally {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
    Remove-Item -Path $simCsvDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 6. Phase 1 hard-crash candidate name extraction + Open-DashboardOnLogon tray guard & legacy marker tolerance
$orchAstSrc = Get-Content -Path $orch -Raw
Assert-True ($orchAstSrc -match "TestName -match '\^PBO-\(\.\+\)\$'" -and $orchAstSrc -match 'ConvertFrom-UtcTimestamp') "Start-OverclockFinder.ps1 extracts Phase 1 candidate name on crash and uses ConvertFrom-UtcTimestamp"

$simLogonTrayDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-logontray-$PID"
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $simLogonTrayDir 'state') | Out-Null
    $finDt = [DateTime]::UtcNow.AddMinutes(-5)
    Save-JsonAtomic -Path (Join-Path $simLogonTrayDir 'state\state.json') -Data ([ordered]@{
        status = 'COMPLETED'; profileName = 'Standard'; updatedUtc = $finDt.ToString('O'); completedUtc = $finDt.ToString('O')
    })
    $traySkipOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Open-DashboardOnLogon.ps1') -RuntimeRootOverride $simLogonTrayDir -AssumeTrayAppActive -DryRun | Out-String).Trim()
    Assert-True ($traySkipOut -eq 'SKIP_TRAY_APP_HANDLES_UI') "Open-DashboardOnLogon skips double-popping browser when Undervolty.exe tray is active ($traySkipOut)"

    # Legacy US-format last_logon_shown.txt (MM/dd/yyyy HH:mm:ss) matches ISO completedUtc within 1.5s tolerance!
    Set-Content -Path (Join-Path $simLogonTrayDir 'state\last_logon_shown.txt') -Value ($finDt.ToString('MM/dd/yyyy HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)) -Encoding utf8NoBOM
    $legacyDedupOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Open-DashboardOnLogon.ps1') -RuntimeRootOverride $simLogonTrayDir -IgnoreHostTrayCheck -DryRun | Out-String).Trim()
    Assert-True ($legacyDedupOut -eq 'SKIP_IDLE') "Open-DashboardOnLogon matches legacy MM/dd/yyyy last_logon_shown.txt cleanly ($legacyDedupOut)"
}
finally {
    Remove-Item -Path $simLogonTrayDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 7. Setup-Environment.ps1 prebuilt SmuCtl-win-x64.zip extractor & Tune History CPU + Rank columns
$simPrebuiltDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-prebuilt-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simPrebuiltDir | Out-Null
    $setupAst2 = [System.Management.Automation.Language.Parser]::ParseFile($setupPath, [ref]$null, [ref]$null)
    $pbFnAst = $setupAst2.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-PrebuiltSmuCtlRelease' }, $true)
    Assert-True ($null -ne $pbFnAst -and $setupRaw -match 'Build-UndervoltyApp\.ps1') "Setup-Environment.ps1 checks prebuilt SmuCtl-win-x64.zip and builds Undervolty.exe when Build-UndervoltyApp.ps1 exists"
    $mockRelSrc = Join-Path $simPrebuiltDir 'src_rel'
    New-Item -ItemType Directory -Force -Path $mockRelSrc | Out-Null
    Set-Content -Path (Join-Path $mockRelSrc 'SmuCtl.exe') -Value ('MOCK_PREBUILT_SMUCTL_BINARY_PAYLOAD' * 4) -Encoding ascii
    $mockRelZip = Join-Path $simPrebuiltDir 'SmuCtl-win-x64.zip'
    Compress-Archive -Path (Join-Path $mockRelSrc '*') -DestinationPath $mockRelZip -Force
    $mockRelDest = Join-Path $simPrebuiltDir 'bin\SmuCtl'
    $pbSb = [scriptblock]::Create($pbFnAst.Extent.Text + "`nInstall-PrebuiltSmuCtlRelease -DestinationDir `$args[0] -LocalZipOverride `$args[1]")
    $pbOk = & $pbSb $mockRelDest $mockRelZip
    Assert-True ($pbOk -and (Test-Path (Join-Path $mockRelDest 'SmuCtl.exe'))) "Install-PrebuiltSmuCtlRelease extracts SmuCtl-win-x64.zip cleanly into bin\SmuCtl"
}
finally {
    Remove-Item -Path $simPrebuiltDir -Recurse -Force -ErrorAction SilentlyContinue
}

$repGenRaw = Get-Content -Path (Join-Path $repoRoot 'scripts\lib\ReportGenerator.ps1') -Raw
Assert-True ($repGenRaw -match '\| Completed \(UTC\) \| CPU \| Profile \|' -and $repGenRaw -match '\| Rank \|' -and $webScriptRaw -match '<th>CPU</th>' -and $webScriptRaw -match '<th>Rank</th>') "Saved Local Tune History includes CPU and Rank columns in both ReportGenerator.ps1 and Start-WebDashboard.ps1"

# 8. MIT License, Dropper-Free Cleanliness, Persistent DataRoot (absolute & relative), Native App SelfTest & WiX v5 MSI Generator
$simInstRoot = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-inst-test-$PID"
try {
    Assert-True ((Test-Path (Join-Path $repoRoot 'LICENSE')) -and (Test-Path (Join-Path $repoRoot 'packaging\License.rtf'))) "MIT LICENSE and packaging\License.rtf exist"
    Assert-True (-not (Test-Path (Join-Path $repoRoot 'src\UndervoltySetup'))) "Legacy custom C# dropper project src\UndervoltySetup has been removed"

    $appCsJoined = (@(Get-ChildItem -Path (Join-Path $repoRoot 'src\UndervoltyApp') -Filter '*.cs' -File | ForEach-Object { Get-Content -Path $_.FullName -Raw })) -join "`n"
    Assert-True ($appCsJoined -notmatch 'WScript\.Shell' -and $appCsJoined -notmatch 'ping -n 2 127\.0\.0\.1') "src\UndervoltyApp contains zero WScript.Shell or cmd self-delete dropper heuristics"

    $simAppDir  = Join-Path $simInstRoot 'LocalApp\Programs\Undervolty'
    $simDataDir = Join-Path $simInstRoot 'LocalApp\Undervolty'
    New-Item -ItemType Directory -Force -Path $simAppDir, $simDataDir | Out-Null

    Assert-True ((Get-DataRoot -RepoRoot $simAppDir) -eq $simAppDir) "Get-DataRoot defaults to RepoRoot when install_manifest.json is absent"
    Save-JsonAtomic -Path (Join-Path $simAppDir 'install_manifest.json') -Data ([ordered]@{
        installMode  = 'msi-peruser'
        version      = '2.5.0'
        dataDir      = '..\..\Undervolty'
    })
    Assert-True ((Get-DataRoot -RepoRoot $simAppDir) -ieq $simDataDir) "Get-DataRoot resolves relative '..\..\Undervolty' from MSI install_manifest.json (SYSTEM-safe across Session 0)"

    $instBuildScript = Join-Path $repoRoot 'scripts\Build-UndervoltyInstaller.ps1'
    Assert-True (Test-Path -Path $instBuildScript) "scripts\Build-UndervoltyInstaller.ps1 exists"
    $webInstScript = Join-Path $repoRoot 'install.ps1'
    Assert-True ((Test-Path -Path $webInstScript) -and ((Get-Content -Path $webInstScript -Raw) -match 'Undervolty-Setup\.msi')) "install.ps1 1-line web installer targets Undervolty-Setup.msi"

    $distTestOut = Join-Path $simInstRoot 'dist_out'
    & $instBuildScript -Version '2.5.0' -OutputDir $distTestOut -Quiet
    $instBuildExit = $LASTEXITCODE
    $wxsOut = Join-Path $distTestOut 'Undervolty.wxs'
    $wxsRaw = if (Test-Path $wxsOut) { Get-Content -Path $wxsOut -Raw } else { '' }
    $wxsXml = $null
    $wxsXmlOk = $false
    if ($wxsRaw) { try { $wxsXml = [xml]$wxsRaw; $wxsXmlOk = $true } catch {} }
    Assert-True ($instBuildExit -eq 0 -and $wxsXmlOk -and $wxsRaw -match 'Version="2\.5\.0\.0"' -and $wxsRaw -match 'Scope="perUser"' -and $wxsRaw -match 'UpgradeCode="8D4A9E72-5C31-4F8B-9A62-1E7D3C5B8F40"' -and $wxsRaw -match 'Manage-Profiles\.ps1' -and $wxsRaw -match 'ProfileVault\.ps1' -and $wxsRaw -match 'profile-vault-and-cloud\.png' -and (Test-Path (Join-Path $distTestOut 'Undervolty-Portable-win-x64.zip')) -and (Test-Path (Join-Path $distTestOut 'SHA256SUMS.txt'))) "Build-UndervoltyInstaller.ps1 (2.5.0) generates valid ICE-clean WiX v5 Undervolty.wxs with ProfileVault & v2.5.0 assets, Portable ZIP, and SHA256SUMS.txt"
    $pkgCgCount = if ($wxsXml) { $wxsXml.Wix.Package.SelectNodes("*[local-name()='ComponentGroup']").Count } else { -1 }
    $fragCgCount = if ($wxsXml) { $wxsXml.Wix.SelectNodes("*[local-name()='Fragment']/*[local-name()='ComponentGroup']").Count } else { -1 }
    $iconId = if ($wxsXml) { [string]$wxsXml.Wix.Package.Icon.Id } else { '' }
    $noDupArpNoModify = ($wxsRaw -notmatch 'Id="ARPNOMODIFY"')
    Assert-True ($pkgCgCount -eq 0 -and $fragCgCount -eq 2 -and $iconId -eq 'UndervoltyIcon.exe' -and $noDupArpNoModify) "WiX v5 Undervolty.wxs places ComponentGroups inside Fragment (not Package), uses ICE50 .exe Icon Id, and avoids duplicate ARPNOMODIFY (pkgCg=$pkgCgCount, fragCg=$fragCgCount, icon=$iconId)"

    $appBinExe = Join-Path $repoRoot 'bin\Undervolty\Undervolty.exe'
    if (Test-Path -Path $appBinExe) {
        $appStFile = Join-Path $simInstRoot 'app_st.json'
        $ap = Start-Process -FilePath $appBinExe -ArgumentList '--selftest' -Wait -PassThru -NoNewWindow -RedirectStandardOutput $appStFile
        $apJson = if (Test-Path $appStFile) { Get-Content -Path $appStFile -Raw | ConvertFrom-Json } else { $null }
        $apChecks = if ($null -ne $apJson -and $null -ne $apJson.checks) { @($apJson.checks) } else { @() }
        Assert-True ($ap.ExitCode -eq 0 -and $null -ne $apJson -and [bool]$apJson.ok -and [int]$apJson.testsPassed -ge 56 -and [int]$apJson.testsFailed -eq 0 -and ($apChecks -contains 'cloud_vault_hash_vector_wmi16') -and ($apChecks -contains 'cloud_vault_hash_vector_hex0x')) "Undervolty.exe --selftest passes all native app, Profile Vault, DataRoot & CloudVaultHash checks ($($apJson.testsPassed) passed, 0 failed)"
    }

    # 9. Real-Hardware Watchdog & Multi-Core Logical Thread Array Regression Checks (v2.4.2)
    $wheaEmptyCheck = @(Get-WheaEventsSince -SinceUtc ([DateTime]::UtcNow.AddMinutes(5)) -ThreadsPerCore 2 -PhysicalCores 8 | Where-Object { $null -ne $_ })
    Assert-True ($wheaEmptyCheck.Count -eq 0) "Get-WheaEventsSince streams cleanly with 0 items when no WHEA events exist (no unary-comma LogicalCore crash)"

    [int[]]$lt8 = Get-LogicalThreadsForCores -Cores @(0..7) -ThreadsPerCore 2 -UseSmt $true
    [int[]]$lt1 = Get-LogicalThreadsForCores -Cores @(2) -ThreadsPerCore 1 -UseSmt $false
    Assert-True ($lt8.Count -eq 16 -and ($lt8 -join ' ') -eq '0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15' -and $lt1.Count -eq 1 -and $lt1[0] -eq 2) "Get-LogicalThreadsForCores produces flat [int[]] for 8C/16T (Count=$($lt8.Count)) and 1C/1T (Count=$($lt1.Count))"

    $wdIsoDir = Join-Path $simInstRoot 'wd_iso'
    $wdCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $wdIsoDir
    $wdPsi = [System.Diagnostics.ProcessStartInfo]::new()
    $wdPsi.FileName = $wdCfg.Paths.SmuCtlExe
    $wdPsi.UseShellExecute = $false
    $wdPsi.CreateNoWindow = $true
    $wdPsi.RedirectStandardOutput = $true
    $wdPsi.RedirectStandardError = $true
    foreach ($a in @('bench', '--core', '0', '--duration-sec', '3')) { $wdPsi.ArgumentList.Add($a) }
    $wdProc = [System.Diagnostics.Process]::Start($wdPsi)
    try {
        $wdRes = Wait-StressProcessWithWatchdog -Config $wdCfg -Process $wdProc -DurationSec 15 -StartUtc ([DateTime]::UtcNow) `
            -Phase 'UnitTest' -TestName 'RealWatchdogPoll' -TargetCores @(0) -ThreadsPerCore 2 -PhysicalCores 6 -ExpectNaturalExit
    }
    finally {
        Stop-ProcessTreeSafe -Process $wdProc
        $wdProc.Dispose()
    }
    Assert-True ($wdRes.Passed -and $wdRes.Status -eq 'PASS') "Real non-simulated Wait-StressProcessWithWatchdog passes under StrictMode (Status=$($wdRes.Status), Reason=$($wdRes.Reason))"

    # 10. v2.5.0 Cross-Language Cloud Vault Hash Parity, Profile Vault E2E, MSI DataRoot & Auditor Regressions
    # 10a. Cross-language CloudVaultHash parity (PowerShell Telemetry.ps1 matches C# Undervolty.exe --selftest exact SHA-256)
    $expectedVaultVector = 'e19963d9c0087aa4fedbcd0519e06e37e13c52f92fd2d0349cdf707074231c4c'
    $psHashWmi16 = Get-CloudVaultHash -BoardIdOverride '11223344-5566-7788-99aa-bbccddeeff00' -CpuidOverride '178BFBFF00A70F52' -CpuNameOverride '  AMD Ryzen 5   8400F 6-Core Processor '
    $psHashHex0x = Get-CloudVaultHash -BoardIdOverride '11223344-5566-7788-99aa-bbccddeeff00' -CpuidOverride '0x00A70F52' -CpuNameOverride '  AMD Ryzen 5   8400F 6-Core Processor '
    Assert-True ($psHashWmi16 -ceq $expectedVaultVector -and $psHashHex0x -ceq $expectedVaultVector) "Telemetry.ps1::Get-CloudVaultHash matches exact C# test vector e19963d9... for both 178BFBFF00A70F52 and 0x00A70F52"

    # 10b. Manage-Profiles.ps1 & ProfileVault.ps1 full isolated lifecycle (Save, List, Load, +2 Safety, CPU-mismatch block, Export/Import, Auto-Save before -Fresh)
    $simVaultDir = Join-Path $simInstRoot 'profile_vault_e2e'
    $manageScript = Join-Path $repoRoot 'scripts\Manage-Profiles.ps1'
    $liveHostId = Get-LiveProcessorIdentity -NoCache
    $hostCpuName = if ($null -ne $liveHostId -and (-not [string]::IsNullOrWhiteSpace($liveHostId.CpuName))) { $liveHostId.CpuName } else { 'AMD Ryzen 5 8400F 6-Core Processor' }
    $hostCpuid = if ($null -ne $liveHostId -and (-not [string]::IsNullOrWhiteSpace($liveHostId.Cpuid))) { $liveHostId.Cpuid } else { '0x00A70F52' }
    $hostCoresCount = if ($null -ne $liveHostId -and $liveHostId.PhysicalCores -ge 2) { [int]$liveHostId.PhysicalCores } else { 6 }

    $vCores = [ordered]@{}
    for ($ci = 0; $ci -lt $hostCoresCount; $ci++) {
        $coSeed = if ($ci -eq 0) { -28 } elseif ($ci -eq 1) { -1 } else { -36 }
        $vCores["$ci"] = [ordered]@{
            logicalCore = $ci; ccd = 0; physicalSlot = $ci; cppcPerfRank = (200 - $ci * 4)
            discoveredFinalCo = $coSeed; userAdjustCo = 0; finalRecommendedCo = $coSeed
            roughLimit = ($coSeed - 2); perfKnee = $coSeed; deepIsolatedLimit = $coSeed; combinedLimit = $coSeed
            hardCrashes = 0; softErrors = 0
        }
    }
    $vaultSeedState = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0; simulated = $false
        startedUtc = '2026-12-11T01:00:00Z'; updatedUtc = '2026-12-11T05:00:00Z'; completedUtc = '2026-12-11T05:00:00Z'
        hardware = [ordered]@{
            cpuName = $hostCpuName; cpuid = $hostCpuid; physicalCores = $hostCoresCount; threadsPerCore = 2; ccds = 1
            isX3d = ($hostCpuName -imatch 'X3D'); archGeneration = 'Zen4'; coMax = 5; effectiveMaxTempC = 92.0
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
        }
        pboEnvelope = [ordered]@{ selectedName = 'High_160W'; ppt = 160; tdc = 120; edc = 180; fmaxMhz = 5225; scalar = 1 }
        cores = $vCores
        finalBench = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 36240.0; peakTempC = 64.8 }; ycruncherMulti = [ordered]@{ computeTimeSec = 5.91; peakTempC = 64.8 } }
        soak = [ordered]@{ cleanSecondsElapsed = 7200 }
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $simVaultDir 'state') | Out-Null
    Save-JsonAtomic -Path (Join-Path $simVaultDir 'state\state.json') -Data $vaultSeedState

    $svJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Save -Name 'BCLK2 105.5 Max' -Notes 'BCLK2 105.5 MHz test' -BclkMhz 105.5 -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $svJson.ok -and $svJson.id -eq 'bclk2-105-5-max' -and [double]$svJson.bclkMhz -eq 105.5 -and (Test-Path (Join-Path $simVaultDir 'profiles\bclk2-105-5-max.json'))) "Manage-Profiles.ps1 -Save writes named profile JSON with BCLK2=105.5 (id=$($svJson.id))"

    $lsJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -List -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $lsJson.ok -and [int]$lsJson.count -eq 1 -and @($lsJson.profiles)[0].id -eq 'bclk2-105-5-max' -and [bool]@($lsJson.profiles)[0].matchesLiveCpu) "Manage-Profiles.ps1 -List returns saved profile with matchesLiveCpu=true"

    $ldJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Load -Id 'bclk2-105-5-max' -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $ldJson.ok -and [int]$ldJson.userSafetyAddCo -eq 0 -and (Test-Path (Join-Path $simVaultDir 'reports\Apply-FinalOverclock.ps1')) -and (Test-Path (Join-Path $simVaultDir 'reports\dashboard.html'))) "Manage-Profiles.ps1 -Load activates profile and regenerates Apply-FinalOverclock.ps1 & dashboard.html"

    $ldSafeJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Load -Id 'bclk2-105-5-max' -AddSafetyMargin 2 -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    $stAfterSafe = Read-JsonShared -Path (Join-Path $simVaultDir 'state\state.json') -AsHashtable
    Assert-True ($LASTEXITCODE -eq 0 -and $ldSafeJson.ok -and [int]$ldSafeJson.userSafetyAddCo -eq 2 -and [int]$stAfterSafe.cores.'0'.finalRecommendedCo -eq -26 -and [int]$stAfterSafe.cores.'0'.discoveredFinalCo -eq -28 -and [int]$stAfterSafe.cores.'1'.finalRecommendedCo -eq 0 -and [int]$stAfterSafe.cores.'1'.discoveredFinalCo -eq -1) "Manage-Profiles.ps1 -Load -AddSafetyMargin 2 shifts CO +2 clamped at 0 while preserving discoveredFinalCo (-28 -> -26, -1 -> 0)"

    # CPU-mismatch block when loading an incompatible CPU profile without -ForceCpuMismatch
    $otherCpuName = if ($hostCpuName -imatch '9950X3D') { 'AMD Ryzen 5 8400F 6-Core Processor' } else { 'AMD Ryzen 9 9950X3D 16-Core Processor' }
    $otherCpuid = if ($hostCpuName -imatch '9950X3D') { '0x00A70F52' } else { '0x00B40F40' }
    $otherState = ConvertTo-OrderedHashtableRecursive -InputObject $vaultSeedState
    $otherState.hardware['cpuName'] = $otherCpuName
    $otherState.hardware['cpuid'] = $otherCpuid
    $vCfgIso = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $simVaultDir
    $otherSaved = Save-NamedProfile -Config $vCfgIso -State $otherState -Name 'Other CPU Tune'
    $mismatchOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Load -Id $otherSaved['id'] -RuntimeRootOverride $simVaultDir 2>&1 | Out-String)
    $mismatchExit = $LASTEXITCODE
    Assert-True ($mismatchExit -ne 0 -and $mismatchOut -match 'CPU mismatch') "Manage-Profiles.ps1 -Load blocks mismatched CPU profile without -ForceCpuMismatch (exit=$mismatchExit)"

    # Export -> Import .uvprofile.json AND Import portable folder
    $expOutDir = Join-Path $simVaultDir 'exports'
    New-Item -ItemType Directory -Force -Path $expOutDir | Out-Null
    $expJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Export -Id 'bclk2-105-5-max' -Path $expOutDir -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $expJson.ok -and $expJson.path -like '*.uvprofile.json' -and (Test-Path $expJson.path)) "Manage-Profiles.ps1 -Export writes portable .uvprofile.json cleanly"

    $impUvJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Import -Path $expJson.path -Name 'Imported UVProfile' -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $impUvJson.ok -and $impUvJson.id -eq 'imported-uvprofile' -and [double]$impUvJson.bclkMhz -eq 105.5) "Manage-Profiles.ps1 -Import loads .uvprofile.json with preserved BCLK2"

    $portSrcDir = Join-Path $simVaultDir 'Undervolty-Portable-Old'
    New-Item -ItemType Directory -Force -Path (Join-Path $portSrcDir 'state') | Out-Null
    Save-JsonAtomic -Path (Join-Path $portSrcDir 'state\state.json') -Data $vaultSeedState
    $impPortJson = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $manageScript -Import -Path $portSrcDir -Name 'Imported Portable Tune' -RuntimeRootOverride $simVaultDir -Json | Out-String).Trim() | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $impPortJson.ok -and $impPortJson.id -eq 'imported-portable-tune') "Manage-Profiles.ps1 -Import ingests portable Undervolty folder (state\state.json)"

    # Auto-save before -Fresh (both direct deduplication and real Start-OverclockFinder -Fresh E2E!)
    $autoFreshDir = Join-Path $simInstRoot 'auto_save_fresh'
    New-Item -ItemType Directory -Force -Path (Join-Path $autoFreshDir 'state') | Out-Null
    $freshSeed8400 = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $false
        startedUtc = '2026-12-10T01:00:00Z'; updatedUtc = '2026-12-10T04:00:00Z'; completedUtc = '2026-12-10T04:00:00Z'
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6; ccds = 1; coMax = 5 }
        cores = [ordered]@{
            '0' = [ordered]@{ ccd = 0; physicalSlot = 0; cppcPerfRank = 200; finalRecommendedCo = -34; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ ccd = 0; physicalSlot = 1; cppcPerfRank = 196; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '2' = [ordered]@{ ccd = 0; physicalSlot = 2; cppcPerfRank = 192; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '3' = [ordered]@{ ccd = 0; physicalSlot = 3; cppcPerfRank = 188; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '4' = [ordered]@{ ccd = 0; physicalSlot = 5; cppcPerfRank = 184; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
            '5' = [ordered]@{ ccd = 0; physicalSlot = 7; cppcPerfRank = 180; finalRecommendedCo = -36; hardCrashes = 0; softErrors = 0 }
        }
    }
    Save-JsonAtomic -Path (Join-Path $autoFreshDir 'state\state.json') -Data $freshSeed8400
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate -RuntimeRootOverride $autoFreshDir | Out-Null
    $afExit = $LASTEXITCODE
    $afProfiles = @(Get-ChildItem -Path (Join-Path $autoFreshDir 'profiles') -Filter 'auto-saved-*.json' -File -ErrorAction SilentlyContinue)
    $afEvents = @(Get-Content -Path (Join-Path $autoFreshDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $afCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $autoFreshDir
    $dedupSecond = Save-AutoProfileBeforeOverwrite -Config $afCfg -State $freshSeed8400
    Assert-True ($afExit -eq 0 -and $afProfiles.Count -eq 1 -and @($afEvents | Where-Object { $_.eventType -eq 'PROFILE_AUTO_SAVED' }).Count -ge 1 -and $null -eq $dedupSecond) "Start-OverclockFinder -Fresh auto-saves prior completed tune into profiles\auto-saved-*.json (PROFILE_AUTO_SAVED) and deduplicates repeats"

    # 10c. MSI DataRoot isolation (ProfilesDir, WorkDir, VendorDir under DataRoot when install_manifest.json exists, SmuCtlExe stays in RepoRoot)
    $msiTestRepo = Join-Path $simInstRoot 'MsiIso\Programs\Undervolty'
    $msiTestData = Join-Path $simInstRoot 'MsiIso\Undervolty'
    New-Item -ItemType Directory -Force -Path (Join-Path $msiTestRepo 'config'), $msiTestData | Out-Null
    Copy-Item -Path (Join-Path $repoRoot 'config\config.json') -Destination (Join-Path $msiTestRepo 'config\config.json') -Force
    Save-JsonAtomic -Path (Join-Path $msiTestRepo 'install_manifest.json') -Data ([ordered]@{
        installMode = 'msi-peruser'; version = '2.5.0'; dataDir = '..\..\Undervolty'
    })
    $prevEnvDataRoot = $env:UNDERVOLTY_DATA_ROOT
    try {
        Remove-Item Env:UNDERVOLTY_DATA_ROOT -ErrorAction SilentlyContinue
        $msiCfg = Get-UndervoltConfig -ProfileName Standard -RepoRootOverride $msiTestRepo
        Assert-True ($msiCfg.IsInstalledMode -and ($msiCfg.DataRoot -ieq $msiTestData) -and ($msiCfg.Paths.ProfilesDir -ieq (Join-Path $msiTestData 'profiles')) -and ($msiCfg.Paths.WorkDir -ieq (Join-Path $msiTestData 'work')) -and ($msiCfg.Paths.VendorDir -ieq (Join-Path $msiTestData 'vendor')) -and ($msiCfg.Paths.SmuCtlExe -ieq (Join-Path $msiTestRepo 'bin\SmuCtl\SmuCtl.exe'))) "MSI install_manifest.json isolates ProfilesDir, WorkDir & VendorDir under DataRoot while keeping SmuCtlExe under RepoRoot"
    }
    finally {
        if ($null -ne $prevEnvDataRoot) { $env:UNDERVOLTY_DATA_ROOT = $prevEnvDataRoot }
    }

    # 10d. Auditor Regressions: Short Username PII Guard (Max/Tom/Pro/ASUS), Watchdog malformed XML + German APIC, THERMAL_LIMIT mitigation, install.ps1 TLS 1.2 + tray stop, README polish
    $prevUserName = $env:USERNAME
    $shortUserOk = $true
    $shortUserBlocksPath = $true
    try {
        $benignJson = '{"coMax":5,"cpuName":"AMD Ryzen 5 Pro 8500G","mbVendor":"ASUSTeK COMPUTER INC.","notes":"custom automated daily tune"}'
        foreach ($shortName in @('Max', 'Tom', 'Pro', 'ASUS')) {
            $env:USERNAME = $shortName
            try { Assert-TelemetryPayloadHasNoPii -JsonText $benignJson } catch { $shortUserOk = $false }
            $leakedBlocked = $false
            try { Assert-TelemetryPayloadHasNoPii -JsonText ('{"leak":"C:\\Users\\' + $shortName + '\\Desktop\\tune.json"}') } catch { $leakedBlocked = $true }
            if (-not $leakedBlocked) { $shortUserBlocksPath = $false }
        }
        $uncBlocked = $false
        try { Assert-TelemetryPayloadHasNoPii -JsonText '{"leak":"\\\\FILESERVER\\Share\\state.json"}' } catch { $uncBlocked = $true }
        Assert-True ($shortUserOk -and $shortUserBlocksPath -and $uncBlocked) "Assert-TelemetryPayloadHasNoPii allows short usernames (Max/Tom/Pro/ASUS) in normal hardware JSON while blocking local & UNC paths"
    }
    finally {
        $env:USERNAME = $prevUserName
    }

    $wheaGoodXml = ConvertFrom-WheaEventXml -XmlText '<Event><EventData><Data Name="ApicId">18</Data><Data Name="ErrorType">Cache Hierarchy Error</Data></EventData></Event>'
    $wheaGermanFallback = ConvertFrom-WheaEventXml -XmlText '<Event><broken-xml' -FallbackMessage 'Schwerwiegender Hardwarefehler. Prozessor-APIC-ID: 18'
    $wheaEnglishFallback = ConvertFrom-WheaEventXml -XmlText '' -FallbackMessage 'Fatal hardware error. Processor APIC ID: 10'
    Assert-True ($wheaGoodXml.ApicId -eq 18 -and $wheaGoodXml.ErrorType -eq 'Cache Hierarchy Error' -and $wheaGermanFallback.ApicId -eq 18 -and $wheaEnglishFallback.ApicId -eq 10) "Watchdog ConvertFrom-WheaEventXml parses valid XML, survives malformed XML with German Prozessor-APIC-ID: 18 fallback, and parses English APIC ID"

    # THERMAL_LIMIT mitigation: never raises CO; default (enableThermalPptStepDown=false) re-asserts Tctl & cools down without PPT capping; opt-in (true) steps down PPT
    $orchAstAll = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $thermMitAst = $orchAstAll.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ThermalLimitMitigation' }, $true)
    Assert-True ($null -ne $thermMitAst -and $orchAstSrc -match "status'\]\s*=\s*'ABORTED_THERMAL_LIMIT'" -and $orchAstSrc -match 'if \(\$ErrorType -eq ''THERMAL_LIMIT''\)' -and $orchAstSrc -match 'Stop-RunForThermalLimit') "Start-OverclockFinder.ps1 routes Phase 0 THERMAL_LIMIT to ABORTED_THERMAL_LIMIT and Phases 2/4/5/6 to Invoke-ThermalLimitMitigation"
    $thermTestScript = @"
Set-StrictMode -Version Latest
`$Simulate = `$true
`$cfg = `$args[0]
`$script:AppliedPpt = 0
`$script:AppliedTctl = 0
`$script:LoggedEvents = [System.Collections.Generic.List[string]]::new()
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Get-EffectiveMaxTempC { param([hashtable]`$State) return 90.0 }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message) `$script:LoggedEvents.Add([string]`$EventType) }
function Save-State { param([hashtable]`$State) }
function Set-SmuPbo { param(`$Config, [Nullable[int]]`$Ppt = `$null, [Nullable[int]]`$Tctl = `$null) if (`$null -ne `$Ppt) { `$script:AppliedPpt = [int]`$Ppt }; if (`$null -ne `$Tctl) { `$script:AppliedTctl = [int]`$Tctl }; return `$true }
function Stop-RunForThermalLimit { param(`$State, `$Phase, `$Reason) throw "THERMAL_ABORT:`$Reason" }
$($thermMitAst.Extent.Text)

# A. Default mode (enableThermalPptStepDown=false): 1st hit re-asserts Tctl only without capping PPT; 2nd hit aborts cleanly
`$stDef = @{ hardware = @{ ccds = 1 }; pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = `$null }; cores = @{ '0' = @{ deepCandidate = -28 } }; thermalMitigations = 0 }
`$okDef1 = Invoke-ThermalLimitMitigation -State `$stDef -Phase 'Phase4_DeepIsolated' -Reason 'Die reached 94.5C'
`$defPptAfter1 = `$stDef.pboEnvelope['ppt']
`$defNameAfter1 = `$stDef.pboEnvelope['selectedName']
`$defAppliedPpt = `$script:AppliedPpt
`$defAppliedTctl = `$script:AppliedTctl
`$defHitCooldownEv = (`$script:LoggedEvents -contains 'THERMAL_COOLDOWN_RETRY')
`$defAbortedOn2 = `$false
try { [void](Invoke-ThermalLimitMitigation -State `$stDef -Phase 'Phase4_DeepIsolated' -Reason 'Die reached 94.5C again') } catch { if (`$_.Exception.Message -match '^THERMAL_ABORT:') { `$defAbortedOn2 = `$true } }

# B. Opt-in mode (enableThermalPptStepDown=true): preserves PPT step-down 140W -> 125W without raising CO
`$optCfg = [PSCustomObject]@{ Safety = [PSCustomObject]@{ enableThermalPptStepDown = `$true } }
`$cfg = `$optCfg
`$script:AppliedPpt = 0
`$stOpt = @{ hardware = @{ ccds = 1 }; pboEnvelope = @{ selectedName = 'High_140W'; ppt = 140 }; cores = @{ '0' = @{ deepCandidate = -28 } }; thermalMitigations = 0 }
`$okOpt = Invoke-ThermalLimitMitigation -State `$stOpt -Phase 'Phase4_DeepIsolated' -Reason 'Die reached 90.5C'
return [PSCustomObject]@{
    DefOk1 = `$okDef1; DefPpt = `$defPptAfter1; DefName = `$defNameAfter1; DefAppliedPpt = `$defAppliedPpt; DefAppliedTctl = `$defAppliedTctl; DefCooldownEv = `$defHitCooldownEv; DefAborted2 = `$defAbortedOn2; DefCo = `$stDef.cores.'0'.deepCandidate
    OptOk = `$okOpt; OptNewPpt = `$stOpt.pboEnvelope.ppt; OptAppliedPpt = `$script:AppliedPpt; OptMitCount = `$stOpt.thermalMitigations; OptCoreCo = `$stOpt.cores.'0'.deepCandidate
}
"@
    $thermRes = & ([scriptblock]::Create($thermTestScript)) $cfg
    Assert-True ($thermRes.DefOk1 -and $null -eq $thermRes.DefPpt -and $thermRes.DefName -eq 'BIOS_Current' -and $thermRes.DefAppliedPpt -eq 0 -and $thermRes.DefAppliedTctl -eq 90 -and $thermRes.DefCooldownEv -and $thermRes.DefAborted2 -and $thermRes.DefCo -eq -28) "Invoke-ThermalLimitMitigation default (enableThermalPptStepDown=false) re-asserts Tctl=90C with zero PPT capping, logs THERMAL_COOLDOWN_RETRY, and aborts on 2nd hit"
    Assert-True ($thermRes.OptOk -and $thermRes.OptNewPpt -eq 125 -and $thermRes.OptAppliedPpt -eq 125 -and $thermRes.OptMitCount -eq 1 -and $thermRes.OptCoreCo -eq -28) "Invoke-ThermalLimitMitigation opt-in (enableThermalPptStepDown=true) lowers PPT (140W -> 125W) without ever raising core CO (-28 preserved)"

    # install.ps1 AST + TLS 1.2 + tray stop before MSI upgrade
    $instErrs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($webInstScript, [ref]$null, [ref]$instErrs)
    $webInstRaw = Get-Content -Path $webInstScript -Raw
    Assert-True ($instErrs.Count -eq 0 -and $webInstRaw -match 'SecurityProtocolType\]::Tls12' -and $webInstRaw -match "\`$ProgressPreference\s*=\s*'SilentlyContinue'" -and $webInstRaw -match "Stop-Process -Name 'Undervolty'") "install.ps1 passes AST syntax, enables TLS 1.2 + silent progress, and stops running Undervolty tray before MSI upgrade"

    # README.md end-user polish & leak check (zero Zero .NET Download, csc.exe, net48, StartupApproved, personal paths; references both v2.5.0 screenshots)
    $readmeRaw = Get-Content -Path (Join-Path $repoRoot 'README.md') -Raw
    $readmeLineCount = @(Get-Content -Path (Join-Path $repoRoot 'README.md')).Count
    $readmeClean = ($readmeRaw -notmatch 'Zero \.NET Download') -and ($readmeRaw -notmatch 'csc\.exe') -and ($readmeRaw -notmatch '\.NET Framework 4\.8|\bnet48\b') -and ($readmeRaw -notmatch 'StartupApproved') -and ($readmeRaw -notmatch $personalRegex)
    $readmeHasShots = ($readmeRaw -match 'docs/assets/native-tray-app\.png') -and ($readmeRaw -match 'docs/assets/profile-vault-and-cloud\.png') -and (Test-Path (Join-Path $repoRoot 'docs\assets\native-tray-app.png')) -and (Test-Path (Join-Path $repoRoot 'docs\assets\profile-vault-and-cloud.png'))
    Assert-True ($readmeClean -and $readmeHasShots -and $readmeLineCount -ge 120 -and $readmeLineCount -le 210) "README.md ($readmeLineCount lines) is clean of internal/dotnet48/csc.exe/personal leaks and links both verified v2.5.0 screenshots"
}
finally {
    Remove-Item -Path $simInstRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10f. Hard-Reboot Resilience, Session 0 Desktop Yield, Post-Abort Safety & eCLK/BCLK2 (v2.5.4)
# ==============================================================================
Write-Host "`n=== 10f. Hard-Reboot Resilience, Session 0 Yield, Aborted Safety & eCLK/BCLK2 (v2.5.4) ===" -ForegroundColor Cyan

# 1. Live effective BCLK ratio math & spread-spectrum normalization
$bclk105 = Get-LiveEffectiveBclkMhz -MockRegMhz 4431 -MockMaxClockMhz 4200
$bclkStock = Get-LiveEffectiveBclkMhz -MockRegMhz 4192 -MockMaxClockMhz 4200
$bclkZero = Get-LiveEffectiveBclkMhz -MockRegMhz 0 -MockMaxClockMhz 4200
Assert-True ([Math]::Abs($bclk105 - 105.5) -lt 0.001 -and [Math]::Abs($bclkStock - 100.0) -lt 0.001 -and [Math]::Abs($bclkZero - 100.0) -lt 0.001) "Get-LiveEffectiveBclkMhz computes 4431/4200=105.500, normalizes spread-spectrum 4192/4200=100.0, and handles 0 safely"

# 2. Positive eCLK CO clamp raised from +10 -> +30 in Config.ps1
Assert-True ((Resolve-EffectiveCoreCo -DiscoveredFinalCo 15 -UserSafetyAddCo 3 -UserAdjustCo 0) -eq 18 -and (Resolve-EffectiveCoreCo -DiscoveredFinalCo 20 -UserSafetyAddCo 15 -UserAdjustCo 0) -eq 30) "Resolve-EffectiveCoreCo supports positive eCLK COs (+15+3=+18) and clamps at +30"

# 3. Session 0 Interactive Desktop Yield Decision Matrix (lock screen vs Win+L vs logon burst vs unlocked desktop vs AutoAdminLogon)
$sessStockLock = [PSCustomObject]@{ ActiveConsoleSessionId = 1; UserName = ''; ConnectState = 0; SessionFlags = 0; IsLocked = $true; IsUnlockedDesktop = $false; IsLogonTransition = $false; ExplorerAgeSec = -1; UserInitRunning = $false; LogonUiRunning = $true }
$sessWinLLock  = [PSCustomObject]@{ ActiveConsoleSessionId = 1; UserName = 'tester'; ConnectState = 0; SessionFlags = 0; IsLocked = $true; IsUnlockedDesktop = $false; IsLogonTransition = $false; ExplorerAgeSec = 600; UserInitRunning = $false; LogonUiRunning = $true }
$sessLogonBurst = [PSCustomObject]@{ ActiveConsoleSessionId = 1; UserName = 'tester'; ConnectState = 0; SessionFlags = 1; IsLocked = $false; IsUnlockedDesktop = $true; IsLogonTransition = $true; ExplorerAgeSec = 4; UserInitRunning = $true; LogonUiRunning = $false }
$sessUnlocked  = [PSCustomObject]@{ ActiveConsoleSessionId = 1; UserName = 'tester'; ConnectState = 0; SessionFlags = 1; IsLocked = $false; IsUnlockedDesktop = $true; IsLogonTransition = $false; ExplorerAgeSec = 180; UserInitRunning = $false; LogonUiRunning = $false }
$sessArsoLock  = [PSCustomObject]@{ ActiveConsoleSessionId = 1; UserName = 'tester'; ConnectState = 0; SessionFlags = 0; IsLocked = $true; IsUnlockedDesktop = $false; IsLogonTransition = $true; ExplorerAgeSec = 10; UserInitRunning = $false; LogonUiRunning = $true }

$dLock   = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessStockLock -MockAutoAdminLogon $false
$dWinL   = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessWinLLock -MockAutoAdminLogon $false
$dBurst  = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessLogonBurst -MockAutoAdminLogon $false
$dUnlock = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessUnlocked -MockAutoAdminLogon $false
$dArso   = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessArsoLock -MockAutoAdminLogon $false
$dAutoB  = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessLogonBurst -MockAutoAdminLogon $true
$dAutoU  = Get-Session0DesktopYieldDecision -GuardEnabledOverride $true -MockSessionState $sessUnlocked -MockAutoAdminLogon $true
Assert-True ((-not $dLock.ShouldYield) -and (-not $dWinL.ShouldYield) -and $dBurst.ShouldYield -and $dUnlock.ShouldYield -and (-not $dArso.ShouldYield) -and $dArso.WaitForLogonBurst -and (-not $dAutoB.ShouldYield) -and $dAutoB.WaitForLogonBurst -and (-not $dAutoU.ShouldYield)) "Session 0 desktop guard continues behind stock/Win+L lock screens, holds CO=0 during locked-screen ARSO burst, yields on user logon & unlocked desktop, and waits out AutoLogon burst cleanly"

# 4. Post-abort safety: stale Apply-FinalOverclock.ps1 removal, zero roughLimit fallback, Set-SafetyMarginDial / Save-NamedProfile / Web API 400 guards, BCLK drift guard (exit 43)
$simV254Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v254-$PID"
try {
    $v254Cfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $simV254Root
    Initialize-WorkingDirectories -Config $v254Cfg

    # Plant orphaned temp file and verify Clear-OrphanedTempFiles sweeps dead-PID *.tmp.* cleanly
    $orphanPath = Join-Path $v254Cfg.Paths.StateDir 'active_run.json.tmp.999999.deadbeef'
    Set-Content -Path $orphanPath -Value '{}' -Encoding utf8NoBOM
    $sweptCount = Clear-OrphanedTempFiles -StateDir $v254Cfg.Paths.StateDir -MinAgeSeconds 0
    Assert-True ($sweptCount -ge 1 -and (-not (Test-Path -Path $orphanPath))) "Clear-OrphanedTempFiles sweeps dead-PID *.tmp.* files cleanly (removed=$sweptCount)"

    # Plant stale Apply-FinalOverclock.ps1 and run Export-FinalArtifacts on ABORTED_BASELINE_UNSTABLE with roughLimit=-8
    $staleApply = Join-Path $v254Cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
    Set-Content -Path $staleApply -Value '# STALE -36 SCRIPT FROM OLD BCLK 100 RUN' -Encoding utf8NoBOM
    $abortedSt = [ordered]@{
        schemaVersion = 2; status = 'ABORTED_BASELINE_UNSTABLE'; abortCategory = 'ECLK_FREQUENCY_CEILING'
        abortReason = 'Core 0 failed Phase 4 at CO=+15'; profileName = 'Overnight'; safetyBufferCo = 1
        bclkMhz = 105.5; simulated = $true; currentPhase = 'Phase4_DeepIsolated'
        startedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
        completedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 2; ccds = 1; coMax = 15; bclkMhz = 105.5; truePeakFmaxMhz = 5222; initialFmaxMhz = 4950; fusedPowerLimitW = 88; effectiveMaxTempC = 92.0 }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 36000 } }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; roughLimit = -8; perfKnee = -8; deepCandidate = 15; deepIsolatedLimit = $null; combinedLimit = $null; finalRecommendedCo = $null; hardCrashes = 6; softErrors = 0 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 200; roughLimit = -10; perfKnee = -10; deepCandidate = -10; deepIsolatedLimit = $null; combinedLimit = $null; finalRecommendedCo = $null; hardCrashes = 0; softErrors = 0 }
        }
    }
    Save-JsonAtomic -Path $v254Cfg.Paths.StateFile -Data $abortedSt
    $abArt = Export-FinalArtifacts -Config $v254Cfg -State $abortedSt
    $abMd = Get-Content -Path $abArt.MarkdownReport -Raw
    $abCc = Get-Content -Path $abArt.CoreCyclerIni -Raw
    Assert-True ((-not (Test-Path -Path $staleApply)) -and ($null -eq $abArt.ApplyScript) -and ($abMd -match 'eCLK / BCLK Frequency Ceiling') -and ($abMd -notmatch 'Negative \*\*8\*\*') -and ($abCc -match 'startValues = 0, 0')) "Export-FinalArtifacts on ABORTED state removes stale Apply-FinalOverclock.ps1, emits eCLK ceiling banner, avoids roughLimit=-8, and writes safe CoreCycler startValues=0, 0"

    $dialBlocked = $false
    try { [void](Set-SafetyMarginDial -Config $v254Cfg -UserSafetyAddCo 2 -NoSave) } catch { $dialBlocked = ($_.Exception.Message -match 'non-COMPLETED') }
    $saveBlocked = $false
    try { [void](Save-NamedProfile -Config $v254Cfg -State $abortedSt -Name 'Should Fail Abort') } catch { $saveBlocked = ($_.Exception.Message -match 'ABORTED|COMPLETED') }
    $abMetrics = Get-ProfileMetricsFromState -Config $v254Cfg -State $abortedSt
    Assert-True ($dialBlocked -and $saveBlocked -and $abMetrics.coreCountFound -eq 0) "Set-SafetyMarginDial, Save-NamedProfile, and ProfileVault metrics strictly block ABORTED states"

    # Open-DashboardOnLogon -DryRun recognizes PAUSED with pauseReason=USER_LOGGED_IN
    $pausedLogonSt = [ordered]@{ status = 'PAUSED'; pauseReason = 'USER_LOGGED_IN'; profileName = 'Overnight'; updatedUtc = [DateTime]::UtcNow.ToString('O') }
    Save-JsonAtomic -Path $v254Cfg.Paths.StateFile -Data $pausedLogonSt
    $logonPausedOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'scripts\Open-DashboardOnLogon.ps1') -RuntimeRootOverride $simV254Root -DryRun | Out-String).Trim()
    Assert-True ($logonPausedOut -eq 'OPEN_PAUSED_ON_LOGON') "Open-DashboardOnLogon -DryRun triggers OPEN_PAUSED_ON_LOGON when Session 0 yields on logon (actual=$logonPausedOut)"

    # APU fusedPowerLimitW=87800 (mW) normalization does NOT unlock High_200W / Uncapped_230W on 1-CCD CPU
    $orchAstV254 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $pboFnAst = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-EffectivePboCandidates' }, $true)
    $apuCheckBlock = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
$($pboFnAst.Extent.Text)
`$apuSt = @{ hardware = @{ ccds = 1; fusedPowerLimitW = 87800 } }
`$cands = @(Get-EffectivePboCandidates -State `$apuSt)
return @(`$cands | ForEach-Object { `$_.name })
"@
    $apuCandNames = @(& ([scriptblock]::Create($apuCheckBlock)) $v254Cfg)
    Assert-True (($apuCandNames -notcontains 'High_200W') -and ($apuCandNames -notcontains 'Uncapped_230W')) "Get-EffectivePboCandidates normalizes Phoenix APU 87800 mW -> 88 W and excludes 200W/230W dual-CCD presets ($($apuCandNames -join ','))"

    # Layer 5 BCLK Drift Guard in generated Apply-FinalOverclock.ps1 (exit 43 on 100.0 -> 105.5 drift, 0 with -ForceBclkMismatch)
    $bclkCompletedSt = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0
        bclkMhz = 100.0; simulated = $true; currentPhase = 'Phase7_FinalBenchmarkAndReport'
        startedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O'); completedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 2; ccds = 1; coMax = 5; bclkMhz = 100.0; initialFmaxMhz = 4750; effectiveMaxTempC = 92.0 }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 4750; fmaxSteppedDown = $false; scalar = 1 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; combinedLimit = -37; discoveredFinalCo = -36; userAdjustCo = 0; finalRecommendedCo = -36 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 200; combinedLimit = -37; discoveredFinalCo = -36; userAdjustCo = 0; finalRecommendedCo = -36 }
        }
    }
    $bclkArt = Export-FinalArtifacts -Config $v254Cfg -State $bclkCompletedSt
    $bclkApplyRaw = Get-Content -Path $bclkArt.ApplyScript -Raw
    $bclkApplyTest = Join-Path $v254Cfg.Paths.ReportsDir 'Apply-BclkGuardTest.ps1'
    Set-Content -Path $bclkApplyTest -Value ($bclkApplyRaw -replace '(?m)^#Requires -RunAsAdministrator\r?\n?', '') -Encoding utf8NoBOM
    $mockBclkSmu = Join-Path $simV254Root 'mock-smu.cmd'
    $mockBclkLog = Join-Path $simV254Root 'mock-smu.log'
    $mockBclkInfo = Join-Path $simV254Root 'mock-info.json'
    Set-Content -Path $mockBclkInfo -Value '{"ok":true,"cpu":{"name":"AMD Ryzen 5 8400F 6-Core Processor","cpuid":"0x00A70F52"},"topology":{"physicalCores":2},"cores":[{"logicalCore":0,"ccd":0,"physicalSlot":0,"cppcPerfRank":208},{"logicalCore":1,"ccd":0,"physicalSlot":1,"cppcPerfRank":200}]}' -Encoding ascii
    Set-Content -Path $mockBclkSmu -Value "@echo off`r`nif `"%1`"==`"info`" (type `"$mockBclkInfo`" & exit /b 0)`r`necho %* >> `"$mockBclkLog`"`r`nexit /b 0" -Encoding ascii

    $driftOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bclkApplyTest -SmuCtlPathOverride $mockBclkSmu -LiveBclkMhzOverride 105.5 2>&1 | Out-String)
    $driftExit = $LASTEXITCODE
    $driftWroteSmu = (Test-Path -Path $mockBclkLog)
    $forceBclkOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $bclkApplyTest -SmuCtlPathOverride $mockBclkSmu -LiveBclkMhzOverride 105.5 -ForceBclkMismatch 2>&1 | Out-String)
    $forceBclkExit = $LASTEXITCODE
    Assert-True ($driftExit -eq 43 -and $driftOut -match 'BCLK_DRIFT_DETECTED' -and (-not $driftWroteSmu) -and $forceBclkExit -eq 0) "Apply-FinalOverclock.ps1 Layer 5 BCLK Drift Guard exits 43 with zero SMU writes on 100.0->105.5 drift (exit=$driftExit) and allows -ForceBclkMismatch (exit=$forceBclkExit)"

    # Simulated eCLK run (-SimBclkMhz 105.5 -SimInjectPhase4CeilingFail): auto-expands coMax to +15 and records ECLK_FREQUENCY_CEILING
    $simEclkDir = Join-Path $simV254Root 'eclk_sim'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate -SimBclkMhz 105.5 -SimInjectPhase4CeilingFail -RuntimeRootOverride $simEclkDir | Out-Null
    $eclkExit = $LASTEXITCODE
    $eclkSt = Get-Content -Path (Join-Path $simEclkDir 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($eclkExit -eq 2 -and $eclkSt.status -eq 'ABORTED_BASELINE_UNSTABLE' -and $eclkSt.abortCategory -eq 'ECLK_FREQUENCY_CEILING' -and [int]$eclkSt.hardware.coMax -eq 15 -and [Math]::Abs([double]$eclkSt.hardware.bclkMhz - 105.5) -lt 0.01 -and [int]$eclkSt.cores.'0'.deepCandidate -eq 15) "Simulated eCLK 105.5 MHz run auto-expands coMax=+15, hits CO=+15 ceiling cleanly, and diagnoses ECLK_FREQUENCY_CEILING (exit=$eclkExit, coMax=$($eclkSt.hardware.coMax), cat=$($eclkSt.abortCategory))"

    # Anti-bootloop positive-CO jump & non-premature ceiling guard in Record-FailureAndBackoff
    $recFailAst = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $abTestScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$script:AbortCalled = `$false
`$script:AbortReason = ''
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) `$script:AbortCalled = `$true; `$script:AbortReason = `$Reason; throw 'ABORT_SENTINEL' }
$($addFailAst.Extent.Text)
$($recFailAst.Extent.Text)

# Case A: threshold consecutive crash (8th) at +2 with coMax=15, adaptive step=6 -> jumps +2 -> +8 (NOT no-op 2, NOT double-jumped 14)
`$abThresh = [int]`$cfg.Safety.maxConsecutiveCrashesPerCore - 1
`$stA = @{ hardware = @{ coMax = 15; physicalCores = 1 }; crashHistory = @(); cores = @{ '0' = @{ hardCrashes = `$abThresh; consecutiveCrashes = `$abThresh; softErrors = 0; bsFailBound = -1; bsPassBound = 2; roughLimit = 2; deepCandidate = 2; combinedCandidate = 2; deepStageIdx = 0; stageOrder = @(0,1,2,3,4); failedOffsets = @() } } }
Record-FailureAndBackoff -State `$stA -Phase 'Phase4_DeepIsolated' -Reason 'test crash' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset 2 -FailedStageIdx 0
`$candA = [int]`$stA.cores['0'].deepCandidate
`$ccA = [int]`$stA.cores['0'].consecutiveCrashes
`$abA = `$script:AbortCalled

# Case B: threshold consecutive crash at +12 with coMax=15 -> jumps +12 -> +15 WITHOUT prematurely aborting before testing +15!
`$script:AbortCalled = `$false
`$stB = @{ hardware = @{ coMax = 15; physicalCores = 1 }; crashHistory = @(); cores = @{ '0' = @{ hardCrashes = `$abThresh; consecutiveCrashes = `$abThresh; softErrors = 0; bsFailBound = -1; bsPassBound = 12; roughLimit = 12; deepCandidate = 12; combinedCandidate = 12; deepStageIdx = 0; stageOrder = @(0,1,2,3,4); failedOffsets = @() } } }
Record-FailureAndBackoff -State `$stB -Phase 'Phase4_DeepIsolated' -Reason 'test crash' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset 12 -FailedStageIdx 0
`$candB = [int]`$stB.cores['0'].deepCandidate
`$abB = `$script:AbortCalled

# Case C: crash at +15 (coMax) -> MUST abort!
`$script:AbortCalled = `$false
`$stC = @{ hardware = @{ coMax = 15; physicalCores = 1 }; crashHistory = @(); cores = @{ '0' = @{ hardCrashes = `$abThresh; consecutiveCrashes = `$abThresh; softErrors = 0; bsFailBound = -1; bsPassBound = 15; roughLimit = 15; deepCandidate = 15; combinedCandidate = 15; deepStageIdx = 0; stageOrder = @(0,1,2,3,4); failedOffsets = @() } } }
try { Record-FailureAndBackoff -State `$stC -Phase 'Phase4_DeepIsolated' -Reason 'test crash' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset 15 -FailedStageIdx 0 } catch {}
`$abC = `$script:AbortCalled

return [PSCustomObject]@{ CandA = `$candA; CcA = `$ccA; AbA = `$abA; CandB = `$candB; AbB = `$abB; AbC = `$abC }
"@
    $abRes = & ([scriptblock]::Create($abTestScript)) $v254Cfg
    Assert-True ($abRes.CandA -eq 8 -and $abRes.CcA -eq 0 -and (-not $abRes.AbA) -and $abRes.CandB -eq 15 -and (-not $abRes.AbB) -and $abRes.AbC) "Record-FailureAndBackoff positive-CO anti-bootloop jumps +2->+8 at adaptive step=6 (actual=$($abRes.CandA)), lands cleanly at +15 without premature abort (CandB=$($abRes.CandB), AbB=$($abRes.AbB)), and aborts at +15 (AbC=$($abRes.AbC))"

    # Generated Invoke-BootProfileSafe.ps1 handles Apply-FinalOverclock exit 43 (BCLK_DRIFT_DETECTED) without tripping TRIPPED bootloop
    $bootInstallScript = Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'
    $bootAst = [System.Management.Automation.Language.Parser]::ParseFile($bootInstallScript, [ref]$null, [ref]$null)
    $wrapFnAst = $bootAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-SafeBootWrapper' }, $true)
    $wrapIsoDir = Join-Path $simV254Root 'boot_bclk_guard'
    New-Item -ItemType Directory -Force -Path $wrapIsoDir | Out-Null
    $mockDriftApply = Join-Path $wrapIsoDir 'Mock-ApplyDrift.ps1'
    Set-Content -Path $mockDriftApply -Value "Write-Host '[BCLK_DRIFT_DETECTED] Live BCLK 105.50 MHz vs tuned 100.00 MHz'`r`nexit 43" -Encoding utf8NoBOM
    $genWrapPath = Join-Path $wrapIsoDir 'Invoke-BootProfileSafe.ps1'
    $genGuardPath = Join-Path $wrapIsoDir 'boot_apply_guard.json'
    $genMetaPath = Join-Path $wrapIsoDir 'boot_auto_apply.json'
    $genLogPath = Join-Path $wrapIsoDir 'boot_apply.log'
    Save-JsonAtomic -Path $genMetaPath -Data ([ordered]@{ installed = $true; status = 'INSTALLED'; lastGuardStatus = 'CLEAR' })
    & ([scriptblock]::Create($wrapFnAst.Extent.Text + "`nWrite-SafeBootWrapper -TargetWrapperPath `$args[0] -TargetApplyScript `$args[1] -TargetGuardPath `$args[2] -TargetLogPath `$args[3] -WindowMinutes 1 -TargetMetaPath `$args[4]")) $genWrapPath $mockDriftApply $genGuardPath $genLogPath $genMetaPath
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $genWrapPath -SkipSystemTaskCheck -SkipEventLogForensics | Out-Null
    $wrapExit = $LASTEXITCODE
    $guardRemains = Test-Path -Path $genGuardPath
    $metaAfterDrift = Read-JsonShared -Path $genMetaPath
    Assert-True ($wrapExit -eq 0 -and (-not $guardRemains) -and [string](Get-Prop $metaAfterDrift 'lastGuardStatus' '') -eq 'BCLK_DRIFT_HOLD' -and [bool](Get-Prop $metaAfterDrift 'installed' $false)) "Invoke-BootProfileSafe.ps1 handles exit 43 BCLK drift cleanly (exit=$wrapExit, guardCleared=$(-not $guardRemains), status=$(Get-Prop $metaAfterDrift 'lastGuardStatus' ''))"

    # Get-BootAutoApplyStatus must report BCLK_DRIFT_HOLD (warn, isActive=false) — NEVER green ACTIVE ON EVERY BOOT!
    $bclkStatusRoot = Join-Path $simV254Root 'bclk_status_check'
    $bclkStatusCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $bclkStatusRoot
    Initialize-WorkingDirectories -Config $bclkStatusCfg
    Save-JsonAtomic -Path (Join-Path $bclkStatusCfg.Paths.StateDir 'boot_auto_apply.json') -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; lastGuardStatus = 'BCLK_DRIFT_HOLD'; bclkMhz = 100.0
        detail = '[BCLK_DRIFT_DETECTED] Live BCLK 105.50 MHz vs tuned 100.00 MHz'
    })
    $bclkDriftStatusObj = Get-BootAutoApplyStatus -Config $bclkStatusCfg -UseMockTask -MockTask ([PSCustomObject]@{ State = 'Ready' }) -MockIsAdmin $true -UseMockStartupApproved -MockStartupApprovedBytes ([byte[]](2,0,0,0,0,0,0,0,0,0,0,0))
    Assert-True ($bclkDriftStatusObj.effectiveState -eq 'BCLK_DRIFT_HOLD' -and (-not $bclkDriftStatusObj.isActive) -and $bclkDriftStatusObj.severity -eq 'warn') "Get-BootAutoApplyStatus reports BCLK_DRIFT_HOLD (warn, isActive=false) instead of misleading green ACTIVE (actual=$($bclkDriftStatusObj.effectiveState), active=$($bclkDriftStatusObj.isActive))"

    # Runtime execution of Overnight Phase 4 Killer-First Fast-Fail Pre-Screen with lastFailedStageIdx=0 (Kagari-AVX2)
    $killerRunRoot = Join-Path $simV254Root 'killer_first_overnight'
    $killerCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $killerRunRoot
    Initialize-WorkingDirectories -Config $killerCfg
    $killerSeedState = [ordered]@{
        schemaVersion = 2; status = 'RUNNING'; simulated = $true; currentPhase = 'Phase4_DeepIsolated'; profileName = 'Overnight'
        safetyBufferCo = 1; userSafetyAddCo = 0; bclkMhz = 105.5; includeCinebench = $false; startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; threadsPerCore = 2; ccds = 1; isX3d = $false; coMin = -40; coMax = 15; bclkMhz = 105.5; initialFmaxMhz = 4950; truePeakFmaxMhz = 5222; effectiveMaxTempC = 92.0; fusedPowerLimitW = 88; apicToCoreMap = @{'0'=0;'1'=0;'2'=1;'3'=1;'4'=2;'5'=2;'6'=3;'7'=3;'8'=4;'9'=4;'10'=5;'11'=5} }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 25000 } }
        pboEnvelope = [ordered]@{ selectedName = 'Tuned_125W'; ppt = 125; tdc = 95; edc = 165; fmaxMhz = 4950; scalar = 1 }
        combined = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = $false }
        soak = [ordered]@{ cleanSecondsElapsed = 0.0; cycleIdx = 0; adjustments = 0; done = $false }
        crashHistory = @()
        cores = [ordered]@{}
    }
    for ($ki = 0; $ki -lt 6; $ki++) {
        $killerSeedState.cores["$ki"] = [ordered]@{
            logicalCore = $ki; physicalSlot = $ki; ccd = 0; ccx = 0; apicIds = @(($ki*2),($ki*2+1)); cppcPerfRank = 200
            bsDone = $true; roughLimit = -20; perfCurveDone = $true; perfCurve = @(); perfKnee = -20
            deepCandidate = $(if ($ki -eq 0) { -18 } else { -20 }); deepStageIdx = 0
            lastFailedStageIdx = $(if ($ki -eq 0) { 0 } else { -1 })
            stageOrder = @(0,1,2,3,4); completedStageNames = @(); fastScreenPassedForCo = $null
            deepDone = ($ki -gt 0); deepIsolatedLimit = $(if ($ki -gt 0) { -20 } else { $null })
            combinedCandidate = $(if ($ki -gt 0) { -20 } else { $null }); combinedLimit = $null; finalRecommendedCo = $null
            hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0; failedOffsets = @()
        }
    }
    Save-JsonAtomic -Path $killerCfg.Paths.StateFile -Data $killerSeedState
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Overnight -Simulate -SkipBootGrace -SimBclkMhz 105.5 -RuntimeRootOverride $killerRunRoot *> $null
    $killerExit = $LASTEXITCODE
    $killerEvents = @(Get-Content -Path $killerCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $firstFsStart = $killerEvents | Where-Object { $_.eventType -eq 'FAST_SCREEN_START' } | Select-Object -First 1
    $firstFsPass = $killerEvents | Where-Object { $_.eventType -eq 'FAST_SCREEN_PASS' } | Select-Object -First 1
    Assert-True ($killerExit -eq 0 -and $null -ne $firstFsStart -and $firstFsStart.message -match 'yCruncher-Kagari-AVX2 45s \+ Prime95-SSE-Huge 45s' -and $null -ne $firstFsPass) "Overnight Phase 4 killer-first fast-fail pre-screen runs lastFailedStageIdx=0 (Kagari-AVX2 45s) FIRST at runtime (msg='$($firstFsStart.message)')"

    # Telemetry.ps1 Build-CloudVaultSavePayload & ConvertFrom-CloudVaultProfileToState preserve positive eCLK COs (+15/+18), bclkMhz, coMax>=15, and reject ABORTED states
    $posEclkState = [ordered]@{
        status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0; bclkMhz = 105.5
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'; physicalCores = 2; ccds = 1; isX3d = $false; coMax = 15; bclkMhz = 105.5; effectiveMaxTempC = 92.0 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; discoveredFinalCo = 15; userAdjustCo = 3; finalRecommendedCo = 18 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 196; discoveredFinalCo = 12; userAdjustCo = 0; finalRecommendedCo = 12 }
        }
    }
    $cvPosPayload = Build-CloudVaultSavePayload -Config $v254Cfg -State $posEclkState -VaultHash ('a' * 64) -ProfileSlug 'eclk-pos-test' -ProfileLabel 'eCLK Positive' -BclkMhz 105.5
    $cvRestored = ConvertFrom-CloudVaultProfileToState -CloudProfile ([ordered]@{
        profileSlug = 'eclk-pos-test'; profileLabel = 'eCLK Positive'; bclkMhz = 105.5; cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'
        physicalCores = 2; ccds = 1; isX3d = $false; tuningProfile = 'Overnight'; avgFinalCo = 15.0; payload = $cvPosPayload
    })
    $cvAbortedBlocked = $false
    try { [void](Build-CloudVaultSavePayload -Config $v254Cfg -State $abortedState -VaultHash ('a' * 64) -ProfileSlug 'bad' -ProfileLabel 'Bad' -BclkMhz 105.5) } catch { $cvAbortedBlocked = $true }
    Assert-True ($cvPosPayload.cores[0].discoveredFinalCo -eq 15 -and $cvPosPayload.cores[0].finalRecommendedCo -eq 18 -and [Math]::Abs([double]$cvRestored.hardware.bclkMhz - 105.5) -lt 0.01 -and [int]$cvRestored.hardware.coMax -ge 18 -and $cvAbortedBlocked) "Telemetry.ps1 Cloud Vault preserves positive eCLK CO (+15/+18), restores bclkMhz=105.5 & coMax>=18, and blocks ABORTED states"

    # Wait-StressProcessWithWatchdog immediately kills child process & returns DESKTOP_YIELD when Session 0 guard sees live unlocked desktop
    $liveSessNow = Get-InteractiveSessionState
    if ($liveSessNow.IsUnlockedDesktop) {
        $yieldProc = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 30') -PassThru -WindowStyle Hidden
        try {
            Set-Session0DesktopGuard -Enabled $true
            $yieldWd = Wait-StressProcessWithWatchdog -Config $v254Cfg -Process $yieldProc -DurationSec 20 `
                -StartUtc ([DateTime]::UtcNow) -TargetCores @(0) -ThreadsPerCore 2 -PhysicalCores 2 -Phase 'YieldTest' -TestName 'DesktopYield'
            Assert-True ($yieldWd.Status -eq 'DESKTOP_YIELD' -and $yieldProc.HasExited) "Wait-StressProcessWithWatchdog detects live unlocked desktop via Win32 WTS, kills worker, and returns DESKTOP_YIELD (status=$($yieldWd.Status), exited=$($yieldProc.HasExited))"
        }
        finally {
            Set-Session0DesktopGuard -Enabled $false
            if (-not $yieldProc.HasExited) { try { $yieldProc.Kill() } catch {} }
            $yieldProc.Dispose()
        }
    }

    # Show-Status.ps1 Get-FreshTelemetrySuffix filters pre-boot & >20s stale rows while accepting fresh samples
    $statusScriptPath = Join-Path $repoRoot 'scripts\Show-Status.ps1'
    $statusAst = [System.Management.Automation.Language.Parser]::ParseFile($statusScriptPath, [ref]$null, [ref]$null)
    $freshTelAst = $statusAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-FreshTelemetrySuffix' }, $true)
    $telFilterCsv = Join-Path $simV254Root 'tel_filter.csv'
    $nowUtcTel = [DateTime]::UtcNow
    $bootUtcTel = $nowUtcTel.AddMinutes(-5)
    $telCheckFn = [scriptblock]::Create($freshTelAst.Extent.Text + "`nreturn (Get-FreshTelemetrySuffix -CsvPath `$args[0] -BootUtc `$args[1] -MaxAgeSec 20)")
    Set-Content -Path $telFilterCsv -Value ("TimestampUtc,Phase,Test,Target,CoMap,TctlC,ReportedMhz,EffectiveMhz,Stretch,VcoreV`n$($nowUtcTel.AddMinutes(-10).ToString('O')),P4,T,0,0:-1,61.00,4913.5,4913.5,1.0,1.10") -Encoding utf8NoBOM
    $preBootRes = & $telCheckFn $telFilterCsv $bootUtcTel
    Set-Content -Path $telFilterCsv -Value ("TimestampUtc,Phase,Test,Target,CoMap,TctlC,ReportedMhz,EffectiveMhz,Stretch,VcoreV`n$($nowUtcTel.AddSeconds(-45).ToString('O')),P4,T,0,0:-1,61.00,4913.5,4913.5,1.0,1.10") -Encoding utf8NoBOM
    $staleRes = & $telCheckFn $telFilterCsv $bootUtcTel
    Set-Content -Path $telFilterCsv -Value ("TimestampUtc,Phase,Test,Target,CoMap,TctlC,ReportedMhz,EffectiveMhz,Stretch,VcoreV`n$($nowUtcTel.AddSeconds(-2).ToString('O')),P4,T,0,0:-1,61.00,4913.5,4913.5,1.0,1.10") -Encoding utf8NoBOM
    $freshRes = & $telCheckFn $telFilterCsv $bootUtcTel
    Assert-True ($preBootRes -eq '' -and $staleRes -eq '' -and $freshRes -eq ' | 61.00C 4913.5MHz') "Show-Status.ps1 Get-FreshTelemetrySuffix filters pre-boot & 45s-stale rows and renders fresh samples (fresh='$freshRes')"

    # Structural AST invariants: Resolve-InterruptedTest precedes Wait-BootGraceCountdown, Phase 4 uses killer-first pre-screen, consecutiveCrashes only resets on full 5-stage pass, Phase 3 skips CO=0 when roughLimit>0, Resume-BootProfileTaskAfterRun guards BCLK drift
    $orchRawV254 = Get-Content -Path $orch -Raw
    $idxResolveCall = $orchRawV254.LastIndexOf('Resolve-InterruptedTest -State $state')
    $idxGraceCall = $orchRawV254.LastIndexOf('Wait-BootGraceCountdown -State $state')
    $p4Ast = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Phase4DeepIsolated' }, $true)
    $p4Text = $p4Ast.Extent.Text
    $ccResetMatches = @([regex]::Matches($p4Text, "consecutiveCrashes'\]\s*=\s*0"))
    $p3Ast = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Phase3ClockStretchMap' }, $true)
    $resumeBootAst = $orchAstV254.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resume-BootProfileTaskAfterRun' }, $true)
    Assert-True ($idxResolveCall -gt 0 -and $idxGraceCall -gt $idxResolveCall -and $p4Text -match 'lastFailedStageIdx' -and $p4Text -match 'killer-first fast-fail pre-screen' -and $ccResetMatches.Count -eq 1 -and $p3Ast.Extent.Text -match 'if \(\$rough -le 0\)' -and $resumeBootAst.Extent.Text -match 'BOOT_TASK_KEPT_DISABLED_BCLK_DRIFT') "Orchestrator AST guarantees Resolve-InterruptedTest before Wait-BootGraceCountdown, killer-first Phase 4, single consecutiveCrashes reset, positive roughLimit Phase 3 skip, and BCLK drift guard in Resume-BootProfileTaskAfterRun"
}
finally {
    Remove-Item -Path $simV254Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10g. Universal Crash-Resilience & Anti-Shutdown Regression Tests (v2.6.0)
# ==============================================================================
Write-Host "`n=== 10g. Universal Crash-Resilience, Phase 2 Multi-Vector, Canary & Cooldown (v2.6.0) ===" -ForegroundColor Cyan

# 1. Phase 2 Kagari AVX2 config split across all 5 profiles (sums preserved & >= 8s floor)
$expectedP2Sums = @{ Express = 32; Standard = 75; Overnight = 300; FullWeek = 600; Quick = 150 }
$p2ConfigOk = $true
$p2ConfigDetail = [System.Collections.Generic.List[string]]::new()
foreach ($pn in @('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')) {
    $pcfg = Get-UndervoltConfig -ProfileName $pn
    $kag = [int](Get-Prop $pcfg.Profile 'binarySearchYcruncherKagariSec' -1)
    $kiz = [int](Get-Prop $pcfg.Profile 'binarySearchYcruncherSec' -1)
    $p95 = [int](Get-Prop $pcfg.Profile 'binarySearchPrime95Sec' -1)
    $pls = [int](Get-Prop $pcfg.Profile 'binarySearchPulseSec' -1)
    $sum = $kag + $kiz + $p95 + $pls
    $p2ConfigDetail.Add("${pn}=${kag}+${kiz}+${p95}+${pls}=${sum}s")
    if ($kag -lt 8 -or $kiz -lt 8 -or $sum -ne $expectedP2Sums[$pn]) {
        $p2ConfigOk = $false
    }
}
Assert-True ($p2ConfigOk -and [int]$cfg.Safety.preStressCanarySec -eq 2 -and [int]$cfg.Safety.hardCrashBackoffMaxStep -eq 6 -and [int]$cfg.Safety.rapidRebootWindowMin -eq 10 -and [int]$cfg.Safety.rapidRebootThreshold -eq 2 -and [int]$cfg.Safety.rapidRebootCooldownSec -eq 90) "v2.6.0 config.json preserves all 5 Phase 2 heavy budgets with Kagari AVX2 >= 8s ($($p2ConfigDetail -join ', ')) and sets safety keys"

$simV260Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v260-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV260Root | Out-Null

    # 2. Isolated CO=0 anchor + upward positive bracket [1..coMax] on CO=0 failure (0 negative probes) + bounded staircase + simulated 0-reboot CANARY_CAUGHT
    $simZeroFailDir = Join-Path $simV260Root 'p2_zero_fail'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Standard -Fresh -Simulate -SkipBootGrace `
        -SimInjectPhase2ZeroFail -RuntimeRootOverride $simZeroFailDir *> $null
    $zfExit = $LASTEXITCODE
    $zfState = Read-JsonShared -Path (Join-Path $simZeroFailDir 'state\state.json') -AsHashtable
    $zfEvents = @(Get-Content -Path (Join-Path $simZeroFailDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $zfCore0Probes = @($zfEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 0 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    $zfCore0NegProbes = @($zfCore0Probes | Where-Object { $_ -lt 0 })
    $zfCore2Probes = @($zfEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 2 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    $zfStaircaseOk = ($zfCore2Probes.Count -ge 4 -and $zfCore2Probes[0] -eq 0 -and $zfCore2Probes[1] -eq -6 -and $zfCore2Probes[2] -eq -12 -and $zfCore2Probes[3] -eq -16)
    for ($pi = 1; $pi -lt $zfCore2Probes.Count; $pi++) {
        if (($zfCore2Probes[$pi - 1] - $zfCore2Probes[$pi]) -gt 6) { $zfStaircaseOk = $false }
    }
    $zfCanaryEvents = @($zfEvents | Where-Object { $_.eventType -in @('CANARY_CAUGHT', 'OPS_PER_APERF_STRETCH') })

    Assert-True ($zfExit -eq 0 -and $zfState.status -eq 'COMPLETED' -and $zfCore0Probes.Count -ge 2 -and $zfCore0Probes[0] -eq 0 -and $zfCore0Probes[1] -eq 5 -and $zfCore0NegProbes.Count -eq 0 -and [int]$zfState.cores.'0'.roughLimit -gt 0) "Phase 2 CO=0 failure brackets upward [1..coMax] with ZERO negative probes (Core 0 probes=$($zfCore0Probes -join ','), roughLimit=$($zfState.cores.'0'.roughLimit), exit=$zfExit)"
    Assert-True $zfStaircaseOk "Phase 2 CPPC-aware decelerating staircase starts at CO=0 -> -6 -> -12 -> -16 with all drops <= 6 (Core 2 probes=$($zfCore2Probes -join ','))"
    # Also directly verify simulated 2s pre-stress canary catches grossly unstable offset (<= limit - 4) as 0-reboot CALC_ERROR
    try {
        Initialize-SmuSimulation -TrueCrashLimits @(-20, -30, -30, -30, -30, -30) -ClockStretchKnees @(-20, -30, -30, -30, -30, -30)
        Set-SmuCoIsolate -Config $cfg -Core 0 -Offset -26 | Out-Null
        $simGrossCanary = Invoke-CoreMicroBenchCanary -Config $cfg -Core 0 -DurationSec 2 -Phase 'Phase2_BinarySearch'
    } finally {
        Disable-SmuSimulation
    }
    Assert-True ($zfCanaryEvents.Count -ge 1 -and (-not $simGrossCanary.Passed) -and $simGrossCanary.Status -eq 'CALC_ERROR' -and $simGrossCanary.CanaryCaught) "Simulated 2s pre-stress canary catches micro-stretch/gross instability as 0-reboot error (events=$($zfCanaryEvents.Count), grossCanary=$($simGrossCanary.Status)/$($simGrossCanary.CanaryCaught))"

    # 3. Non-simulated Invoke-CoreMicroBenchCanary unit test (mock exit 42 -> CALC_ERROR + CanaryCaught; exit 0 ok -> PASS)
    $canaryIsoDir = Join-Path $simV260Root 'canary_unit'
    $canaryCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $canaryIsoDir
    Initialize-WorkingDirectories -Config $canaryCfg
    $mockCanaryFail = Join-Path $canaryIsoDir 'mock-canary-fail.cmd'
    $mockCanaryPass = Join-Path $canaryIsoDir 'mock-canary-pass.cmd'
    Set-Content -Path $mockCanaryFail -Value "@echo off`r`necho {`"ok`":false,`"checksumValid`":false,`"error`":`"CHECKSUM_MISMATCH`"}`r`nexit /b 42" -Encoding ascii
    Set-Content -Path $mockCanaryPass -Value "@echo off`r`necho {`"ok`":true,`"checksumValid`":true,`"scoreOpsPerSec`":5120.5}`r`nexit /b 0" -Encoding ascii

    $canaryCfg.Paths.SmuCtlExe = $mockCanaryFail
    $cFailRes = Invoke-CoreMicroBenchCanary -Config $canaryCfg -Core 2 -DurationSec 1 -ThreadsPerCore 2 -PhysicalCores 6 -Phase 'UnitTest'
    $canaryCfg.Paths.SmuCtlExe = $mockCanaryPass
    $cPassRes = Invoke-CoreMicroBenchCanary -Config $canaryCfg -Core 2 -DurationSec 1 -ThreadsPerCore 2 -PhysicalCores 6 -Phase 'UnitTest'
    Assert-True ($cFailRes.Status -eq 'CALC_ERROR' -and (-not $cFailRes.Passed) -and $cFailRes.CanaryCaught -and $cFailRes.OffendingCore -eq 2 -and $cPassRes.Status -eq 'PASS' -and $cPassRes.Passed -and (-not $cPassRes.CanaryCaught)) "Invoke-CoreMicroBenchCanary catches non-simulated exit 42 as 0-reboot CALC_ERROR (CanaryCaught=$($cFailRes.CanaryCaught)) and passes valid checksum JSON"

    # 4. Adaptive hard-crash backoff (+2 -> +4 -> +6) & monotonic failedOffsets floor helpers + runtime enforcement
    $s1 = Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes 1 -BaseStep 2 -MaxStep 6
    $s2 = Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes 2 -BaseStep 2 -MaxStep 6
    $s3 = Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes 3 -BaseStep 2 -MaxStep 6
    $s4 = Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes 4 -BaseStep 2 -MaxStep 6
    Assert-True ($s1 -eq 2 -and $s2 -eq 4 -and $s3 -eq 6 -and $s4 -eq 6) "Get-AdaptiveHardCrashBackoffStep scales +2 -> +4 -> +6 -> +6 (actual: $s1, $s2, $s3, $s4)"

    $floorEmpty = Get-NextSafeOffsetAboveFailedFloor -CoreObj @{ failedOffsets = @() } -ProposedOffset -20 -CoMax 5
    $floorLow   = Get-NextSafeOffsetAboveFailedFloor -CoreObj @{ failedOffsets = @(-24, -18) } -ProposedOffset -20 -CoMax 5
    $floorEq    = Get-NextSafeOffsetAboveFailedFloor -CoreObj @{ failedOffsets = @(-18) } -ProposedOffset -18 -CoMax 5
    $floorSafe  = Get-NextSafeOffsetAboveFailedFloor -CoreObj @{ failedOffsets = @(-18) } -ProposedOffset -16 -CoMax 5
    $floorCeil  = Get-NextSafeOffsetAboveFailedFloor -CoreObj @{ failedOffsets = @(5) } -ProposedOffset 5 -CoMax 5
    Assert-True ((Get-CoreMaxFailedOffset -CoreObj @{ failedOffsets = @(-24, -18, -30) }) -eq -18 -and (-not $floorEmpty.FloorRaised) -and $floorLow.FloorRaised -and $floorLow.Offset -eq -17 -and $floorEq.FloorRaised -and $floorEq.Offset -eq -17 -and (-not $floorSafe.FloorRaised) -and $floorSafe.Offset -eq -16 -and $floorCeil.CeilingExhausted) "Get-CoreMaxFailedOffset & Get-NextSafeOffsetAboveFailedFloor enforce strict > max(failedOffsets) monotonic floor and detect coMax exhaustion"

    $orchAstV260 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $recFailAst26 = $orchAstV260.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst26 = $orchAstV260.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $clampAst26   = $orchAstV260.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Clamp-LoadedStateSafetyBounds' }, $true)

    $adaptFloorScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($addFailAst26.Extent.Text)
$($recFailAst26.Extent.Text)
$($clampAst26.Extent.Text)

`$st = @{ hardware = @{ coMin = -40; coMax = 5; physicalCores = 1; bclkMhz = 100.0 }; crashHistory = @(); cores = @{ '0' = @{ hardCrashes = 0; consecutiveCrashes = 0; softErrors = 0; bsFailBound = -41; bsPassBound = -20; bsDone = `$true; roughLimit = -20; deepCandidate = -20; deepDone = `$false; deepStageIdx = 0; lastFailedStageIdx = 2; stageOrder = @(2,0,1,3,4); completedStageNames = @(); fastScreenPassedForCo = `$null; canaryPassedForCo = -20; combinedCandidate = -20; failedOffsets = @() } } }
Record-FailureAndBackoff -State `$st -Phase 'Phase4_DeepIsolated' -Reason 'crash 1' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset -20 -FailedStageIdx 2
`$c1 = [int]`$st.cores['0'].deepCandidate
Record-FailureAndBackoff -State `$st -Phase 'Phase4_DeepIsolated' -Reason 'crash 2' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset `$c1 -FailedStageIdx 2
`$c2 = [int]`$st.cores['0'].deepCandidate
Record-FailureAndBackoff -State `$st -Phase 'Phase4_DeepIsolated' -Reason 'crash 3' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset `$c2 -FailedStageIdx 2
`$c3 = [int]`$st.cores['0'].deepCandidate
# Canary soft error must step +1 and preserve lastFailedStageIdx=2 / stageOrder
Record-FailureAndBackoff -State `$st -Phase 'Phase4_DeepIsolated' -Reason 'canary' -ErrorType 'CALC_ERROR' -TargetCore 0 -CandidateOffset `$c3 -FailedStageIdx -1 -PreserveStageOrder
`$c4 = [int]`$st.cores['0'].deepCandidate
`$ordAfterCanary = (@(`$st.cores['0'].stageOrder)) -join ','
`$killerAfterCanary = [int]`$st.cores['0'].lastFailedStageIdx

# Resume monotonic floor check + legacy -StartFromCurrentCo bsPassVerified backfill in Clamp-LoadedStateSafetyBounds
`$stResume = @{
    status = 'RUNNING'; currentPhase = 'Phase6_LongSoak'; bclkMhz = 100.0
    combined = @{ done = `$false }
    hardware = @{ coMin = -40; coMax = 5; bclkMhz = 100.0 }
    cores = @{
        '0' = @{ bsFailBound = -22; bsPassBound = -18; bsDone = `$false; bsInitialized = `$true; roughLimit = -18; deepCandidate = -18; deepDone = `$false; combinedCandidate = -16; finalRecommendedCo = -18; discoveredFinalCo = -18; failedOffsets = @(-22, -16) }
        '1' = @{ bsFailBound = -41; bsPassBound = -20; bsDone = `$false; bsInitialized = `$false; bsSeedOffset = -20; failedOffsets = @() }
    }
}
Clamp-LoadedStateSafetyBounds -State `$stResume
return [PSCustomObject]@{
    C1 = `$c1; C2 = `$c2; C3 = `$c3; C4 = `$c4
    OrderAfterCanary = `$ordAfterCanary; KillerAfterCanary = `$killerAfterCanary
    ResumeFail = [int]`$stResume.cores['0'].bsFailBound
    ResumePass = [int]`$stResume.cores['0'].bsPassBound
    ResumePassVerified = [bool]`$stResume.cores['0'].bsPassVerified
    LegacyRefinePassVerified = [bool]`$stResume.cores['1'].bsPassVerified
    ResumeDeep = [int]`$stResume.cores['0'].deepCandidate
    ResumeComb = [int]`$stResume.cores['0'].combinedCandidate
    ResumeFin  = [int]`$stResume.cores['0'].finalRecommendedCo
}
"@
    $afRes = & ([scriptblock]::Create($adaptFloorScript)) $cfgStandard
    Assert-True ($afRes.C1 -eq -18 -and $afRes.C2 -eq -14 -and $afRes.C3 -eq -8 -and $afRes.C4 -eq -7 -and $afRes.OrderAfterCanary -eq '2,0,1,3,4' -and $afRes.KillerAfterCanary -eq 2) "Record-FailureAndBackoff applies adaptive +2 -> +4 -> +6 (-20->-18->-14->-8), soft +1 (-7), and preserves killer-first order on canary catch"
    Assert-True ($afRes.ResumeFail -eq -16 -and $afRes.ResumePass -eq 5 -and (-not $afRes.ResumePassVerified) -and (-not $afRes.LegacyRefinePassVerified) -and $afRes.ResumeDeep -eq -15 -and $afRes.ResumeComb -eq -15 -and $afRes.ResumeFin -eq -15) "Clamp-LoadedStateSafetyBounds enforces monotonic failedOffsets floor (-16 -> next safe -15) and keeps uninitialized legacy Refine seed bsPassVerified=false"

    # 5. Rolling 10-minute rapid-reboot cooldown scaling
    $nowRef = [DateTime]::UtcNow
    $plan0    = Get-RapidRebootCooldownPlan -CrashHistory @() -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    $plan1    = Get-RapidRebootCooldownPlan -CrashHistory @(@{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-2).ToString('O') }) -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    $plan2    = Get-RapidRebootCooldownPlan -CrashHistory @(@{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-8).ToString('O') }, @{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-1).ToString('O') }) -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    $planSoft = Get-RapidRebootCooldownPlan -CrashHistory @(@{ type = 'CALC_ERROR'; timestampUtc = $nowRef.AddMinutes(-2).ToString('O') }, @{ type = 'WHEA_ERROR'; timestampUtc = $nowRef.AddMinutes(-1).ToString('O') }) -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    $planOld  = Get-RapidRebootCooldownPlan -CrashHistory @(@{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-15).ToString('O') }, @{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-12).ToString('O') }) -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    $planMix  = Get-RapidRebootCooldownPlan -CrashHistory @(@{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-15).ToString('O') }, @{ type = 'HARD_CRASH'; timestampUtc = $nowRef.AddMinutes(-2).ToString('O') }) -NormalSettleSec 25 -CooldownSec 90 -WindowMinutes 10 -ThresholdCount 2 -NowUtc $nowRef
    Assert-True ((-not $plan0.Triggered) -and $plan0.EffectiveSettleSec -eq 25 -and (-not $plan1.Triggered) -and $plan1.EffectiveSettleSec -eq 25 -and $plan2.Triggered -and $plan2.RecentHardCrashes -eq 2 -and $plan2.EffectiveSettleSec -eq 90 -and (-not $planSoft.Triggered) -and $planSoft.EffectiveSettleSec -eq 25 -and (-not $planOld.Triggered) -and $planOld.EffectiveSettleSec -eq 25 -and (-not $planMix.Triggered) -and $planMix.RecentHardCrashes -eq 1 -and $planMix.EffectiveSettleSec -eq 25) "Get-RapidRebootCooldownPlan scales 25s -> 90s ONLY on >=2 HARD_CRASH within 10m (ignores soft errors & >10m old crashes)"

    # 6. ConvertFrom-BcdEditCurrentOutput unit tests + read-only Test-SystemDoctor.ps1 check
    $bcdIgnoreSample = "Windows Boot Loader`n-------------------`nidentifier              {current}`ndevice                  partition=C:`nbootstatuspolicy        IgnoreAllFailures`nrecoveryenabled         Yes"
    $bcdRecOffSample = "Windows Boot Loader`n-------------------`nidentifier              {current}`nbootstatuspolicy        DisplayAllFailures`nrecoveryenabled         No"
    $bcdStockSample  = "Windows Boot Loader`n-------------------`nidentifier              {current}`ndevice                  partition=C:`nbootstatuspolicy        DisplayAllFailures`nrecoveryenabled         Yes"
    $b1 = ConvertFrom-BcdEditCurrentOutput -RawText $bcdIgnoreSample -ExitCode 0
    $b2 = ConvertFrom-BcdEditCurrentOutput -RawText $bcdRecOffSample -ExitCode 0
    $b3 = ConvertFrom-BcdEditCurrentOutput -RawText $bcdStockSample -ExitCode 0
    $b4 = ConvertFrom-BcdEditCurrentOutput -RawText 'The boot configuration data store could not be opened. Access is denied.' -ExitCode 1
    Assert-True ($b1.Parsed -and $b1.Status -eq 'PASS' -and $b1.WinReProtected -and $b2.Parsed -and $b2.Status -eq 'PASS' -and $b2.WinReProtected -and $b3.Parsed -and $b3.Status -eq 'INFO' -and (-not $b3.WinReProtected) -and $b3.Fix -match 'IgnoreAllFailures' -and $b3.Fix -match 'DisplayAllFailures' -and (-not $b4.Parsed) -and $b4.Status -eq 'INFO') "ConvertFrom-BcdEditCurrentOutput classifies IgnoreAllFailures/recoveryenabled=No as PASS, stock default as INFO with revert tip, and error/unparseable as INFO"

    $docScriptPath = Join-Path $repoRoot 'scripts\Test-SystemDoctor.ps1'
    $docSrcRaw = Get-Content -Path $docScriptPath -Raw
    $docHasNoWrite = ($docSrcRaw -notmatch 'bcdedit(\.exe)?\s+/set\b')
    $docJsonOut = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $docScriptPath -Json | Out-String).Trim() | ConvertFrom-Json
    $bcdDocCheck = @($docJsonOut.checks | Where-Object { $_.name -eq 'Windows Boot Recovery Policy' } | Select-Object -First 1)
    Assert-True ($docHasNoWrite -and $bcdDocCheck.Count -eq 1 -and ($bcdDocCheck[0].status -in @('PASS', 'WARN', 'INFO'))) "Test-SystemDoctor.ps1 -Json includes strictly read-only 'Windows Boot Recovery Policy' check (status=$($bcdDocCheck[0].status), zero bcdedit /set)"
}
finally {
    Remove-Item -Path $simV260Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10h. Session 0 Cinebench Guards, Desktop A/B Bench, Deferred Reports & eCLK Telemetry (v2.7.0)
# ==============================================================================
Write-Host "`n=== 10h. Session 0 Cinebench Guards, A/B Bench, Deferred Reports & eCLK Telemetry (v2.7.0) ===" -ForegroundColor Cyan

$simV270Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v270-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV270Root | Out-Null
    $v270Cfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $simV270Root
    Initialize-WorkingDirectories -Config $v270Cfg

    # 1. Session 0 / non-interactive Cinebench guard (0ms skip) + idle CPU watchdog (StuckNoCpu)
    Assert-True ((Test-CinebenchHeadlessSession0 -SessionIdOverride 0 -UserInteractiveOverride $true) -and (Test-CinebenchHeadlessSession0 -SessionIdOverride 1 -UserInteractiveOverride $false) -and (-not (Test-CinebenchHeadlessSession0 -SessionIdOverride 1 -UserInteractiveOverride $true))) "Test-CinebenchHeadlessSession0 flags Session 0 or non-interactive and allows interactive Session > 0"

    $cbSw = [System.Diagnostics.Stopwatch]::StartNew()
    $cbS0 = Invoke-Cinebench2024 -Config $v270Cfg -Mode Multi -SessionIdOverride 0 -UserInteractiveOverride $true
    $cbSw.Stop()
    Assert-True ((-not $cbS0.Ok) -and $cbS0.SkippedSession0 -and (-not $cbS0.StuckNoCpu) -and $cbS0.Mode -eq 'Multi' -and $cbS0.Score -eq 0.0 -and $cbS0.PeakTempC -eq 0.0 -and $cbS0.Reason -match 'Session 0' -and $cbS0.Reason -match 'Run A/B Bench' -and $cbSw.Elapsed.TotalSeconds -lt 2.0) "Invoke-Cinebench2024 returns immediately in Session 0 with SkippedSession0=true and zero launch (elapsed=$([Math]::Round($cbSw.Elapsed.TotalMilliseconds, 0))ms)"

    $mockIdleCb = Join-Path $simV270Root 'mock-idle-cb.cmd'
    Set-Content -Path $mockIdleCb -Value "@echo off`r`nping -n 8 127.0.0.1 >nul`r`nexit /b 0" -Encoding ascii
    $v270IdleCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $simV270Root
    $v270IdleCfg.Paths.CinebenchExe = $mockIdleCb
    $cbIdleSw = [System.Diagnostics.Stopwatch]::StartNew()
    $cbIdle = Invoke-Cinebench2024 -Config $v270IdleCfg -Mode Multi -SessionIdOverride 1 -UserInteractiveOverride $true -IdleWatchdogSec 2 -IdleWatchdogMinCpuSec 2.0
    $cbIdleSw.Stop()
    Assert-True ((-not $cbIdle.Ok) -and (-not $cbIdle.SkippedSession0) -and $cbIdle.StuckNoCpu -and $cbIdle.Reason -match 'stalled with <2s CPU activity' -and $cbIdleSw.Elapsed.TotalSeconds -lt 7.0) "Invoke-Cinebench2024 CPU-activity watchdog kills idle/hung process cleanly with StuckNoCpu=true (elapsed=$([Math]::Round($cbIdleSw.Elapsed.TotalSeconds, 1))s)"

    # 2. -BenchmarkAbOnly -Simulate preserves discoveredFinalCo/userAdjustCo while updating baseline & finalBench (with auto-included Cinebench)
    $simAbRoot = Join-Path $simV270Root 'ab_bench_sim'
    $abCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $simAbRoot
    Initialize-WorkingDirectories -Config $abCfg
    $abSeedCores = [ordered]@{}
    for ($aci = 0; $aci -lt 6; $aci++) {
        $discSeed = -30 - $aci
        $uAdjSeed = if ($aci -eq 0) { 1 } else { 0 }
        $effSeed = Resolve-EffectiveCoreCo -DiscoveredFinalCo $discSeed -UserSafetyAddCo 2 -UserAdjustCo $uAdjSeed
        $abSeedCores["$aci"] = [ordered]@{
            logicalCore = $aci; physicalSlot = $aci; ccd = 0; ccx = 0; cppcPerfRank = (200 - $aci * 4)
            roughLimit = ($discSeed - 2); perfKnee = $discSeed; deepIsolatedLimit = ($discSeed - 1); combinedLimit = ($discSeed - 1)
            discoveredFinalCo = $discSeed; userAdjustCo = $uAdjSeed; finalRecommendedCo = $effSeed
            hardCrashes = 0; softErrors = 0; failedOffsets = @()
        }
    }
    $abSeedState = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 2
        bclkMhz = 100.0; simulated = $true; currentPhase = 'Phase7_FinalBenchmarkAndReport'
        startedUtc = '2026-12-14T01:00:00Z'; updatedUtc = '2026-12-14T05:00:00Z'; completedUtc = '2026-12-14T05:00:00Z'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; threadsPerCore = 2; ccds = 1
            isX3d = $false; archGeneration = 'Zen4'; coMin = -40; coMax = 5; bclkMhz = 100.0; initialFmaxMhz = 4750; truePeakFmaxMhz = 4750; effectiveMaxTempC = 92.0
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
        }
        pboEnvelope = [ordered]@{ selectedName = 'Tuned_105W'; ppt = 105; tdc = 85; edc = 155; fmaxMhz = 4750; fmaxSteppedDown = $false; scalar = 1 }
        cores = $abSeedCores
        baseline = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 11111.0; peakTempC = 70.0 }
            cinebenchMulti = [ordered]@{ avgScore = 700.0; runs = @(700.0); peakTempC = 71.0 }
            cinebenchSingle = [ordered]@{ avgScore = 100.0; runs = @(100.0); peakTempC = 58.0 }
        }
        finalBench = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 11112.0; peakTempC = 68.0 }
            cinebenchMulti = $null; cinebenchSingle = $null
        }
        soak = [ordered]@{ cleanSecondsElapsed = 10800; adjustments = 0; done = $true }
        crashHistory = @()
    }
    Save-JsonAtomic -Path $abCfg.Paths.StateFile -Data $abSeedState

    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -BenchmarkAbOnly -Simulate -RuntimeRootOverride $simAbRoot *> $null
    $abExit = $LASTEXITCODE
    $abAfter = Read-JsonShared -Path $abCfg.Paths.StateFile -AsHashtable
    $abEvents = @(Get-Content -Path $abCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $abDoneEv = $abEvents | Where-Object { $_.eventType -eq 'AB_BENCH_COMPLETED' -and $_.level -eq 'SUCCESS' } | Select-Object -First 1
    $abBaseAc = [double](Get-Prop (Get-Prop $abAfter.baseline 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    $abFinAc  = [double](Get-Prop (Get-Prop $abAfter.finalBench 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    $abBaseCb = [double](Get-Prop (Get-Prop $abAfter.baseline 'cinebenchMulti' $null) 'avgScore' 0)
    $abFinCb  = [double](Get-Prop (Get-Prop $abAfter.finalBench 'cinebenchMulti' $null) 'avgScore' 0)
    $abBaseCb1 = [double](Get-Prop (Get-Prop $abAfter.baseline 'cinebenchSingle' $null) 'avgScore' 0)
    $abFinCb1  = [double](Get-Prop (Get-Prop $abAfter.finalBench 'cinebenchSingle' $null) 'avgScore' 0)
    Assert-True ($abExit -eq 0 -and $abAfter.status -eq 'COMPLETED' -and [int]$abAfter.cores.'0'.discoveredFinalCo -eq -30 -and [int]$abAfter.cores.'0'.userAdjustCo -eq 1 -and [int]$abAfter.cores.'0'.finalRecommendedCo -eq -27 -and [int]$abAfter.userSafetyAddCo -eq 2) "-BenchmarkAbOnly -Simulate preserves discoveredFinalCo, userAdjustCo, userSafetyAddCo & COMPLETED status (exit=$abExit)"
    Assert-True ($null -ne $abDoneEv -and $abBaseAc -ne 11111.0 -and $abFinAc -gt $abBaseAc -and $abBaseCb -gt 0 -and $abFinCb -gt $abBaseCb -and $abBaseCb1 -gt 0 -and $abFinCb1 -gt $abBaseCb1) "-BenchmarkAbOnly -Simulate updates baseline & finalBench (AllCore $abBaseAc->$abFinAc, CB24 MC $abBaseCb->$abFinCb, SC $abBaseCb1->$abFinCb1) and logs AB_BENCH_COMPLETED"

    # 3. ReportGenerator Deferred (Session 0) Cinebench rows + eCLK-aware Silicon Lottery banners (legacy & v2.7.0)
    $repV270Dir = Join-Path $simV270Root 'report_v270'
    $repV270Cfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $repV270Dir
    Initialize-WorkingDirectories -Config $repV270Cfg
    $deferredState = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0
        bclkMhz = 105.5; simulated = $true; currentPhase = 'Phase7_FinalBenchmarkAndReport'
        startedUtc = '2026-12-14T01:00:00Z'; updatedUtc = '2026-12-14T05:00:00Z'; completedUtc = '2026-12-14T05:00:00Z'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 2; logicalThreads = 4; ccds = 1
            isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 105.5; initialFmaxMhz = 4950; truePeakFmaxMhz = 5222; effectiveMaxTempC = 92.0
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 4950; scalar = 1 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; discoveredFinalCo = 14; finalRecommendedCo = 14; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 200; discoveredFinalCo = 15; finalRecommendedCo = 15; hardCrashes = 0; softErrors = 0 }
        }
        baseline = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 35000.0; peakTempC = 64.0 }
            cinebenchMulti = [ordered]@{ avgScore = 790.0; runs = @(790.0); peakTempC = 68.0 }
            cinebenchSingle = [ordered]@{ avgScore = 109.0; runs = @(109.0); peakTempC = 54.0 }
            ycruncherMulti = [ordered]@{ computeTimeSec = 6.20; peakTempC = 65.0 }
            ycruncherSingle = [ordered]@{ computeTimeSec = 5.10; peakTempC = 55.0 }
        }
        finalBench = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 36500.0; peakTempC = 66.0 }
            cinebenchMulti = $null; cinebenchSingle = $null
            ycruncherMulti = [ordered]@{ computeTimeSec = 5.95; peakTempC = 66.0 }
            ycruncherSingle = [ordered]@{ computeTimeSec = 4.90; peakTempC = 56.0 }
        }
        # Stale pre-v2.7.0 Bronze Silicon entry on a 105.5 MHz eCLK run must still render eCLK-aware without Bronze Silicon!
        siliconLottery = [ordered]@{
            percentile = 1; topPercent = 99; tier = 'Bronze Silicon'; yourAvgCo = 14.5; cohortMeanCo = -24.5; cohortLabel = 'AMD Ryzen 5 8400F'
            summary = 'Top 99% (1st percentile, Bronze Silicon)'
        }
        soak = [ordered]@{ cleanSecondsElapsed = 10800 }
        crashHistory = @()
    }
    $defArt = Export-FinalArtifacts -Config $repV270Cfg -State $deferredState
    $defMd = Get-Content -Path $defArt.MarkdownReport -Raw
    $defHtml = Get-Content -Path $defArt.HtmlDashboard -Raw
    Assert-True ($defMd -match '\| Cinebench 2024 Multi-Core \(pts\) \| 790 \| Deferred \(Session 0\) \| Run ''A/B Bench'' on desktop \|' -and $defMd -match '\| Cinebench 2024 Single-Core \(pts\) \| 109 \| Deferred \(Session 0\) \| Run ''A/B Bench'' on desktop \|' -and $defMd -notmatch '\| 790 \| 0 \|') "ReportGenerator FINAL_REPORT.md renders Deferred (Session 0) + Run 'A/B Bench' on desktop for incomplete Cinebench rows (never Final=0)"
    Assert-True ($defHtml -match 'Deferred \(Session 0\)' -and $defHtml -match 'Run &#39;A/B Bench&#39; on desktop') "ReportGenerator dashboard.html renders Deferred (Session 0) and desktop A/B hint cleanly"
    Assert-True ($defMd -match 'eCLK Overclock \(105\.5 MHz\)' -and $defMd -notmatch 'Bronze Silicon' -and $defMd -notmatch 'Top 99%') "ReportGenerator FINAL_REPORT.md suppresses misleading Bronze Silicon / Top 99% on legacy 105.5 MHz eCLK state"

    # Also verify v2.7.0 API eCLK siliconLottery payload renders eCLK Overclock tier & Gold V/F cleanly
    $deferredState['siliconLottery'] = [ordered]@{
        isEclkOverclock = $true; bclkMhz = 105.5; truePeakFmaxMhz = 5222; equiv100AvgCo = -32.25
        percentile = 89; topPercent = 11; vfTier = 'Gold V/F'; tier = 'eCLK Overclock (105.5 MHz)'
        yourAvgCo = 14.5; cohortMeanCo = -24.5; cohortLabel = 'AMD Ryzen 5 8400F'; liveSampleCount = 3
        summary = 'eCLK Overclock (105.5 MHz, ~5222 MHz peak) at +14.5 CO (~-32.3 100 MHz V/F equiv, Gold V/F).'
    }
    $eclkArt2 = Export-FinalArtifacts -Config $repV270Cfg -State $deferredState
    $eclkMd2 = Get-Content -Path $eclkArt2.MarkdownReport -Raw
    Assert-True ($eclkMd2 -match 'eCLK Overclock \(105\.5 MHz\)' -and $eclkMd2 -match 'Gold V/F' -and $eclkMd2 -match '89th V/F Percentile') "ReportGenerator renders v2.7.0 isEclkOverclock tier & V/F percentile cleanly"

    # 4. Build-AnonymousTelemetryPayload bclkMhz (clamped 90..135, 2 decimals, default 100.0), truePeakFmaxMhz, appVersion='2.7.0', zero PII
    $telemEclkState = [ordered]@{
        status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $true; bclkMhz = 105.526
        startedUtc = '2026-12-14T01:00:00Z'; completedUtc = '2026-12-14T05:00:00Z'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 2; logicalThreads = 4; ccds = 1
            isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 105.526; truePeakFmaxMhz = 5222
        }
        cores = [ordered]@{
            '0' = [ordered]@{ ccd = 0; cppcPerfRank = 208; finalRecommendedCo = 14; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ ccd = 0; cppcPerfRank = 200; finalRecommendedCo = 15; hardCrashes = 0; softErrors = 0 }
        }
    }
    $tpEclk = Build-AnonymousTelemetryPayload -Config $repV270Cfg -State $telemEclkState
    $tpEclkJson = $tpEclk | ConvertTo-Json -Depth 8 -Compress
    $tpPiiOk = $true
    try { Assert-TelemetryPayloadHasNoPii -JsonText $tpEclkJson } catch { $tpPiiOk = $false }

    $telemDefState = [ordered]@{
        status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 7 9800X3D'; cpuid = '0x00B40F40'; physicalCores = 1; ccds = 1; isX3d = $true; archGeneration = 'Zen5' }
        cores = [ordered]@{ '0' = [ordered]@{ ccd = 0; cppcPerfRank = 200; finalRecommendedCo = -30; hardCrashes = 0; softErrors = 0 } }
    }
    $tpDef = Build-AnonymousTelemetryPayload -Config $repV270Cfg -State $telemDefState

    $telemLowState = [ordered]@{ status = 'COMPLETED'; profileName = 'Standard'; simulated = $true; hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; physicalCores = 1; bclkMhz = 80.0 }; cores = [ordered]@{ '0' = [ordered]@{ finalRecommendedCo = -20 } } }
    $telemHighState = [ordered]@{ status = 'COMPLETED'; profileName = 'Standard'; simulated = $true; hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; physicalCores = 1; bclkMhz = 180.0 }; cores = [ordered]@{ '0' = [ordered]@{ finalRecommendedCo = 10 } } }
    $telemFbState = [ordered]@{ status = 'COMPLETED'; profileName = 'Standard'; simulated = $true; bclkMhz = 103.456; hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; physicalCores = 1 }; cores = [ordered]@{ '0' = [ordered]@{ finalRecommendedCo = 5 } } }
    $tpLow  = Build-AnonymousTelemetryPayload -Config $repV270Cfg -State $telemLowState
    $tpHigh = Build-AnonymousTelemetryPayload -Config $repV270Cfg -State $telemHighState
    $tpFb   = Build-AnonymousTelemetryPayload -Config $repV270Cfg -State $telemFbState

    Assert-True ($tpEclk.appVersion -eq '3.4.0' -and $tpEclk.bclkMhz -eq 105.53 -and $tpEclk.truePeakFmaxMhz -eq 5222 -and $tpPiiOk) "Build-AnonymousTelemetryPayload emits appVersion=3.4.0, bclkMhz=105.53, truePeakFmaxMhz=5222 with zero PII"
    Assert-True ($tpDef.appVersion -eq '3.4.0' -and $tpDef.bclkMhz -eq 100.0 -and $null -eq $tpDef.truePeakFmaxMhz -and $tpLow.bclkMhz -eq 90.0 -and $tpHigh.bclkMhz -eq 135.0 -and $tpFb.bclkMhz -eq 103.46) "Build-AnonymousTelemetryPayload defaults bclkMhz=100.0 / truePeakFmaxMhz=null, clamps 90..135, and falls back to state.bclkMhz"

    # 5. Start-WebDashboard.ps1 includes eCLK-aware Silicon Lottery & Deferred (Session 0) benchmark table handling
    $webRawV270 = Get-Content -Path (Join-Path $repoRoot 'scripts\Start-WebDashboard.ps1') -Raw
    Assert-True ($webRawV270 -match 'Deferred \(Session 0\)' -and $webRawV270 -match 'isEclkOverclock' -and $webRawV270 -match 'equiv100AvgCo') "Start-WebDashboard.ps1 renders Deferred (Session 0) Cinebench rows and eCLK-aware Silicon Lottery V/F summary"

    # 6. v3.3.0 CPPC-aware Select-Phase2NextProbe: non-preferred decelerating (-6 -> -4 -> -2), preferred (-3 -> -2), eCLK deep taper, and conservative post-HARD_CRASH bisection
    $s100_0  = Select-Phase2NextProbe -FailBound -41 -PassBound 5   -ZeroVerified $false -PassVerified $false -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $s100_1  = Select-Phase2NextProbe -FailBound -41 -PassBound 0   -ZeroVerified $true  -PassVerified $true  -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $s100_2  = Select-Phase2NextProbe -FailBound -41 -PassBound -6  -ZeroVerified $true  -PassVerified $true  -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $s100_3  = Select-Phase2NextProbe -FailBound -41 -PassBound -12 -ZeroVerified $true  -PassVerified $true  -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $s100_4  = Select-Phase2NextProbe -FailBound -41 -PassBound -24 -ZeroVerified $true  -PassVerified $true  -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    Assert-True ($s100_0.Probe -eq 0 -and $s100_0.IsZeroAnchor -and $s100_1.Probe -eq -6 -and $s100_2.Probe -eq -12 -and $s100_3.Probe -eq -16 -and $s100_4.Probe -eq -26) `
        "Select-Phase2NextProbe non-preferred tapers 0 -> -6 -> -12 (-6), -12 -> -16 (-4), -24 -> -26 (-2) (got $($s100_0.Probe), $($s100_1.Probe), $($s100_2.Probe), $($s100_3.Probe), $($s100_4.Probe))"

    $sPref_1 = Select-Phase2NextProbe -FailBound -41 -PassBound 0   -ZeroVerified $true -PassVerified $true -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -PreferredMaxStep 3 -Granularity 2 -IsPreferredCore $true -CppcRankInCcd 1
    $sPref_2 = Select-Phase2NextProbe -FailBound -41 -PassBound -12 -ZeroVerified $true -PassVerified $true -BclkMhz 100.0 -CoMin -40 -CoMax 5 -InitialProbe -6 -MaxStep 6 -PreferredMaxStep 3 -Granularity 2 -IsPreferredCore $true -CppcRankInCcd 2
    Assert-True ($sPref_1.Probe -eq -3 -and $sPref_1.IsPreferredCore -and $sPref_2.Probe -eq -14) `
        "Select-Phase2NextProbe top-2 CPPC preferred cores step gently (-3 shallow -> -2 deep; got $($sPref_1.Probe), $($sPref_2.Probe))"

    $sEclk_1 = Select-Phase2NextProbe -FailBound -41 -PassBound 0   -ZeroVerified $true -PassVerified $true -BclkMhz 103.5 -CoMin -40 -CoMax 15 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $sEclk_2 = Select-Phase2NextProbe -FailBound -41 -PassBound -20 -ZeroVerified $true -PassVerified $true -BclkMhz 103.5 -CoMin -40 -CoMax 15 -InitialProbe -6 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    Assert-True ($sEclk_1.Probe -eq -2 -and $sEclk_1.EffectiveVfPass -eq -30 -and $sEclk_2.Probe -eq -22) `
        "Select-Phase2NextProbe on eCLK 103.5 MHz tapers immediately to -2 deep steps (0 -> -2, -20 -> -22; got $($sEclk_1.Probe), $($sEclk_2.Probe))"

    $sHardBisect = Select-Phase2NextProbe -FailBound -20 -PassBound -10 -ZeroVerified $true -PassVerified $true -FailWasHard $true  -BclkMhz 100.0 -CoMin -40 -CoMax 5 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    $sSoftBisect = Select-Phase2NextProbe -FailBound -20 -PassBound -10 -ZeroVerified $true -PassVerified $true -FailWasHard $false -BclkMhz 100.0 -CoMin -40 -CoMax 5 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
    # Verify guaranteed convergence from (-20 [HARD], -10] when true stability sits at -13
    $fSim = -20; $pSim = -10; $iters = 0; $hardTrace = @()
    while (($pSim - $fSim) -gt 2 -and $iters -lt 10) {
        $stepRes = Select-Phase2NextProbe -FailBound $fSim -PassBound $pSim -ZeroVerified $true -PassVerified $true -FailWasHard $true -BclkMhz 100.0 -CoMin -40 -CoMax 5 -MaxStep 6 -Granularity 2 -IsPreferredCore $false
        $hardTrace += $stepRes.Probe
        if ($stepRes.Probe -ge -13) { $pSim = $stepRes.Probe } else { $fSim = $stepRes.Probe }
        $iters++
    }
    Assert-True ($sHardBisect.Probe -eq -13 -and $sSoftBisect.Probe -eq -15 -and $pSim -eq -13 -and ($pSim - $fSim) -le 2 -and $iters -le 5) `
        "Select-Phase2NextProbe biases post-HARD_CRASH bisection conservatively (-13 vs soft -15) and terminates cleanly (trace=$($hardTrace -join ','), final=($fSim,$pSim])"

    # 7. v2.7.4 Crash-safe telemetry flush & NUL-byte (\0) log sanitization
    $nulTsRaw = ([string][char]0) * 16 + '2026-12-15T23:06:40.5879880Z'
    $parsedNulTs = ConvertFrom-UtcTimestamp -Value $nulTsRaw
    $nulCsvPath = $repV270Cfg.Paths.TelemetryCsv
    New-Item -ItemType Directory -Force -Path (Split-Path -Path $nulCsvPath -Parent) | Out-Null
    $corruptSeed = "TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV`n" +
        (([string][char]0) * 12) + '2026-12-15T13:27:43.7748288Z,Phase2_BinarySearch,BS-Core3-CO-25,3,"isolated:3:-25",49.88,4950.0,4913.6,0.9927,1.2100'
    [System.IO.File]::WriteAllText($nulCsvPath, $corruptSeed, [System.Text.UTF8Encoding]::new($false))
    Write-TelemetryRow -Config $repV270Cfg -Phase 'Phase2_BinarySearch' -TestName 'BS-Core3-CO-23' -TargetCore '3' `
        -CoMapStr 'isolated:3:-23' -TctlC 50.25 -ReportedMhz 4950.0 -EffectiveMhz 4914.0 -StretchRatio 0.9927 -VcoreV 1.2200
    $phaseTempSum = Get-PhaseTemperatureSummary -Config $repV270Cfg -SinceUtc '2026-12-15T11:00:00Z'
    $p2Stats = Get-Prop $phaseTempSum 'Phase2_BinarySearch' $null
    Assert-True ($parsedNulTs.Year -eq 2026 -and $parsedNulTs.Hour -eq 23 -and $null -ne $p2Stats -and [int]$p2Stats.samples -eq 2 -and [double]$p2Stats.peakTempC -ge 50.2) `
        "ConvertFrom-UtcTimestamp, Write-TelemetryRow (newline+flush), and Get-PhaseTemperatureSummary recover cleanly from crash-truncated NUL bytes (samples=$(Get-Prop $p2Stats 'samples' 0), peak=$(Get-Prop $p2Stats 'peakTempC' 0)C)"
}
finally {
    Remove-Item -Path $simV270Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10i. Silicon V/F Memory Engine, BCLK2 Sweet-Spot Solver & 4-Phase Smart Seeding (v2.8.0)
# ==============================================================================
Write-Host "`n=== 10i. Silicon V/F Memory Engine, Sweet-Spot Solver & 4-Phase Smart Seeding (v2.8.0) ===" -ForegroundColor Cyan

$simV280Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v280-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV280Root | Out-Null

    # 1. Physics V/F demand basis function Phi(b) exact values & Build-UndervoltyInstaller default v2.8.0 check
    $phi100   = Get-VfDemandBasisCo -BclkMhz 100.0
    $phi1025  = Get-VfDemandBasisCo -BclkMhz 102.5
    $phi1035  = Get-VfDemandBasisCo -BclkMhz 103.5
    $phi1055  = Get-VfDemandBasisCo -BclkMhz 105.5
    Assert-True ([Math]::Abs($phi100 - 0.0) -lt 1e-9 -and [Math]::Abs($phi1025 - 20.0) -lt 1e-9 -and [Math]::Abs($phi1035 - 28.45) -lt 1e-9 -and [Math]::Abs($phi1055 - 48.05) -lt 1e-9) `
        "Get-VfDemandBasisCo matches exact quadratic V/F demand Phi(100)=0, Phi(102.5)=20, Phi(103.5)=28.45, Phi(105.5)=48.05"

    $instRaw280 = Get-Content -Path (Join-Path $repoRoot 'scripts\Build-UndervoltyInstaller.ps1') -Raw
    Assert-True ($instRaw280 -match "\`$Version\s*=\s*'3\.3\.0'" -and $instRaw280 -match "'3\.3\.0\.0'") `
        "Build-UndervoltyInstaller.ps1 defaults Version to 3.3.0 / 3.3.0.0"

    # 2. Cold-start (0 runs) & Build-RunHistoryEntry explicit bclkMhz, truePeakFmaxMhz, peakTempC, pboPpt
    $vfEmptyDir = Join-Path $simV280Root 'vf_empty'
    $vfEmptyCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $vfEmptyDir
    Initialize-WorkingDirectories -Config $vfEmptyCfg
    $id8400Vf = [PSCustomObject]@{ CpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; Cpuid = '0x00A70F52'; PhysicalCores = 6 }

    $mEmpty = Get-SiliconIntelligenceModel -Config $vfEmptyCfg -TargetIdentity $id8400Vf -TargetBclkMhz 104.0 -InitialFmaxMhz 4950
    Assert-True ((-not $mEmpty.hasHistory) -and $mEmpty.knotCount -eq 0 -and $mEmpty.runCount -eq 0 -and $mEmpty.confidence -eq 'None' -and $mEmpty.predictedPeakFmaxMhz -eq 5148) `
        "Get-SiliconIntelligenceModel returns HasHistory=false cleanly on 0 runs and computes 4950*1.04=5148 MHz"

    $mkVfState = {
        param([string]$cpuName, [string]$cpuid, [int[]]$finalCos, [double]$bclk, [string]$profName, [int]$buf, [string]$ts, [bool]$sim = $false, [string]$status = 'COMPLETED', [int]$killerIdx = -1, [Nullable[int]]$pptVal = 105)
        $cDict = [ordered]@{}
        for ($ci = 0; $ci -lt $finalCos.Count; $ci++) {
            $fv = [int]$finalCos[$ci]
            $cv = $fv - $buf
            $dv = $cv - 1
            $rv = $dv - 3
            $cDict["$ci"] = [ordered]@{
                logicalCore = $ci; ccd = 0; physicalSlot = $ci; cppcPerfRank = (200 - $ci * 4)
                roughLimit = $rv; perfKnee = $dv; deepIsolatedLimit = $dv; combinedLimit = $cv
                discoveredFinalCo = $fv; userAdjustCo = 0; finalRecommendedCo = $fv
                lastFailedStageIdx = $killerIdx; hardCrashes = 0; softErrors = 0
            }
        }
        return [ordered]@{
            schemaVersion = 2; status = $status; profileName = $profName; safetyBufferCo = $buf; userSafetyAddCo = 0
            bclkMhz = $bclk; simulated = $sim; startedUtc = $ts; updatedUtc = $ts; completedUtc = $ts
            hardware = [ordered]@{
                cpuName = $cpuName; cpuid = $cpuid; physicalCores = $finalCos.Count; logicalThreads = ($finalCos.Count * 2); ccds = 1
                isX3d = $false; archGeneration = 'Zen4'; coMin = -40; coMax = $(if ($bclk -gt 100.5) { 15 } else { 5 })
                bclkMhz = $bclk; initialFmaxMhz = 4950; truePeakFmaxMhz = [int][Math]::Round(4950 * ($bclk / 100.0), [System.MidpointRounding]::AwayFromZero)
                effectiveMaxTempC = 92.0; mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E'
            }
            pboEnvelope = [ordered]@{ selectedName = 'Tuned_105W'; ppt = $pptVal; tdc = 85; edc = 155; fmaxMhz = 4950; scalar = 1 }
            cores = $cDict
            finalBench = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 36500.0; peakTempC = 71.4 }; ycruncherMulti = [ordered]@{ computeTimeSec = 5.92; peakTempC = 73.6 } }
            soak = [ordered]@{ cleanSecondsElapsed = 7200 }
        }
    }

    $histTestState = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor' '0x00A70F52' @(15,13,13,13,12,13) 105.5 'Overnight' 1 '2026-12-15T10:00:00Z' $false 'COMPLETED' 3 105
    $histEntry280 = Build-RunHistoryEntry -State $histTestState
    Assert-True ($null -ne $histEntry280 -and [Math]::Abs([double]$histEntry280['bclkMhz'] - 105.5) -lt 0.001 -and [int]$histEntry280['truePeakFmaxMhz'] -eq 5222 -and [Math]::Abs([double]$histEntry280['peakTempC'] - 73.6) -lt 0.01 -and [int]$histEntry280['pboPpt'] -eq 105) `
        "Build-RunHistoryEntry persists explicit bclkMhz=105.5, truePeakFmaxMhz=5222, peakTempC=73.6, pboPpt=105"

    # 3. 1-run physics projection (100.0 -> 103.5 MHz within +-1 CO)
    $vfOneDir = Join-Path $simV280Root 'vf_one'
    $vfOneCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $vfOneDir
    Initialize-WorkingDirectories -Config $vfOneCfg
    $st100 = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor' '0x00A70F52' @(-36,-36,-36,-36,-36,-36) 100.0 'Overnight' 1 '2026-12-10T10:00:00Z' $false 'COMPLETED' 2 105
    Save-JsonAtomic -Path $vfOneCfg.Paths.StateFile -Data $st100
    $mOne100 = Get-SiliconIntelligenceModel -Config $vfOneCfg -TargetIdentity $id8400Vf -TargetBclkMhz 100.0
    $pOne1035 = Get-SiliconCurvePrediction -Model $mOne100 -TargetBclkMhz 103.5 -InitialFmaxMhz 4950
    Assert-True ($mOne100.hasHistory -and $mOne100.knotCount -eq 1 -and $mOne100.confidence -eq 'High' -and $mOne100.uncertaintyCo -eq 2 -and $pOne1035.confidence -eq 'Medium' -and $pOne1035.uncertaintyCo -eq 4 -and $pOne1035.predictedFinalCo[0] -eq -8 -and [Math]::Abs($pOne1035.predictedFinalCo[0] - (-7.55)) -le 1.0) `
        "1-run single-knot physics model gives High/+-2 at 100.0 and projects 100.0(-36)->103.5(-8, Medium/+-4)"

    # 4. 3-run multi-BCLK parity (100.0 / 103.5 / 105.5 -> 104.0 MHz), consolidation, hardware swap rejection, ABORTED/simulated filtering & ReportGenerator output
    $vfMultiDir = Join-Path $simV280Root 'vf_multi'
    $vfMultiCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $vfMultiDir
    Initialize-WorkingDirectories -Config $vfMultiCfg

    # (a) profiles\*.json: Overnight 100.0 MHz (full stage data, killer=2) + Express 100.05 MHz (should consolidate under Overnight 100.0!)
    #     + Different CPU (9950X3D) profile (must be rejected!) + Simulated profile at 102.0 MHz (must be excluded when -IncludeSimulated is unset!)
    $st100Exp = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor' '0x00A70F52' @(-34,-34,-34,-34,-34,-34) 100.05 'Express' 2 '2026-12-11T12:00:00Z' $false 'COMPLETED' 1 88
    $stOtherCpu = & $mkVfState 'AMD Ryzen 9 9950X3D 16-Core Processor' '0x00B40F40' @(-20,-20,-20,-20,-20,-20) 104.0 'Overnight' 1 '2026-12-12T12:00:00Z' $false 'COMPLETED' 0 170
    $stSimOnly = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor' '0x00A70F52' @(-10,-10,-10,-10,-10,-10) 102.0 'Overnight' 1 '2026-12-12T14:00:00Z' $true 'COMPLETED' 0 105
    Save-NamedProfile -Config $vfMultiCfg -State $st100 -Name 'Stock 100 Overnight' -BclkMhz 100.0 | Out-Null
    Save-NamedProfile -Config $vfMultiCfg -State $st100Exp -Name 'Stock 100.05 Express' -BclkMhz 100.05 | Out-Null
    Save-NamedProfile -Config $vfMultiCfg -State $stOtherCpu -Name 'Other 9950X3D' -BclkMhz 104.0 | Out-Null
    Save-NamedProfile -Config $vfMultiCfg -State $stSimOnly -Name 'Sim 102 Only' -BclkMhz 102.0 | Out-Null

    # (b) state\run_history.json: legacy 103.5 MHz entry (no explicit bclkMhz -> parsed from siliconTier regex!) + ABORTED entry (must be rejected!)
    $hist1035 = @(
        [ordered]@{
            id = 'Overnight|2026-12-13T10:00:00|1035'
            completedUtc = '2026-12-13T10:00:00Z'; profileName = 'Overnight'
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6
            safetyBufferCo = 1; avgFinalCo = -7.7; coMap = '0:-5,1:-9,2:-8,3:-9,4:-9,5:-6'
            siliconTier = 'eCLK Overclock (103.5 MHz)'; soakHours = 3.0; hardCrashes = 0; softErrors = 0
        },
        [ordered]@{
            id = 'Aborted|2026-12-14T10:00:00|bad'
            status = 'ABORTED_BASELINE_UNSTABLE'; completedUtc = '2026-12-14T10:00:00Z'; profileName = 'Overnight'
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6
            bclkMhz = 104.5; safetyBufferCo = 1; avgFinalCo = 0.0; coMap = '0:0,1:0,2:0,3:0,4:0,5:0'
        }
    )
    Save-JsonAtomic -Path (Join-Path $vfMultiCfg.Paths.StateDir 'run_history.json') -Data $hist1035

    # (c) current state\state.json: COMPLETED 105.5 MHz Overnight (killer=2 so frequency 2x wins across knots)
    $st1055 = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor' '0x00A70F52' @(15,13,13,13,12,13) 105.5 'Overnight' 1 '2026-12-15T10:00:00Z' $false 'COMPLETED' 2 105
    Save-JsonAtomic -Path $vfMultiCfg.Paths.StateFile -Data $st1055

    $mMulti = Get-SiliconIntelligenceModel -Config $vfMultiCfg -TargetIdentity $id8400Vf -TargetBclkMhz 104.0 -InitialFmaxMhz 4950
    $pMulti1040Alias = Predict-SiliconCurveAtBclk -Model $mMulti -TargetBclkMhz 104.0 -InitialFmaxMhz 4950
    $pMulti1060 = Get-SiliconCurvePrediction -Model $mMulti -TargetBclkMhz 106.0 -InitialFmaxMhz 4950

    $pred1040Str = ($mMulti.predictedFinalCo -join ',')
    $strongStr = ($mMulti.strongestCores -join ',')
    $bottleStr = ($mMulti.bottleneckCores -join ',')
    $bclksStr = ($mMulti.sourceBclks -join ',')

    Assert-True ($mMulti.hasHistory -and $mMulti.knotCount -eq 3 -and $mMulti.runCount -eq 4 -and $bclksStr -eq '100,103.5,105.5' -and $mMulti.killerStageByCore[0] -eq 2) `
        "3-BCLK consolidation keeps 3 knots [100,103.5,105.5] across 4 runs, filters 9950X3D/ABORTED/simulated, and tracks killerStage=2 (knots=$($mMulti.knotCount), runs=$($mMulti.runCount), bclks=[$bclksStr])"
    Assert-True ($pred1040Str -eq '0,-4,-3,-4,-4,-2' -and $mMulti.confidence -eq 'High' -and $mMulti.uncertaintyCo -eq 2 -and $mMulti.predictedPeakFmaxMhz -eq 5148 -and (($pMulti1040Alias.predictedFinalCo -join ',') -eq $pred1040Str)) `
        "Multi-knot interpolation at 104.0 MHz matches exact cross-language parity [0,-4,-3,-4,-4,-2], High/+-2, 5148 MHz (got [$pred1040Str])"
    Assert-True ($mMulti.sweetSpotZeroWeakestBclk -eq 104.0 -and $mMulti.sweetSpotZeroMeanBclk -ge 104.2 -and $mMulti.sweetSpotZeroMeanBclk -le 104.3 -and $mMulti.ceilingLimitBclk -eq 105.6 -and $strongStr -eq '4,1' -and $bottleStr -eq '0') `
        "Sweet-spot solver & core ranking match cross-language parity (weakest=$($mMulti.sweetSpotZeroWeakestBclk), mean=$($mMulti.sweetSpotZeroMeanBclk), ceil=$($mMulti.ceilingLimitBclk), strong=[$strongStr], bottle=[$bottleStr])"
    Assert-True ($pMulti1060.confidence -eq 'Medium-High' -and $pMulti1060.uncertaintyCo -eq 3 -and $pMulti1060.exceedsCeilingCores -ge 1 -and $pMulti1060.predictedCores[0].unclampedFinal -gt 15 -and $pMulti1060.predictedCores[0].predFinal -eq 15) `
        "Extrapolation at 106.0 MHz flags ExceedsCeilingCores=$($pMulti1060.exceedsCeilingCores) with Medium-High/+-3 and clamps SMU target to +15"

    # CPU-swap rejection: querying model for 9800X3D against 8400F history must return HasHistory=false!
    $mSwapReject = Get-SiliconIntelligenceModel -Config $vfMultiCfg -TargetIdentity ([PSCustomObject]@{ CpuName = 'AMD Ryzen 7 9800X3D 8-Core Processor'; Cpuid = '0x00B40F40'; PhysicalCores = 8 }) -TargetBclkMhz 100.0
    Assert-True ((-not $mSwapReject.hasHistory) -and $mSwapReject.knotCount -eq 0) `
        "Get-SiliconIntelligenceModel strictly rejects mismatched CPU identity (9800X3D vs 8400F -> HasHistory=false)"

    # 8C midpoint (.xx5) AwayFromZero rounding parity guard for predictedAvgFinalCo & relDelta (e.g. -81/8 = -10.125 -> -10.13, -10 - (-10.125) = +0.125 -> +0.13)
    $vf8cDir = Join-Path $simV280Root 'vf_8c_round'
    $vf8cCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $vf8cDir
    Initialize-WorkingDirectories -Config $vf8cCfg
    $st8cRound = & $mkVfState 'AMD Ryzen 7 9800X3D 8-Core Processor' '0x00B40F40' @(-10,-10,-10,-10,-10,-10,-10,-11) 100.0 'Overnight' 1 '2026-12-15T10:00:00Z' $false 'COMPLETED' -1 125
    Save-JsonAtomic -Path $vf8cCfg.Paths.StateFile -Data $st8cRound
    $m8cRound = Get-SiliconIntelligenceModel -Config $vf8cCfg -TargetIdentity ([PSCustomObject]@{ CpuName = 'AMD Ryzen 7 9800X3D 8-Core Processor'; Cpuid = '0x00B40F40'; PhysicalCores = 8 }) -TargetBclkMhz 100.0
    Assert-True ($m8cRound.hasHistory -and [Math]::Abs($m8cRound.predictedAvgFinalCo - (-10.13)) -lt 1e-6 -and [Math]::Abs($m8cRound.predictedCores[0].relDelta - 0.13) -lt 1e-6) `
        "8C midpoint (.xx5) rounds AwayFromZero identically to C# (avg=$($m8cRound.predictedAvgFinalCo) == -10.13, C0 relDelta=$($m8cRound.predictedCores[0].relDelta) == 0.13)"

    # ReportGenerator.ps1 renders Silicon V/F Memory & Sweet-Spot section in FINAL_REPORT.md & dashboard.html when >= 1 run exists, and omits when 0 runs exist
    $vfRepArt = Export-FinalArtifacts -Config $vfMultiCfg -State $st1055
    $vfRepMd = Get-Content -Path $vfRepArt.MarkdownReport -Raw
    $vfRepHtml = Get-Content -Path $vfRepArt.HtmlDashboard -Raw
    Assert-True ($vfRepMd -match 'Silicon V/F Memory & BCLK2 Sweet-Spot Summary' -and $vfRepMd -match '104\.0 MHz' -and $vfRepMd -match '104\.3 MHz' -and $vfRepHtml -match 'siliconVfCard' -and $vfRepHtml -match '"sweetSpotZeroWeakestBclk":104') `
        "ReportGenerator.ps1 embeds Silicon V/F Memory & BCLK2 Sweet-Spot summary in FINAL_REPORT.md and dashboard.html when >= 1 run exists"

    $vfZeroRepDir = Join-Path $simV280Root 'vf_zero_rep'
    $vfZeroRepCfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $vfZeroRepDir
    Initialize-WorkingDirectories -Config $vfZeroRepCfg
    $stZeroSim = & $mkVfState 'AMD Ryzen 7 9800X3D 8-Core Processor' '0x00B40F40' @(-30,-30,-30,-30,-30,-30,-30,-30) 100.0 'Overnight' 1 '2026-12-15T10:00:00Z' $true 'COMPLETED' -1 125
    $vfZeroArt = Export-FinalArtifacts -Config $vfZeroRepCfg -State $stZeroSim
    $vfZeroMd = Get-Content -Path $vfZeroArt.MarkdownReport -Raw
    Assert-True ($vfZeroMd -notmatch 'Silicon V/F Memory & BCLK2 Sweet-Spot Summary') `
        "ReportGenerator.ps1 omits Silicon V/F Memory section when 0 prior runs exist on disk for this CPU"

    # 5. AST-extracted Record-FailureAndBackoff tests: Phase 4 bonus deeper probe zero-retest lock & Phase 5 VF-aware unattributed backoff
    $orchAst280 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $recFailAst280 = $orchAst280.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst280 = $orchAst280.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $vfBackoffScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($addFailAst280.Extent.Text)
$($recFailAst280.Extent.Text)

# Case A: Phase 4 bonus deeper probe at -30 fails (HARD_CRASH +2 -> -28 >= vfLastVerifiedDeepCo -28) -> locks -28 immediately!
`$stBonus = @{
    hardware = @{ coMax = 5; physicalCores = 1 }; crashHistory = @()
    cores = @{ '0' = @{ hardCrashes = 0; consecutiveCrashes = 0; softErrors = 0; deepCandidate = -30; deepStageIdx = 0; stageOrder = @(0,1,2,3,4); deepDone = `$false; deepIsolatedLimit = `$null; combinedCandidate = `$null; vfDeepRaisedFromKnee = `$true; vfLastVerifiedDeepCo = -28; failedOffsets = @() } }
}
Record-FailureAndBackoff -State `$stBonus -Phase 'Phase4_DeepIsolated' -Reason 'bonus deeper fail' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset -30 -FailedStageIdx 0

# Case B: Phase 5 unattributed failure sorts eligible cores by (combinedCandidate - vfPredComb) asc, tie-break raw combinedCandidate asc
`$stP5 = @{
    hardware = @{ coMax = 5; physicalCores = 3 }; crashHistory = @()
    combined = @{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0 }
    cores = @{
        '0' = @{ combinedCandidate = -20; vfPredComb = -15; failedOffsets = @() } # diff = -5 (pushed furthest past V/F!)
        '1' = @{ combinedCandidate = -30; vfPredComb = -31; failedOffsets = @() } # diff = +1 (safer than V/F!)
        '2' = @{ combinedCandidate = -26; vfPredComb = -24; failedOffsets = @() } # diff = -2 (2nd furthest)
    }
}
Record-FailureAndBackoff -State `$stP5 -Phase 'Phase5_CombinedValidation' -Reason 'unattributed combined fail' -ErrorType 'CALC_ERROR' -AttributedCore -1

return [PSCustomObject]@{
    BonusLocked = [bool]`$stBonus.cores['0'].deepDone
    BonusLimit  = [int]`$stBonus.cores['0'].deepIsolatedLimit
    BonusRaised = [bool]`$stBonus.cores['0'].vfDeepRaisedFromKnee
    P5Core0     = [int]`$stP5.cores['0'].combinedCandidate
    P5Core1     = [int]`$stP5.cores['1'].combinedCandidate
    P5Core2     = [int]`$stP5.cores['2'].combinedCandidate
}
"@
    $vfBoRes = & ([scriptblock]::Create($vfBackoffScript)) $cfgStandard
    Assert-True ($vfBoRes.BonusLocked -and $vfBoRes.BonusLimit -eq -28 -and (-not $vfBoRes.BonusRaised)) `
        "Phase 4 bonus deeper probe failure immediately locks vfLastVerifiedDeepCo=-28 with zero redundant re-test"
    Assert-True ($vfBoRes.P5Core0 -eq -19 -and $vfBoRes.P5Core2 -eq -25 -and $vfBoRes.P5Core1 -eq -30) `
        "Phase 5 unattributed failure backs off cores pushed furthest past vfPredComb (Core 0: -20->-19, Core 2: -26->-25, Core 1 untouched at -30)"

    # 6. End-to-End -Simulate 4-Phase Smart Seeding (negative/stock prediction + killer-first pre-order + Phase 2 safeEntry jump + Phase 4 deep seed/bonus + -IgnoreSiliconHistory)
    $vfSimNegDir = Join-Path $simV280Root 'vf_sim_neg'
    $vfSimNegCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $vfSimNegDir
    Initialize-WorkingDirectories -Config $vfSimNegCfg
    # Seed prior simulated run on exact simulated 8400F CPU (true sim limits: -32,-26,-38,-22,-35,-28; knees: -30,-26,-32,-22,-34,-28; combinedPenalty: 2,0,2,0,1,0)
    # Give Core 0 lastFailedStageIdx=3, Core 4 intentionally optimistic deep/comb (-28/-24 vs knee -34) to exercise Phase 4 SILICON_VF_DEEP_SEED + bonus deeper probe + Phase 5 SILICON_VF_COMBINED_SEED!
    $priorSimNeg = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]' '0x00A70F52' @(-28,-24,-30,-20,-22,-26) 100.0 'Overnight' 1 '2026-12-14T08:00:00Z' $true 'COMPLETED' 3 105
    $priorSimNeg.cores['4']['deepIsolatedLimit'] = -28
    $priorSimNeg.cores['4']['combinedLimit'] = -24
    $priorSimNeg.cores['4']['roughLimit'] = -34
    Save-NamedProfile -Config $vfSimNegCfg -State $priorSimNeg -Name 'Sim 8400F Stock Seed' -BclkMhz 100.0 | Out-Null

    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Standard -Fresh -Simulate -SkipBootGrace `
        -RuntimeRootOverride $vfSimNegDir *> $null
    $vfNegExit = $LASTEXITCODE
    $vfNegState = Read-JsonShared -Path $vfSimNegCfg.Paths.StateFile -AsHashtable
    $vfNegEvents = @(Get-Content -Path $vfSimNegCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })

    $hadModelLoaded = @($vfNegEvents | Where-Object { $_.eventType -eq 'SILICON_VF_MODEL_LOADED' }).Count -ge 1
    $hadDeepSeed    = @($vfNegEvents | Where-Object { $_.eventType -eq 'SILICON_VF_DEEP_SEED' }).Count -ge 1
    $hadBonusProbe  = @($vfNegEvents | Where-Object { $_.eventType -eq 'SILICON_VF_DEEP_BONUS_PROBE' }).Count -ge 1
    $hadCombSeed    = @($vfNegEvents | Where-Object { $_.eventType -eq 'SILICON_VF_COMBINED_SEED' }).Count -ge 1
    $c2VfProbes = @($vfNegEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 2 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    # Core 2 predicted final ~ -29 (Standard +2 buf vs Overnight +1) -> safeEntry = -26 -> jumps straight 0 -> -26 (skipping -10 and -20!)
    $c2JumpedDirect = ($c2VfProbes.Count -ge 2 -and $c2VfProbes[0] -eq 0 -and $c2VfProbes[1] -le -20)
    $c0PreOrdered = ([int]$vfNegState.cores.'0'.vfKillerStageIdx -eq 3 -and [int]@($vfNegState.cores.'0'.stageOrder)[0] -eq 3)

    Assert-True ($vfNegExit -eq 0 -and $vfNegState.status -eq 'COMPLETED' -and [bool]$vfNegState.siliconVfSeed.enabled -and $hadModelLoaded -and $c0PreOrdered) `
        "4-phase simulated run loads Silicon V/F Memory (SILICON_VF_MODEL_LOADED), pre-orders stageOrder[0]=3, and completes (exit=$vfNegExit)"
    Assert-True ($c2JumpedDirect) `
        "Phase 2 smart seeding verifies CO=0 anchor then jumps straight to safeEntry (Core 2 probes: $($c2VfProbes -join ', '))"
    Assert-True ($hadDeepSeed -and $hadBonusProbe -and $hadCombSeed -and [int]$vfNegState.cores.'4'.deepIsolatedLimit -le -32) `
        "Phase 4 smart deep seed + zero-loss bonus deeper probe & Phase 5 combined seed execute cleanly (deepSeed=$hadDeepSeed, bonus=$hadBonusProbe, combSeed=$hadCombSeed, Core4 deep=$($vfNegState.cores.'4'.deepIsolatedLimit))"

    # 6b. -IgnoreSiliconHistory disables seeding in the same directory and restores stock 0 -> -10 Phase 2 staircase!
    $evCountBeforeIgnore = @(Get-Content -Path $vfSimNegCfg.Paths.EventsLog).Count
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate -SkipBootGrace `
        -IgnoreSiliconHistory -RuntimeRootOverride $vfSimNegDir *> $null
    $vfIgnExit = $LASTEXITCODE
    $vfIgnState = Read-JsonShared -Path $vfSimNegCfg.Paths.StateFile -AsHashtable
    $allIgnLines = @(Get-Content -Path $vfSimNegCfg.Paths.EventsLog)
    $ignNewEvents = @($allIgnLines[$evCountBeforeIgnore..($allIgnLines.Count - 1)] | ForEach-Object { $_ | ConvertFrom-Json })
    $ignHadModelLoaded = @($ignNewEvents | Where-Object { $_.eventType -eq 'SILICON_VF_MODEL_LOADED' }).Count -gt 0
    $ignC2Probes = @($ignNewEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 2 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    Assert-True ($vfIgnExit -eq 0 -and (-not [bool]$vfIgnState.siliconVfSeed.enabled) -and (-not $ignHadModelLoaded) -and $ignC2Probes.Count -ge 2 -and $ignC2Probes[0] -eq 0 -and $ignC2Probes[1] -eq -6) `
        "-IgnoreSiliconHistory cleanly bypasses V/F seeding and restores stock 0 -> -6 CPPC-aware Phase 2 staircase (Core 2 probes: $($ignC2Probes -join ', '))"

    # 6c. High-eCLK positive prediction (vfPredFinal > 2): Phase 2 anchors at safePosAnchor > 0 BEFORE CO=0 (0 CO=0 crashes!)
    $vfSimPosDir = Join-Path $simV280Root 'vf_sim_pos'
    $vfSimPosCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $vfSimPosDir
    Initialize-WorkingDirectories -Config $vfSimPosCfg
    $priorSimPos = & $mkVfState 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]' '0x00A70F52' @(10,8,9,8,8,9) 105.5 'Express' 2 '2026-12-15T08:00:00Z' $true 'COMPLETED' -1 105
    Save-NamedProfile -Config $vfSimPosCfg -State $priorSimPos -Name 'Sim 8400F eCLK 105.5' -BclkMhz 105.5 | Out-Null

    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate -SkipBootGrace `
        -SimBclkMhz 105.5 -RuntimeRootOverride $vfSimPosDir *> $null
    $vfPosExit = $LASTEXITCODE
    $vfPosState = Read-JsonShared -Path $vfSimPosCfg.Paths.StateFile -AsHashtable
    $vfPosEvents = @(Get-Content -Path $vfSimPosCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $posC0Probes = @($vfPosEvents |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 0 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    Assert-True ($vfPosExit -eq 0 -and $vfPosState.status -eq 'COMPLETED' -and [bool]$vfPosState.siliconVfSeed.enabled -and $posC0Probes.Count -ge 1 -and $posC0Probes[0] -gt 0 -and ($posC0Probes -notcontains 0)) `
        "High-eCLK positive V/F prediction anchors Phase 2 at safePosAnchor=$($posC0Probes[0]) (>0) with ZERO CO=0 probes (Core 0 probes: $($posC0Probes -join ', '), exit=$vfPosExit)"

    # 7. v2.8.1 Regression Test A: Phase 5 unattributed CALC_ERROR when $subsetScope unrolls to $null (-CandidateCores $null)
    $nullCandScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($addFailAst280.Extent.Text)
$($recFailAst280.Extent.Text)

`$stNullP5 = @{
    hardware = @{ coMax = 15; physicalCores = 6 }; crashHistory = @()
    combined = @{ stageIdx = 1; rotateCoreIdx = 0; rounds = 0; done = `$false }
    cores = @{
        '0' = @{ combinedCandidate = -2; vfPredComb = -1; failedOffsets = @() }
        '1' = @{ combinedCandidate = -6; vfPredComb = -5; failedOffsets = @() }
        '2' = @{ combinedCandidate = -4; vfPredComb = -3; failedOffsets = @() }
        '3' = @{ combinedCandidate = -6; vfPredComb = -5; failedOffsets = @() }
        '4' = @{ combinedCandidate = -6; vfPredComb = -5; failedOffsets = @() }
        '5' = @{ combinedCandidate = -5; vfPredComb = -3; failedOffsets = @() }
    }
}
`$nullSubset = if (`$false) { @(0, 1) } else { @() }
Record-FailureAndBackoff -State `$stNullP5 -Phase 'Phase5_CombinedValidation' -Reason 'Prime95 rounding 0.5' -ErrorType 'CALC_ERROR' -TargetCore `$null -CandidateOffset `$null -AttributedCore -1 -CandidateCores `$nullSubset
return [PSCustomObject]@{
    C0 = [int]`$stNullP5.cores['0'].combinedCandidate
    C1 = [int]`$stNullP5.cores['1'].combinedCandidate
    C2 = [int]`$stNullP5.cores['2'].combinedCandidate
    C3 = [int]`$stNullP5.cores['3'].combinedCandidate
    C4 = [int]`$stNullP5.cores['4'].combinedCandidate
    C5 = [int]`$stNullP5.cores['5'].combinedCandidate
    StageIdx = [int]`$stNullP5.combined['stageIdx']
    Rounds   = [int]`$stNullP5.combined['rounds']
}
"@
    $nullCandRes = & ([scriptblock]::Create($nullCandScript)) $cfgStandard
    Assert-True ($nullCandRes.C0 -eq -2 -and $nullCandRes.C1 -eq -5 -and $nullCandRes.C2 -eq -4 -and $nullCandRes.C3 -eq -6 -and $nullCandRes.C4 -eq -6 -and $nullCandRes.C5 -eq -4 -and $nullCandRes.StageIdx -eq 0 -and $nullCandRes.Rounds -eq 1) `
        "v2.8.1 Phase 5 unattributed CALC_ERROR handles null -CandidateCores under StrictMode and backs off Core 5 (-5->-4) & Core 1 (-6->-5) cleanly (StageIdx=0, Rounds=1)"

    # 8. v2.8.1 Regression Test B: End-to-end -Resume from ABORTED_ERROR at Phase5_CombinedValidation completes interrupted backoff and finishes COMPLETED
    $vfP5ResDir = Join-Path $simV280Root 'vf_p5_resume'
    $vfP5ResCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $vfP5ResDir
    Initialize-WorkingDirectories -Config $vfP5ResCfg
    $nowIsoRes = [DateTime]::UtcNow.ToString('O')
    $p5SeedCos = @(-2, -6, -4, -6, -6, -5)
    $p5PredCos = @(-1, -5, -3, -5, -5, -3)
    $p5DeepCos = @(-2, -11, -14, -12, -16, -5)
    $p5CoresDict = [ordered]@{}
    $p5ApicMap = [ordered]@{}
    for ($ci = 0; $ci -lt 6; $ci++) {
        $p5ApicMap["$($ci * 2)"] = $ci
        $p5ApicMap["$($ci * 2 + 1)"] = $ci
        $p5CoresDict["$ci"] = [ordered]@{
            logicalCore = $ci; physicalSlot = $ci; ccd = 0; ccx = 0; apicIds = @(($ci * 2), ($ci * 2 + 1)); cppcPerfRank = 200
            initialCoOffset = 0; bsFailBound = -25; bsPassBound = -18; bsSeedOffset = $null; bsInitialized = $true
            bsZeroVerified = $true; bsPassVerified = $true; bsFailWasHard = $false; bsDone = $true; roughLimit = -18
            perfCurveDone = $true; perfCurve = @(); perfKnee = $p5DeepCos[$ci]
            deepCandidate = $p5DeepCos[$ci]; deepStageIdx = 5; lastFailedStageIdx = 3; stageOrder = @(3,0,1,2,4)
            completedStageNames = @(); fastScreenPassedForCo = $p5DeepCos[$ci]; canaryPassedForCo = $p5DeepCos[$ci]
            deepDone = $true; deepIsolatedLimit = $p5DeepCos[$ci]
            combinedCandidate = $p5SeedCos[$ci]; combinedLimit = $null
            discoveredFinalCo = $null; userAdjustCo = 0; finalRecommendedCo = $null
            vfPredRough = -18; vfPredDeep = $p5DeepCos[$ci]; vfPredComb = $p5PredCos[$ci]; vfPredFinal = ($p5PredCos[$ci] + 1)
            vfUncertaintyCo = 1; vfKillerStageIdx = 3; vfDeepSeedEvaluated = $true; vfDeepRaisedFromKnee = $false
            vfLastVerifiedDeepCo = $p5DeepCos[$ci]; vfCombSeedEvaluated = $true
            hardCrashes = 0; softErrors = 1; consecutiveCrashes = 0; failedOffsets = @()
        }
    }
    $abortedP5State = [ordered]@{
        schemaVersion = 2; status = 'ABORTED_ERROR'; profileName = 'Express'; currentPhase = 'Phase5_CombinedValidation'
        simulated = $true; bclkMhz = 100.0; safetyBufferCo = 2; userSafetyAddCo = 0
        startedUtc = $nowIsoRes; attemptStartedUtc = $nowIsoRes; updatedUtc = $nowIsoRes
        abortReason = "Unhandled script error: The property 'combinedCandidate' cannot be found on this object. Verify that the property exists."
        abortCategory = ''; pauseReason = ''; activeTest = $null; includeCinebench = $false
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; threadsPerCore = 2
            ccds = 1; isX3d = $false; archGeneration = 'Zen4'; codeName = 'Phoenix'; smuType = 'TYPE_APU2'; coMin = -40; coMax = 5; bclkMhz = 100.0
            initialFmaxMhz = 4950; truePeakFmaxMhz = 4950; effectiveMaxTempC = 92.0; apicToCoreMap = $p5ApicMap
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E'
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 4950; scalar = 1 }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 35811.0; peakTempC = 70.75 } }
        combined = [ordered]@{ stageIdx = 1; rotateCoreIdx = 0; rounds = 0; done = $false }
        soak = [ordered]@{ cleanSecondsElapsed = 0.0; cycleIdx = 0; adjustments = 0; done = $false }
        siliconVfSeed = [ordered]@{ enabled = $true; knotCount = 3; runCount = 4; confidence = 'High'; uncertaintyCo = 1 }
        cores = $p5CoresDict
        crashHistory = @(
            [ordered]@{ timestampUtc = $nowIsoRes; phase = 'Phase5_CombinedValidation'; type = 'CALC_ERROR'; core = $null; offset = $null; reason = 'Prime95 error in results.txt: FATAL ERROR: Rounding was 0.5, expected less than 0.4' }
        )
    }
    Save-JsonAtomic -Path $vfP5ResCfg.Paths.StateFile -Data $abortedP5State

    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Resume -Simulate -SkipBootGrace `
        -RuntimeRootOverride $vfP5ResDir *> $null
    $p5ResExit = $LASTEXITCODE
    $p5ResState = Read-JsonShared -Path $vfP5ResCfg.Paths.StateFile -AsHashtable
    $p5ResEvents = @(Get-Content -Path $vfP5ResCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $hadBackoffRec = @($p5ResEvents | Where-Object { $_.eventType -eq 'COMBINED_BACKOFF_RECOVERED' -and $_.message -match 'cores \(5,1\)' -and $_.message -match '0:-2,1:-5,2:-4,3:-6,4:-6,5:-4' }).Count -eq 1
    $hadResFromErr = @($p5ResEvents | Where-Object { $_.eventType -eq 'STATE_RESUMED_FROM_ERROR' }).Count -eq 1
    Assert-True ($p5ResExit -eq 0 -and $p5ResState.status -eq 'COMPLETED' -and $hadBackoffRec -and $hadResFromErr -and [int]$p5ResState.cores.'5'.combinedLimit -eq -4 -and [int]$p5ResState.cores.'1'.combinedLimit -eq -5) `
        "v2.8.1 -Resume from ABORTED_ERROR at Phase5_CombinedValidation completes interrupted backoff (5,1 -> -4,-5) and runs cleanly to COMPLETED (exit=$p5ResExit)"
}
finally {
    Remove-Item -Path $simV280Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10j. Guided Onboarding v3: Thermal PPT Step-Down, Null TDC/EDC & AM5 Hardware Advisor
# ==============================================================================
Write-Host "`n=== 10j. Guided Onboarding v3: Thermal PPT Step-Down, Null TDC/EDC & AM5 Advisor ===" -ForegroundColor Cyan

$simV3Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v3-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV3Root | Out-Null

    # 1. Invoke-ThermalLimitMitigation opt-in PPT step-down on BIOS_Current (ppt=$null) with fusedPowerLimitW=88 and Phase 1 Tuned_105W/125W
    $orchAstV3 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $mitAstV3 = $orchAstV3.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ThermalLimitMitigation' }, $true)
    $optInStepCfg = [PSCustomObject]@{ Safety = [PSCustomObject]@{ enableThermalPptStepDown = $true } }
    $mitTestScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$Simulate = `$true
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Get-EffectiveMaxTempC { param(`$State) return 92.0 }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Set-SmuPbo { param(`$Config, `$Ppt, `$Tctl) return @{ ok = `$true } }
function Stop-RunForThermalLimit { param(`$State, `$Phase, `$Reason) throw "THERMAL_ABORT:`$Reason" }
$($mitAstV3.Extent.Text)

# Case A: BIOS_Current (ppt=null) + fused=88W + Phase 1 Tuned_105W matched faster/hotter -> 115W -> 100W (NOT 88->73!), then 2nd hit 100W -> 90W
`$st105 = @{
    thermalMitigations = 0
    hardware = @{ fusedPowerLimitW = 88; configuredPowerLimitW = 0; ccds = 1 }
    pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = `$null; tdc = `$null; edc = `$null }
    pboSweepRuns = @(
        @{ name = 'BIOS_Current'; ppt = `$null; computeTimeSec = 5.85; peakTempC = 82.0; ok = `$true; failed = `$false },
        @{ name = 'Tuned_105W';   ppt = 105;   computeTimeSec = 5.95; peakTempC = 81.5; ok = `$true; failed = `$false },
        @{ name = 'Tuned_125W';   ppt = 125;   computeTimeSec = 5.50; peakTempC = 87.5; ok = `$true; failed = `$false }
    )
}
`$null = Invoke-ThermalLimitMitigation -State `$st105 -Phase 'Phase4_DeepIsolated' -Reason 'Prime95 small-FFT hit 92C'
`$step1Ppt = [int]`$st105.pboEnvelope['ppt']
`$step1Name = [string]`$st105.pboEnvelope['selectedName']
`$null = Invoke-ThermalLimitMitigation -State `$st105 -Phase 'Phase4_DeepIsolated' -Reason 'Prime95 small-FFT hit 92C again'
`$step2Ppt = [int]`$st105.pboEnvelope['ppt']
`$step2Name = [string]`$st105.pboEnvelope['selectedName']

# Case B: BIOS_Current matched Tuned_125W -> 125W -> 110W
`$st125 = @{
    thermalMitigations = 0
    hardware = @{ fusedPowerLimitW = 88; configuredPowerLimitW = 0; ccds = 1 }
    pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = `$null; tdc = `$null; edc = `$null }
    pboSweepRuns = @(
        @{ name = 'BIOS_Current'; ppt = `$null; computeTimeSec = 5.55; peakTempC = 87.0; ok = `$true; failed = `$false },
        @{ name = 'Tuned_105W';   ppt = 105;   computeTimeSec = 5.95; peakTempC = 81.5; ok = `$true; failed = `$false },
        @{ name = 'Tuned_125W';   ppt = 125;   computeTimeSec = 5.60; peakTempC = 86.5; ok = `$true; failed = `$false }
    )
}
`$null = Invoke-ThermalLimitMitigation -State `$st125 -Phase 'Phase4_DeepIsolated' -Reason 'Prime95 small-FFT hit 92C'

# Case C: Priority 1 live configuredPowerLimitW=140 (> fused 88W) -> 140W -> 125W
`$stCfg = @{
    thermalMitigations = 0
    hardware = @{ fusedPowerLimitW = 88; configuredPowerLimitW = 140; ccds = 1 }
    pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = `$null; tdc = `$null; edc = `$null }
    pboSweepRuns = @()
}
`$null = Invoke-ThermalLimitMitigation -State `$stCfg -Phase 'Phase4_DeepIsolated' -Reason 'Prime95 small-FFT hit 92C'

return [PSCustomObject]@{
    Step1Ppt   = `$step1Ppt
    Step1Name  = `$step1Name
    Step2Ppt   = `$step2Ppt
    Step2Name  = `$step2Name
    Matched125 = [int]`$st125.pboEnvelope['ppt']
    Cfg140Ppt  = [int]`$stCfg.pboEnvelope['ppt']
}
"@
    $mitRes = & ([scriptblock]::Create($mitTestScript)) $optInStepCfg
    Assert-True ($mitRes.Step1Ppt -eq 100 -and $mitRes.Step1Name -eq 'ThermalStepped_100W' -and $mitRes.Step2Ppt -eq 90 -and $mitRes.Step2Name -eq 'ThermalStepped_90W') `
        "Invoke-ThermalLimitMitigation opt-in on BIOS_Current (fused=88W, matched Tuned_105W) steps 115W->100W->90W instead of 88W->73W (got $($mitRes.Step1Ppt)W->$($mitRes.Step2Ppt)W)"
    Assert-True ($mitRes.Matched125 -eq 110 -and $mitRes.Cfg140Ppt -eq 125) `
        "Invoke-ThermalLimitMitigation opt-in infers Tuned_125W->110W and honors configuredPowerLimitW 140W->125W (got 125->$($mitRes.Matched125)W, 140->$($mitRes.Cfg140Ppt)W)"

    # 2. ReportGenerator.ps1 formats null TDC/EDC as Auto (Motherboard) and adds ThermalStepped_* note
    $repV3Dir = Join-Path $simV3Root 'rep_null_tdc'
    $repV3Cfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $repV3Dir
    Initialize-WorkingDirectories -Config $repV3Cfg
    $nullTdcState = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0
        bclkMhz = 104.0; simulated = $true; currentPhase = 'Phase7_FinalBenchmarkAndReport'
        startedUtc = '2026-12-18T01:00:00Z'; updatedUtc = '2026-12-18T02:00:00Z'; completedUtc = '2026-12-18T02:00:00Z'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 2; logicalThreads = 4; ccds = 1
            isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 104.0; initialFmaxMhz = 4950; truePeakFmaxMhz = 5148; effectiveMaxTempC = 92.0
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
        }
        pboEnvelope = [ordered]@{ selectedName = 'ThermalStepped_100W'; ppt = 100; tdc = $null; edc = $null; fmaxMhz = 4950; scalar = 1 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; discoveredFinalCo = -1; finalRecommendedCo = -1; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 200; discoveredFinalCo = -5; finalRecommendedCo = -5; hardCrashes = 0; softErrors = 0 }
        }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 34850.0; peakTempC = 72.0 } }
        finalBench = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 37120.0; peakTempC = 74.2 } }
        soak = [ordered]@{ cleanSecondsElapsed = 10800 }
        crashHistory = @()
    }
    $repV3Art = Export-FinalArtifacts -Config $repV3Cfg -State $nullTdcState
    $repV3Md = Get-Content -Path $repV3Art.MarkdownReport -Raw
    $repV3Html = Get-Content -Path $repV3Art.HtmlDashboard -Raw
    Assert-True ($repV3Md -match 'PPT:\s*`100`,\s*TDC:\s*`Auto \(Motherboard\)`,\s*EDC:\s*`Auto \(Motherboard\)`' -and $repV3Md -notmatch 'TDC:\s*``,\s*EDC:\s*``' -and $repV3Md -notmatch 'TDC:\s*,\s*EDC:\s*' -and $repV3Md -match 'Prime95 small-FFT thermal mitigation' -and $repV3Html -match 'Auto \(Motherboard\)') `
        "ReportGenerator.ps1 formats null TDC/EDC as Auto (Motherboard) in MD & HTML and notes Prime95 small-FFT thermal mitigation"

    # 3. Get-Am5HardwareAdvisorReport enforces Blissful Ignorance across 7800X3D, 9800X3D, 8400F & 9950X3D with C# parity
    Assert-True ((Test-Am5AsyncEclkBoard -MbName 'ROG STRIX X870E-E GAMING WIFI') -and (Test-Am5AsyncEclkBoard -MbName 'ROG CROSSHAIR X870E HERO') -and (Test-Am5AsyncEclkBoard -MbName 'X870E Taichi') -and (Test-Am5AsyncEclkBoard -MbName 'X870E AORUS MASTER') -and (Test-Am5AsyncEclkBoard -MbName 'MEG X870E GODLIKE') -and (-not (Test-Am5AsyncEclkBoard -MbName 'MAG B650 TOMAHAWK WIFI'))) `
        "Test-Am5AsyncEclkBoard matches verified async eCLK boards and rejects sync BCLK boards"

    # 3a. 7800X3D + MSI B650 (sync board, Zen 4, 1-CCD): ONLY 2 unlocks (omits async_eclk, zen5_curve_shaper, x3d_dual_ccd_parking; zero BCLK/NVMe mentions)
    $adv7800 = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 7 7800X3D 8-Core Processor' -ArchGeneration 'Zen4' -IsX3d $true -Ccds 1 `
        -MbVendor 'Micro-Star International Co., Ltd.' -MbName 'MAG B650 TOMAHAWK WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 3000 -UclkMhz 3000 -FclkMhz 2000 -VddcrSocV 1.21 -DimmCount 2 -TotalRamGb 32 -ConfiguredRamMts 6000 -HasNonZeroCo $false -SkipLiveSystemQueries
    $ids7800 = @($adv7800.unlocks | ForEach-Object { $_.id })
    $adv7800Text = (@($adv7800.unlocks | ForEach-Object { "$($_.title) $($_.shortSummary) $($_.actionHint)" })) -join ' '
    Assert-True ((($ids7800 -join ',') -eq 'ddr5_uclk_fclk,pbo_power_envelope') -and (-not $adv7800.hasAsyncEclk) -and ($ids7800 -notcontains 'async_eclk') -and ($ids7800 -notcontains 'zen5_curve_shaper') -and ($ids7800 -notcontains 'x3d_dual_ccd_parking') -and ($adv7800Text -notmatch 'BCLK|NVMe|Curve Shaper') -and $adv7800.vendor -eq 'MSI' -and $adv7800.biosEntryKey -eq 'Del' -and $adv7800.biosAdvancedHint -eq 'Press F7 for Advanced Mode' -and (-not $adv7800.supportsBoostOverride) -and (-not $adv7800.needsAnyBiosChange) -and $adv7800.biosChecklist.Count -eq 3 -and $adv7800.biosChecklist[1].plainTitle -eq 'AMD Boost' -and $adv7800.biosChecklist[1].targetValuePill -notmatch '\+200') `
        "Get-Am5HardwareAdvisorReport 7800X3D + MSI (Blissful Ignorance): 2 unlocks only, zero async_eclk/zen5_curve_shaper/x3d_dual_ccd_parking or BCLK/NVMe mentions"

    # 3b. 9800X3D + Gigabyte (sync board, Zen 5, 1-CCD): 3 unlocks (contains zen5_curve_shaper; omits async_eclk & x3d_dual_ccd_parking)
    $adv9800 = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 7 9800X3D 8-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 1 `
        -MbVendor 'Gigabyte Technology Co., Ltd.' -MbName 'B650E AORUS ELITE AX ICE' -BclkMhz 100.0 `
        -UclkMode '1:2' -MclkMhz 3200 -UclkMhz 1600 -FclkMhz 2000 -VddcrSocV 1.24 -DimmCount 2 -TotalRamGb 32 -ConfiguredRamMts 6400 -CurveShaperSupported $true -CurveShaperHasNonZero $false -SkipLiveSystemQueries
    $ids9800 = @($adv9800.unlocks | ForEach-Object { $_.id })
    Assert-True ((($ids9800 -join ',') -eq 'ddr5_uclk_fclk,zen5_curve_shaper,pbo_power_envelope') -and (-not $adv9800.hasAsyncEclk) -and ($ids9800 -contains 'zen5_curve_shaper') -and ($ids9800 -notcontains 'async_eclk') -and ($ids9800 -notcontains 'x3d_dual_ccd_parking') -and $adv9800.vendor -eq 'Gigabyte' -and $adv9800.biosEntryKey -eq 'Del' -and [string]::IsNullOrEmpty($adv9800.biosAdvancedHint) -and $adv9800.needsAnyBiosChange -and $adv9800.supportsBoostOverride -and $adv9800.memoryAndFabric.hasGearPenalty -and $adv9800.memoryAndFabric.status -eq 'Warning' -and $adv9800.zen5CurveShaper.applicable -and $adv9800.zen5CurveShaper.status -eq 'Opportunity' -and $adv9800.biosChecklist.Count -eq 3 -and $adv9800.biosChecklist[1].targetValuePill -match '\+200 MHz') `
        "Get-Am5HardwareAdvisorReport 9800X3D + Gigabyte (Blissful Ignorance): 3 unlocks with zen5_curve_shaper, zero async_eclk/x3d_dual_ccd_parking, flags 1:2 penalty"

    # 3c. 8400F + ASUS X870E-E (async board, Zen 4, 1-CCD): 3 unlocks (contains async_eclk; omits zen5_curve_shaper & x3d_dual_ccd_parking)
    $adv8400 = Get-Am5HardwareAdvisorReport -State @{ status = 'COMPLETED' } -CpuName 'AMD Ryzen 5 8400F 6-Core Processor' -ArchGeneration 'Zen4' -IsX3d $false -Ccds 1 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 104.0 `
        -UclkMode '1:1' -MclkMhz 2700 -UclkMhz 2700 -FclkMhz 2000 -VddcrSocV 1.20 -DimmCount 2 -TotalRamGb 64 -ConfiguredRamMts 5400 `
        -PboSelectedName 'ThermalStepped_73W' -PboPptW 73 -SkipLiveSystemQueries
    $ids8400 = @($adv8400.unlocks | ForEach-Object { $_.id })
    Assert-True ((($ids8400 -join ',') -eq 'async_eclk,ddr5_uclk_fclk,pbo_power_envelope') -and $adv8400.hasAsyncEclk -and ($ids8400 -contains 'async_eclk') -and ($ids8400 -notcontains 'zen5_curve_shaper') -and ($ids8400 -notcontains 'x3d_dual_ccd_parking') -and $adv8400.vendor -eq 'ASUS' -and $adv8400.asyncEclk.boardSupported -and $adv8400.asyncEclk.isActive -and $adv8400.asyncEclk.status -eq 'Active' -and $adv8400.hasThermalPptCap -and $adv8400.thermalPptCapW -eq 73 -and (-not $adv8400.needsAnyBiosChange) -and (-not $adv8400.biosChecklist[1].needsBiosChange) -and $adv8400.pboAndPower.status -eq 'Warning' -and $adv8400.pboAndPower.isActionable -and $adv8400.pboAndPower.badgeText -match '73W') `
        "Get-Am5HardwareAdvisorReport 8400F + ASUS X870E-E (Blissful Ignorance): 3 unlocks with async_eclk & 73W PPT cap (not a BIOS change), zero zen5_curve_shaper/x3d_dual_ccd_parking"

    # 3d. 9950X3D + ASUS X870E-E (async board, Zen 5, Dual-CCD X3D): all 5 unlocks + beginner 4800 RAM NeedsBiosChange filtering
    $adv9950 = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 3000 -UclkMhz 3000 -FclkMhz 2000 -VddcrSocV 1.22 -DimmCount 2 -TotalRamGb 64 -ConfiguredRamMts 6000 `
        -HasNonZeroCo $false -CurveShaperSupported $true -CurveShaperHasNonZero $false `
        -MockVcacheServiceRunning $false -MockGameModeEnabled $true -SkipLiveSystemQueries
    $ids9950 = @($adv9950.unlocks | ForEach-Object { $_.id })
    Assert-True ((($ids9950 -join ',') -eq 'async_eclk,ddr5_uclk_fclk,x3d_dual_ccd_parking,zen5_curve_shaper,pbo_power_envelope') -and $adv9950.isDualCcdX3d -and $adv9950.hasAsyncEclk -and $adv9950.biosEntryKey -eq 'Del or F2' -and $adv9950.biosAdvancedHint -eq 'Press F7 for Advanced Mode' -and $adv9950.biosSaveKey -eq 'F10' -and $adv9950.asyncEclk.status -eq 'Opportunity' -and $adv9950.x3dDualCcdParking.status -eq 'Warning' -and $adv9950.zen5CurveShaper.applicable -and $adv9950.biosChecklist.Count -eq 4 -and $adv9950.biosChecklist[3].id -eq 'cppc_driver' -and $adv9950.biosChecklist[3].targetValuePill -eq 'Auto (or Driver)') `
        "Get-Am5HardwareAdvisorReport 9950X3D + ASUS X870E-E: all 5 unlocks (async_eclk + zen5_curve_shaper + x3d_dual_ccd_parking) & 4-step CPPC Auto (or Driver) checklist"

    $adv9950Beg = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 2400 -UclkMhz 2400 -FclkMhz 1800 -VddcrSocV 1.05 -DimmCount 2 -TotalRamGb 64 -ConfiguredRamMts 4800 -ExpoActive $false `
        -HasNonZeroCo $false -CurveShaperSupported $true -CurveShaperHasNonZero $false -SkipLiveSystemQueries
    Assert-True ($adv9950Beg.needsAnyBiosChange -and $adv9950Beg.needsBiosChangeCount -eq 2 -and $adv9950Beg.biosChecklist[0].needsBiosChange -and $adv9950Beg.biosChecklist[0].plainStatusText -match '4800' -and $adv9950Beg.memoryAndFabric.status -eq 'Warning' -and $adv9950Beg.memoryAndFabric.badgeText -match 'Turn On EXPO' -and $adv9950Beg.biosChecklist[1].needsBiosChange -and (-not $adv9950Beg.biosChecklist[2].needsBiosChange) -and (-not $adv9950Beg.biosChecklist[3].needsBiosChange)) `
        "Get-Am5HardwareAdvisorReport 9950X3D beginner pre-check (4800 RAM, EXPO off, CO=0, unprobed CPPC): flags 2/4 BIOS changes (EXPO + PBO), marks 4800 RAM as Warning, and keeps Starting Curve & unprobed CPPC clean"

    # 3e. v3.1.4 Live SMU FMax PBO +200 MHz detection (9950X3D paused at 5950 MHz with 170W <= 225W fused PPT) & non-zero BIOS CO Warning parity
    $adv9950Boost = Get-Am5HardwareAdvisorReport -State @{ status = 'PAUSED'; hardware = @{ initialFmaxMhz = 5950; configuredPowerLimitW = 170; fusedPowerLimitW = 225 } } `
        -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 3000 -UclkMhz 3000 -FclkMhz 2100 -VddcrSocV 1.20 -DimmCount 2 -TotalRamGb 64 -ConfiguredRamMts 6000 `
        -HasNonZeroCo $false -CurveShaperSupported $true -CurveShaperHasNonZero $false `
        -MockVcacheServiceRunning $true -MockGameModeEnabled $true -SkipLiveSystemQueries
    $adv9950StockFmax = Get-Am5HardwareAdvisorReport -State @{ status = 'PAUSED'; hardware = @{ initialFmaxMhz = 5750; configuredPowerLimitW = 170; fusedPowerLimitW = 225 } } `
        -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 3000 -UclkMhz 3000 -FclkMhz 2100 -VddcrSocV 1.20 -DimmCount 2 -TotalRamGb 64 -ConfiguredRamMts 6000 `
        -HasNonZeroCo $false -CurveShaperSupported $true -CurveShaperHasNonZero $false `
        -MockVcacheServiceRunning $true -MockGameModeEnabled $true -SkipLiveSystemQueries
    $advNonZeroCo = Get-Am5HardwareAdvisorReport -State @{ status = 'PAUSED'; hardware = @{ initialFmaxMhz = 5450 } } `
        -CpuName 'AMD Ryzen 7 9800X3D 8-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 1 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
        -UclkMode '1:1' -MclkMhz 3000 -UclkMhz 3000 -FclkMhz 2000 -VddcrSocV 1.20 -DimmCount 2 -TotalRamGb 32 -ConfiguredRamMts 6000 `
        -HasNonZeroCo $true -CurveShaperSupported $true -CurveShaperHasNonZero $false -SkipLiveSystemQueries
    $coWarnUnlock = @($advNonZeroCo.unlocks | Where-Object { $_.id -eq 'bios_co_nonzero' })
    Assert-True ((-not $adv9950Boost.needsAnyBiosChange) -and $adv9950Boost.needsBiosChangeCount -eq 0 -and (-not $adv9950Boost.biosChecklist[1].needsBiosChange) -and $adv9950Boost.biosChecklist[1].liveVerifyText -match '5950' -and $adv9950Boost.pboAndPower.status -eq 'Active' -and $adv9950Boost.pboAndPower.badgeText -match '5950' -and $adv9950StockFmax.needsAnyBiosChange -and $adv9950StockFmax.biosChecklist[1].needsBiosChange -and $adv9950StockFmax.pboAndPower.status -eq 'Opportunity' -and $coWarnUnlock.Count -eq 1 -and $coWarnUnlock[0].status -eq 'Warning' -and $coWarnUnlock[0].badgeText -match 'Reset CO = 0') `
        "v3.1.4 Get-Am5HardwareAdvisorReport detects live 5950 MHz PBO +200 MHz override on paused 9950X3D (0 BIOS fixes), keeps stock 5750 MHz flagged, and surfaces bios_co_nonzero Warning"

    # 3f. v3.2.0 5-State Dual-CCD X3D CPPC Auto/Driver & Windows Chipset Driver classification
    $cppcBaseParams = @{
        State                  = @{ status = 'PAUSED'; hardware = @{ initialFmaxMhz = 5950; configuredPowerLimitW = 170; fusedPowerLimitW = 225 } }
        CpuName                = 'AMD Ryzen 9 9950X3D 16-Core Processor'
        ArchGeneration         = 'Zen5'
        IsX3d                  = $true
        Ccds                   = 2
        MbVendor               = 'ASUSTeK COMPUTER INC.'
        MbName                 = 'ROG STRIX X870E-E GAMING WIFI'
        BclkMhz                = 100.0
        UclkMode               = '1:1'
        MclkMhz                = 3000
        UclkMhz                = 3000
        FclkMhz                = 2000
        VddcrSocV              = 1.20
        DimmCount              = 2
        TotalRamGb             = 64
        ConfiguredRamMts       = 6000
        HasNonZeroCo           = $false
        CurveShaperSupported   = $true
        CurveShaperHasNonZero  = $false
        SkipLiveSystemQueries  = $true
    }
    $cppcMissing  = Get-Am5HardwareAdvisorReport @cppcBaseParams -MockVcacheServiceInstalled $false -MockVcacheServiceRunning $false -MockGameModeEnabled $true
    $cppcStopped  = Get-Am5HardwareAdvisorReport @cppcBaseParams -MockVcacheServiceInstalled $true  -MockVcacheServiceRunning $false -MockGameModeEnabled $true
    $cppcGmOff    = Get-Am5HardwareAdvisorReport @cppcBaseParams -MockVcacheServiceInstalled $true  -MockVcacheServiceRunning $true  -MockGameModeEnabled $false
    $cppcActive   = Get-Am5HardwareAdvisorReport @cppcBaseParams -MockVcacheServiceInstalled $true  -MockVcacheServiceRunning $true  -MockGameModeEnabled $true
    $cppcUnprobed = Get-Am5HardwareAdvisorReport @cppcBaseParams

    Assert-True (
        $cppcMissing.x3dDualCcdParking.vcacheServiceProbed -and ($cppcMissing.x3dDualCcdParking.vcacheServiceInstalled -eq $false) -and
        $cppcMissing.x3dDualCcdParking.status -eq 'Warning' -and $cppcMissing.x3dDualCcdParking.badgeText -eq '⚠ Install AMD Driver' -and
        (-not $cppcMissing.biosChecklist[3].needsBiosChange) -and $cppcMissing.biosChecklist[3].targetValuePill -eq 'AMD Chipset Driver' -and
        $cppcStopped.x3dDualCcdParking.vcacheServiceProbed -and ($cppcStopped.x3dDualCcdParking.vcacheServiceInstalled -eq $true) -and
        $cppcStopped.x3dDualCcdParking.status -eq 'Warning' -and $cppcStopped.x3dDualCcdParking.badgeText -eq '⚠ Check CPPC Auto' -and
        $cppcStopped.biosChecklist[3].needsBiosChange -and $cppcStopped.biosChecklist[3].targetValuePill -eq 'Auto (or Driver)' -and
        $cppcGmOff.x3dDualCcdParking.status -eq 'Warning' -and $cppcGmOff.x3dDualCcdParking.badgeText -eq '⚠ Game Mode Off' -and
        (-not $cppcGmOff.biosChecklist[3].needsBiosChange) -and $cppcGmOff.biosChecklist[3].targetValuePill -eq 'Game Mode On' -and
        $cppcActive.x3dDualCcdParking.status -eq 'Active' -and $cppcActive.x3dDualCcdParking.badgeText -eq '✓ Active' -and
        (-not $cppcActive.biosChecklist[3].needsBiosChange) -and $cppcActive.biosChecklist[3].targetValuePill -eq 'Auto / Driver' -and
        (-not $cppcUnprobed.x3dDualCcdParking.vcacheServiceProbed) -and $cppcUnprobed.x3dDualCcdParking.status -eq 'Opportunity' -and
        (-not $cppcUnprobed.biosChecklist[3].needsBiosChange) -and $cppcUnprobed.biosChecklist[3].targetValuePill -eq 'Auto / Driver'
    ) "v3.2.0 Get-Am5HardwareAdvisorReport 5-state Dual-CCD X3D CPPC parity (Missing->Warning/Install AMD Driver/no BIOS, Stopped->Warning/needsBiosChange, GameModeOff->Warning/no BIOS, Active->Active/no BIOS, Unprobed->Opportunity/no BIOS)"
}
finally {
    Remove-Item -Path $simV3Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10k. v3.4 SMU Engine: Cliff-Drop Pulse, Zen 5 Curve Shaper & Standalone RAM/IMC Certifier
# ==============================================================================
Write-Host "`n=== 10k. v3.4 Engine: Cliff-Drop Pulse, Zen 5 Curve Shaper & RAM/IMC Certifier ===" -ForegroundColor Cyan

$simV34Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v34-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV34Root | Out-Null

    # 1. SmuCtl CLI help & fast non-admin cliff-drop pulse smoke tests (--mode cliff & --sync-drop)
    $helpV34 = (& $cfg.Paths.SmuCtlExe --help 2>&1 | Out-String)
    Assert-True ($LASTEXITCODE -eq 0 -and $helpV34 -match 'set-cs' -and $helpV34 -match 'reset-cs' -and $helpV34 -match '--mode' -and $helpV34 -match '--sync-drop') `
        "SmuCtl --help documents set-cs, reset-cs, --mode <mixed|cliff>, and --sync-drop"

    $cliffSingleRaw = (& $cfg.Paths.SmuCtlExe pulse --core 0 --duration-sec 2 --mode cliff 2>&1 | Out-String)
    $cliffSingleExit = $LASTEXITCODE
    $cliffSingleJson = $cliffSingleRaw | ConvertFrom-Json
    Assert-True ($cliffSingleExit -eq 0 -and $cliffSingleJson.ok -and $cliffSingleJson.mode -eq 'cliff' -and [int]$cliffSingleJson.cliffDropsCompleted -gt 0 -and [int]$cliffSingleJson.errorCount -eq 0) `
        "SmuCtl pulse --core 0 --mode cliff passes cleanly (drops=$($cliffSingleJson.cliffDropsCompleted), elapsed=$($cliffSingleJson.elapsedSec)s)"

    $cliffSyncRaw = (& $cfg.Paths.SmuCtlExe pulse --core -1 --duration-sec 2 --mode cliff --sync-drop 2>&1 | Out-String)
    $cliffSyncExit = $LASTEXITCODE
    $cliffSyncJson = $cliffSyncRaw | ConvertFrom-Json
    Assert-True ($cliffSyncExit -eq 0 -and $cliffSyncJson.ok -and $cliffSyncJson.mode -eq 'cliff' -and [int]$cliffSyncJson.targetCore -eq -1 -and [int]$cliffSyncJson.cliffDropsCompleted -gt 0 -and [int]$cliffSyncJson.errorCount -eq 0 -and @($cliffSyncJson.threadIds).Count -ge 1) `
        "SmuCtl pulse --core -1 --mode cliff --sync-drop passes across $(@($cliffSyncJson.threadIds).Count) cores (drops=$($cliffSyncJson.cliffDropsCompleted), elapsed=$($cliffSyncJson.elapsedSec)s)"

    # 2. Simulated Zen 5 Express E2E: Curve Shaper discovery (High=-6, Max=-3), Apply-FinalOverclock.ps1 set-cs emission & Phase 5 Stage 5/5 cliff-drop
    $zen5Dir = Join-Path $simV34Root 'zen5_cs'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimArchGeneration Zen5 -RuntimeRootOverride $zen5Dir *> $null
    $z5Exit = $LASTEXITCODE
    $z5State = Read-JsonShared -Path (Join-Path $zen5Dir 'state\state.json') -AsHashtable
    $z5Events = @(Get-Content -Path (Join-Path $zen5Dir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $z5Apply = Get-Content -Path (Join-Path $zen5Dir 'reports\Apply-FinalOverclock.ps1') -Raw
    $z5Md = Get-Content -Path (Join-Path $zen5Dir 'reports\FINAL_REPORT.md') -Raw
    $z5Html = Get-Content -Path (Join-Path $zen5Dir 'reports\dashboard.html') -Raw
    $z5Cs = $z5State['curveShaper']
    $z5HadCliffStage = @($z5Events | Where-Object { $_.eventType -eq 'COMBINED_CLIFF_DROP' }).Count -ge 1
    $z5HadHeadroomCap = @($z5Events | Where-Object { $_.eventType -eq 'CURVE_SHAPER_HEADROOM_CAP' }).Count -ge 1
    Assert-True ($z5Exit -eq 0 -and $z5State.status -eq 'COMPLETED' -and $z5HadCliffStage -and $z5State.pboEnvelope.selectedName -eq 'BIOS_Current' -and $null -eq $z5State.pboEnvelope.ppt) `
        "Simulated Zen 5 Express run completes with Stage 5/5 COMBINED_CLIFF_DROP and BIOS_Current (no auto PPT cap)"
    Assert-True ($null -ne $z5Cs -and [bool]$z5Cs.done -and [bool]$z5Cs.tuned -and $z5HadHeadroomCap -and [int]$z5Cs.medFreqFinal -lt 0 -and [int]$z5Cs.highFreqFinal -eq 0 -and [int]$z5Cs.maxFreqFinal -eq 0 -and $z5Cs.spec -match '^med:0,-\d+,-\d+$') `
        "Zen 5 Curve Shaper enforces per-core failedOffsets ceiling invariant on High & Max (both 0) while safely polishing Med-Freq ('$($z5Cs.spec)', med=$($z5Cs.medFreqFinal))"
    Assert-True ($z5Apply -match "set-cs --spec 'med:0,-\d+,-\d+'" -and $z5Md -match 'Zen 5 Curve Shaper' -and $z5Md -match 'Medium Frequency Band' -and $z5Html -match 'curveShaperCard') `
        "Zen 5 ReportGenerator emits set-cs in Apply-FinalOverclock.ps1 and renders Curve Shaper Med-Freq summary in FINAL_REPORT.md & dashboard.html"

    # 3. Simulated Zen 4 Express E2E: Curve Shaper auto-skips in 0ms + Phase 5 Stage 5/5 cliff-drop runs cleanly
    $zen4Dir = Join-Path $simV34Root 'zen4_skip'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimArchGeneration Zen4 -RuntimeRootOverride $zen4Dir *> $null
    $z4Exit = $LASTEXITCODE
    $z4State = Read-JsonShared -Path (Join-Path $zen4Dir 'state\state.json') -AsHashtable
    $z4Events = @(Get-Content -Path (Join-Path $zen4Dir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $z4Apply = Get-Content -Path (Join-Path $zen4Dir 'reports\Apply-FinalOverclock.ps1') -Raw
    $z4Cs = $z4State['curveShaper']
    $z4HadCliffStage = @($z4Events | Where-Object { $_.eventType -eq 'COMBINED_CLIFF_DROP' }).Count -ge 1
    $z4HadCsProbe = @($z4Events | Where-Object { $_.eventType -eq 'CURVE_SHAPER_START' }).Count -gt 0
    Assert-True ($z4Exit -eq 0 -and $z4State.status -eq 'COMPLETED' -and $z4HadCliffStage -and (-not $z4HadCsProbe) -and $null -ne $z4Cs -and [bool]$z4Cs.done -and (-not [bool]$z4Cs.tuned) -and (-not [bool]$z4Cs.supported) -and ($z4Apply -notmatch 'set-cs')) `
        "Simulated Zen 4 Express run executes Phase 5 Stage 5/5 cliff-drop and auto-skips Curve Shaper cleanly (no set-cs emitted)"

    # 4. Curve Shaper crash isolation & Phase 6 Curve-Shaper-first backoff (AST-extracted Record-FailureAndBackoff)
    $orchAstV34 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $recFailAst34 = $orchAstV34.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst34 = $orchAstV34.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $fmtCsAst34   = $orchAstV34.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-CurveShaperSpec' }, $true)
    $csRecoveryScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($fmtCsAst34.Extent.Text)
$($addFailAst34.Extent.Text)
$($recFailAst34.Extent.Text)

# Case A: Hard crash during CurveShaper-High-M-12 (after -9 passed) locks High to -6 without touching Core 0 CO (-28) or crash counter
`$stCsCrash = @{
    hardware = @{ coMax = 5; physicalCores = 1 }; crashHistory = @()
    cores = @{ '0' = @{ finalRecommendedCo = -28; combinedCandidate = -30; hardCrashes = 0; failedOffsets = @() } }
    curveShaper = [ordered]@{ supported = `$true; probeVerified = `$true; done = `$false; tuned = `$false; highFreqRaw = -9; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0; highBandDone = `$false; maxBandDone = `$false; activeBand = 'High'; activeCandidate = -12; spec = '' }
}
Record-FailureAndBackoff -State `$stCsCrash -Phase 'Phase5_CombinedValidation' -Reason 'Hard reboot during CS High -12' -ErrorType 'HARD_CRASH' -TargetCore 0 -CandidateOffset -12 -TestName 'CurveShaper-High-M-12'

# Case B: Phase 6 soak error while Curve Shaper active (-6/-3) backs off CS -> (-3/0) FIRST without modifying Core 0 finalRecommendedCo (-28) or failedOffsets!
`$stP6Cs = @{
    hardware = @{ coMax = 5; physicalCores = 1 }; crashHistory = @()
    soak = [ordered]@{ cleanSecondsElapsed = 100.0; adjustments = 0 }
    cores = @{ '0' = @{ finalRecommendedCo = -28; discoveredFinalCo = -28; hardCrashes = 0; softErrors = 0; failedOffsets = @() } }
    curveShaper = [ordered]@{ supported = `$true; done = `$true; tuned = `$true; highFreqFinal = -6; maxFreqFinal = -3; spec = 'high:0,-6,-6;max:0,-3,-3' }
}
Record-FailureAndBackoff -State `$stP6Cs -Phase 'Phase6_LongSoak' -Reason 'Soak WHEA' -ErrorType 'WHEA_ERROR' -TargetCore 0 -CandidateOffset -28 -AttributedCore 0

return [PSCustomObject]@{
    CrashHighFinal = [int]`$stCsCrash.curveShaper['highFreqFinal']
    CrashHighDone  = [bool]`$stCsCrash.curveShaper['highBandDone']
    CrashCoreCo    = [int]`$stCsCrash.cores['0']['finalRecommendedCo']
    CrashCoreHits  = [int]`$stCsCrash.cores['0']['hardCrashes']
    P6HighAfter    = [int]`$stP6Cs.curveShaper['highFreqFinal']
    P6MaxAfter     = [int]`$stP6Cs.curveShaper['maxFreqFinal']
    P6SpecAfter    = [string]`$stP6Cs.curveShaper['spec']
    P6CoreCoAfter  = [int]`$stP6Cs.cores['0']['finalRecommendedCo']
    P6FailedOffs   = @(`$stP6Cs.cores['0']['failedOffsets']).Count
}
"@
    $csRecRes = & ([scriptblock]::Create($csRecoveryScript)) $cfgStandard
    Assert-True ($csRecRes.CrashHighFinal -eq -6 -and $csRecRes.CrashHighDone -and $csRecRes.CrashCoreCo -eq -28 -and $csRecRes.CrashCoreHits -eq 0) `
        "CurveShaper-* crash recovery locks High band safely to -6 (+safetyBackoff) with zero penalty to per-core CO (-28) or hardCrashes (0)"
    Assert-True ($csRecRes.P6HighAfter -eq -3 -and $csRecRes.P6MaxAfter -eq 0 -and $csRecRes.P6SpecAfter -eq 'high:0,-3,-3' -and $csRecRes.P6CoreCoAfter -eq -28 -and $csRecRes.P6FailedOffs -eq 0) `
        "Phase 6 soak failure with Curve Shaper active backs off CS (-6/-3 -> -3/0) first without modifying per-core CO (-28) or failedOffsets"

    # 5. Standalone -VerifyRamImcOnly -Simulate: PASS + FAIL + CO/CS restore + state.json untouched!
    $ramDir = Join-Path $simV34Root 'ram_verify'
    New-Item -ItemType Directory -Force -Path (Join-Path $ramDir 'state') | Out-Null
    $stateSentinelPath = Join-Path $ramDir 'state\state.json'
    $stateSentinelText = '{"sentinel":"DO_NOT_TOUCH_STATE_JSON"}'
    Set-Content -Path $stateSentinelPath -Value $stateSentinelText -Encoding utf8NoBOM

    # 5a. PASS case with prior non-zero CO
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -VerifyRamImcOnly -RamVerifyMinutes 1 -Simulate `
        -SimInitialOffsets '-20,-15,-20,-15,-20,-15' -RuntimeRootOverride $ramDir *> $null
    $ramPassExit = $LASTEXITCODE
    $ramPassJsonPath = Join-Path $ramDir 'state\ram_imc_verify.json'
    $ramPassJson = Read-JsonShared -Path $ramPassJsonPath -AsHashtable
    $stateAfterPass = Get-Content -Path $stateSentinelPath -Raw
    Assert-True ($ramPassExit -eq 0 -and $null -ne $ramPassJson -and [bool]$ramPassJson.passed -and $ramPassJson.status -eq 'PASS' -and [bool]$ramPassJson.priorCoRestored -and [int]$ramPassJson.priorCoMap.'0' -eq -20 -and $stateAfterPass.Trim() -eq $stateSentinelText) `
        "-VerifyRamImcOnly -Simulate PASS exits 0, writes state\ram_imc_verify.json, restores prior CO (-20), and leaves state\state.json untouched"

    # 5b. FAIL case (-SimInjectBaselineFail) -> exits 2, records FAIL, still restores CO and preserves state.json
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -VerifyRamImcOnly -RamVerifyMinutes 1 -Simulate `
        -SimInjectBaselineFail -SimInitialOffsets '-20,-15,-20,-15,-20,-15' -RuntimeRootOverride $ramDir *> $null
    $ramFailExit = $LASTEXITCODE
    $ramFailJson = Read-JsonShared -Path $ramPassJsonPath -AsHashtable
    $stateAfterFail = Get-Content -Path $stateSentinelPath -Raw
    Assert-True ($ramFailExit -eq 2 -and $null -ne $ramFailJson -and (-not [bool]$ramFailJson.passed) -and [bool]$ramFailJson.priorCoRestored -and $stateAfterFail.Trim() -eq $stateSentinelText) `
        "-VerifyRamImcOnly -Simulate -SimInjectBaselineFail exits 2, records FAIL in ram_imc_verify.json, restores prior CO, and leaves state\state.json untouched"

    # 5c. In-process live-simulator CO + Zen 5 Curve Shaper restoration proof
    $ramVerifyAst = $orchAstV34.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-StandaloneRamImcVerification' }, $true)
    $fmtCsTiersAst = $orchAstV34.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-CurveShaperSpecFromTiers' }, $true)
    $ramInProcDir = Join-Path $simV34Root 'ram_inproc'
    $ramInProcCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $ramInProcDir
    Initialize-WorkingDirectories -Config $ramInProcCfg
    try {
        Initialize-SmuSimulation -ArchGeneration Zen5 -InitialOffsets @(-22, -18, -24, -16, -20, -14)
        $null = Set-SmuCurveShaper -Config $ramInProcCfg -Spec 'high:0,-6,-6;max:0,-3,-3'
        $inProcBlock = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$Simulate = `$true
`$SimInjectBaselineFail = `$false
function Get-SmuInfoWithRetry { param([int]`$MaxAttempts = 5, [int]`$DelaySec = 3) return (Get-SmuInfo -Config `$cfg) }
$($fmtCsTiersAst.Extent.Text)
$($ramVerifyAst.Extent.Text)
return (Invoke-StandaloneRamImcVerification -DurationMinutes 1)
"@
        $inProcExit = & ([scriptblock]::Create($inProcBlock)) $ramInProcCfg
        $coAfterRam = Get-SmuCo -Config $ramInProcCfg
        $csAfterRam = Get-SmuCurveShaper -Config $ramInProcCfg
        $hiAfter = @($csAfterRam.tiers | Where-Object { $_.tier -eq 'High' } | Select-Object -First 1)
        $mxAfter = @($csAfterRam.tiers | Where-Object { $_.tier -eq 'Max' } | Select-Object -First 1)
        Assert-True ($inProcExit -eq 0 -and [int]$coAfterRam.offsetsByLogical.'0' -eq -22 -and [int]$coAfterRam.offsetsByLogical.'5' -eq -14 -and $hiAfter.Count -eq 1 -and [int]$hiAfter[0].med -eq -6 -and $mxAfter.Count -eq 1 -and [int]$mxAfter[0].med -eq -3) `
            "Invoke-StandaloneRamImcVerification restores exact live SMU CO (-22..-14) and Zen 5 Curve Shaper (High=-6, Max=-3) in finally block"
    }
    finally {
        Disable-SmuSimulation
    }
}
finally {
    Remove-Item -Path $simV34Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10l. v3.1.0 One Chip Two Lenses Telemetry, Phase Temp UntilUtc & Quadratic V/F Parity
# ==============================================================================
Write-Host "`n=== 10l. v3.1.0 One Chip Two Lenses Telemetry, Phase Temp UntilUtc & Quadratic V/F Parity ===" -ForegroundColor Cyan

$simV310Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v310-$PID"
try {
    $v310Cfg = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $simV310Root
    Initialize-WorkingDirectories -Config $v310Cfg

    # 1. Build-AnonymousTelemetryPayload emits fusedFmaxMhz, single-core metrics, BclkOverride & SkipLocalCsv
    $v310State = [ordered]@{
        status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0
        startedUtc = '2026-12-16T08:00:00Z'; completedUtc = '2026-12-16T16:57:18Z'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; ccds = 1
            isX3d = $false; archGeneration = 'Zen4'; bclkMhz = 100.0; initialFmaxMhz = 4950
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'; biosVersion = '1203'
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; fmaxMhz = 4950 }
        cores = [ordered]@{
            '0' = [ordered]@{ logicalCore = 0; physicalSlot = 0; ccd = 0; cppcPerfRank = 208; discoveredFinalCo = -5; finalRecommendedCo = -5; hardCrashes = 0; softErrors = 0 }
            '1' = [ordered]@{ logicalCore = 1; physicalSlot = 1; ccd = 0; cppcPerfRank = 200; discoveredFinalCo = -10; finalRecommendedCo = -10; hardCrashes = 0; softErrors = 0 }
        }
        baseline = [ordered]@{
            allCoreBench    = [ordered]@{ totalScoreOpsPerSec = 32130.0; peakTempC = 72.0 }
            ycruncherSingle = [ordered]@{ computeTimeSec = 6.927; peakTempC = 64.0 }
            cinebenchSingle = [ordered]@{ avgScore = 1850.0 }
        }
        finalBench = [ordered]@{
            allCoreBench    = [ordered]@{ totalScoreOpsPerSec = 35726.5; peakTempC = 69.5 }
            ycruncherSingle = [ordered]@{ computeTimeSec = 4.923; peakTempC = 63.0 }
            cinebenchSingle = [ordered]@{ avgScore = 1988.0 }
        }
        soak = [ordered]@{ cleanSecondsElapsed = 10800 }
        crashHistory = @()
    }

    $pV310 = Build-AnonymousTelemetryPayload -Config $v310Cfg -State $v310State -BclkOverride 103.5 -SkipLocalCsv
    Assert-True (
        $pV310.appVersion -eq '3.4.0' -and
        $pV310.bclkMhz -eq 103.5 -and
        [int]$pV310.fusedFmaxMhz -eq 4950 -and
        [int]$pV310.truePeakFmaxMhz -eq 5123 -and
        [Math]::Abs([double]$pV310.baseYcSingleSec - 6.927) -lt 0.001 -and
        [Math]::Abs([double]$pV310.finalYcSingleSec - 4.923) -lt 0.001 -and
        [double]$pV310.ycSingleGainPct -gt 28.0 -and
        [Math]::Abs([double]$pV310.baseCbSingle - 1850.0) -lt 0.1 -and
        [Math]::Abs([double]$pV310.finalCbSingle - 1988.0) -lt 0.1 -and
        [double]$pV310.cbSingleGainPct -gt 7.0
    ) "v3.1.1 Build-AnonymousTelemetryPayload emits fusedFmaxMhz=4950, derived truePeakFmaxMhz=5123, 1T yC/CB scores, and respects -BclkOverride=103.5"

    # 1b. -BclkOverride differing from stale hw.bclkMhz must rescale stale hw.truePeakFmaxMhz instead of triggering false FMax guard
    $v310State['hardware']['truePeakFmaxMhz'] = 4950
    $pV311Override = Build-AnonymousTelemetryPayload -Config $v310Cfg -State $v310State -BclkOverride 104.0 -SkipLocalCsv
    Assert-True (
        $pV311Override.bclkMhz -eq 104.0 -and
        [int]$pV311Override.truePeakFmaxMhz -eq 5148
    ) "v3.1.1 Build-AnonymousTelemetryPayload rescales stale hw.truePeakFmaxMhz (4950 -> 5148) when -BclkOverride=104.0 overrides hw.bclkMhz=100.0"

    # 2. Get-PhaseTemperatureSummary reads rotated telemetry.csv.*.bak and honors UntilUtc upper bound
    $bakCsv = "$($v310Cfg.Paths.TelemetryCsv).20261216_170000.bak"
    $bakContent = "TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV`n" +
        "2026-12-16T09:00:00Z,Phase2_BinarySearch,BS-Core0,0,all:0,58.5,5123,5100,0.995,1.20`n" +
        "2026-12-16T10:00:00Z,Phase2_BinarySearch,BS-Core1,1,all:0,64.5,5123,5100,0.995,1.21`n" +
        "2026-12-16T19:00:00Z,Phase2_BinarySearch,BS-Later,0,all:0,89.9,5222,5200,0.995,1.25`n"
    [System.IO.File]::WriteAllText($bakCsv, $bakContent, [System.Text.UTF8Encoding]::new($false))
    $boundedTemps = Get-PhaseTemperatureSummary -Config $v310Cfg -SinceUtc '2026-12-16T08:00:00Z' -UntilUtc '2026-12-16T17:00:00Z'
    $p2Bounded = Get-Prop $boundedTemps 'Phase2_BinarySearch' $null
    Assert-True ($null -ne $p2Bounded -and [int]$p2Bounded.samples -eq 2 -and [double]$p2Bounded.peakTempC -eq 64.5) `
        "v3.1.0 Get-PhaseTemperatureSummary reads telemetry.csv.*.bak and excludes rows past UntilUtc (samples=$(Get-Prop $p2Bounded 'samples' 0), peak=$(Get-Prop $p2Bounded 'peakTempC' 0)C)"

    # 3. Sync-SavedProfilesToLeaderboard honors OptedOut cleanly and leaves state.json untouched
    $v310StateJson = $v310State | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($v310Cfg.Paths.StateFile, $v310StateJson, [System.Text.UTF8Encoding]::new($false))
    $hashBefore = (Get-FileHash -Path $v310Cfg.Paths.StateFile -Algorithm SHA256).Hash
    $syncOut = Sync-SavedProfilesToLeaderboard -Config $v310Cfg
    $hashAfter = (Get-FileHash -Path $v310Cfg.Paths.StateFile -Algorithm SHA256).Hash
    Assert-True ($syncOut.Reason -eq 'OptedOut' -and $syncOut.Submitted -eq 0 -and $hashBefore -eq $hashAfter) `
        "v3.1.0 Sync-SavedProfilesToLeaderboard refuses transmission when opted out and leaves state.json byte-identical"

    # 4. ReportGenerator.ps1 and Start-WebDashboard.ps1 use quadratic V/F basis (zero stale linear * 8.5 fallback)
    $repRaw310 = Get-Content -Path (Join-Path $repoRoot 'scripts\lib\ReportGenerator.ps1') -Raw
    $webRaw310 = Get-Content -Path (Join-Path $repoRoot 'scripts\Start-WebDashboard.ps1') -Raw
    Assert-True (($repRaw310 -notmatch '\*\s*8\.5') -and ($repRaw310 -match '0\.45') -and ($webRaw310 -notmatch '\*\s*8\.5') -and ($webRaw310 -match '0\.45')) `
        "ReportGenerator.ps1 and Start-WebDashboard.ps1 use exact quadratic V/F formula (zero stale * 8.5 fallback)"
}
finally {
    Remove-Item -Path $simV310Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
Write-Host "`n=== 10k. Mobile Hero Flex-Wrap Fix & Pre-Forensics CPU-Swap Boot Guard (v3.1.2) ===" -ForegroundColor Cyan

$simV312Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v312-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV312Root | Out-Null

    # 1. Start-WebDashboard.ps1 mobile hero CSS prevents narrow vertical text crush and stacks cleanly <= 640px
    $webRaw312 = Get-Content -Path (Join-Path $repoRoot 'scripts\Start-WebDashboard.ps1') -Raw
    Assert-True (
        ($webRaw312 -match '\.hero-title-wrap\s*\{[^}]*flex:\s*1\s+1\s+240px') -and
        ($webRaw312 -match '@media\s*\(max-width:\s*640px\)\s*\{[^}]*\.hero-top\s*\{[^}]*flex-direction:\s*column')
    ) "v3.1.2 Start-WebDashboard.ps1 gives .hero-title-wrap 240px flex-basis and stacks .hero-top vertically on <= 640px mobile viewports"

    # 2. Generated Invoke-BootProfileSafe.ps1 detects CPU swap BEFORE post-crash OS forensics and suppresses bogus post_crash_alert.json
    $bootAst312 = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'), [ref]$null, [ref]$null)
    $fnAst312 = $bootAst312.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-SafeBootWrapper' }, $true)
    $w312Marker  = Join-Path $simV312Root 'applied.marker'
    $w312Apply   = Join-Path $simV312Root 'Dummy-Apply.ps1'
    $w312Wrapper = Join-Path $simV312Root 'Invoke-BootProfileSafe.ps1'
    $w312Guard   = Join-Path $simV312Root 'boot_apply_guard.json'
    $w312Meta    = Join-Path $simV312Root 'boot_auto_apply.json'
    $w312Alert   = Join-Path $simV312Root 'post_crash_alert.json'
    $w312Log     = Join-Path $simV312Root 'boot_apply.log'
    $w312MockF   = Join-Path $simV312Root 'mock_forensics.json'
    $w312MockCpu = Join-Path $simV312Root 'mock_live_cpu.json'

    Set-Content -Path $w312Apply -Value "Set-Content -Path '$($w312Marker.Replace("'", "''"))' -Value 'APPLIED' -Encoding utf8NoBOM" -Encoding utf8NoBOM
    $genSb312 = [scriptblock]::Create($fnAst312.Extent.Text + "`nWrite-SafeBootWrapper -TargetWrapperPath `$args[0] -TargetApplyScript `$args[1] -TargetGuardPath `$args[2] -TargetLogPath `$args[3] -WindowMinutes 1 -TargetMetaPath `$args[4]")
    & $genSb312 $w312Wrapper $w312Apply $w312Guard $w312Log $w312Meta
    Set-Content -Path $w312Wrapper -Value ((Get-Content -Path $w312Wrapper -Raw) -replace '\$guardSec\s*=\s*60', '$guardSec = 0') -Encoding utf8NoBOM

    $tApplied312 = [DateTime]::UtcNow.AddHours(-2)
    $tBoot312    = [DateTime]::UtcNow.AddMinutes(-2)
    $tLog312     = $tBoot312.AddSeconds(10)
    Save-JsonAtomic -Path $w312Meta -Data ([ordered]@{
        installed = $true; status = 'ACTIVE'; cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'
        cpuid = '0x00A70F52'; physicalCores = 6; coMap = '0:-1,1:-4,2:-3,3:-5,4:-5,5:-3'
        userSafetyAddCo = 0; lastAppliedUtc = $tApplied312.ToString('O'); lastHandledCrashBootUtc = ''
    })
    Save-JsonAtomic -Path $w312MockCpu -Data ([ordered]@{
        cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16
    })
    Save-JsonAtomic -Path $w312MockF -Data ([ordered]@{
        wheaEvents   = @()
        systemEvents = @([ordered]@{ eventId = 41; provider = 'Microsoft-Windows-Kernel-Power'; timeUtc = $tLog312.ToString('O') })
    })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $w312Wrapper -SkipSystemTaskCheck -MockForensicsJsonPath $w312MockF -MockLiveCpuJsonPath $w312MockCpu -BootTimeUtcOverride ($tBoot312.ToString('O')) | Out-Null
    $swapExit312  = $LASTEXITCODE
    $swapGuard312 = Read-JsonShared -Path $w312Guard
    $swapMeta312  = Read-JsonShared -Path $w312Meta
    $swapAlertExists312 = Test-Path -Path $w312Alert
    Assert-True (
        $swapExit312 -eq 0 -and
        (-not (Test-Path -Path $w312Marker)) -and
        (-not $swapAlertExists312) -and
        $null -ne $swapGuard312 -and $swapGuard312.status -eq 'CPU_CHANGED' -and
        $null -ne $swapMeta312 -and $swapMeta312.status -eq 'DISABLED_CPU_CHANGED'
    ) "v3.1.2 Invoke-BootProfileSafe.ps1 detects CPU swap (8400F -> 9950X3D) BEFORE forensics and suppresses false post_crash_alert.json"
}
finally {
    Remove-Item -Path $simV312Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
Write-Host "`n=== 10l. Phase 5 Coupled Multi-Core Backoff, Killer-First Ordering & Unattributed Crash Counts (v3.1.3) ===" -ForegroundColor Cyan

$simV313Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v313-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV313Root | Out-Null

    # 1. Crash count accuracy: Build-RunHistoryEntry & Build-AnonymousTelemetryPayload count unattributed core=$null HARD_CRASH entries
    $v313TelemDir = Join-Path $simV313Root 'crash_counts'
    $v313Cfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $v313TelemDir
    Initialize-WorkingDirectories -Config $v313Cfg
    $ts313 = [DateTime]::UtcNow.ToString('O')
    $cores313 = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) {
        $cores313["$ci"] = [ordered]@{
            logicalCore = $ci; physicalSlot = ($ci % 8); ccd = $(if ($ci -lt 8) { 0 } else { 1 }); cppcPerfRank = 200
            roughLimit = -34; perfKnee = -34; deepIsolatedLimit = -34; combinedLimit = -32
            discoveredFinalCo = -30; userAdjustCo = 0; finalRecommendedCo = -30
            hardCrashes = $(if ($ci -eq 8) { 2 } else { 0 })
            softErrors  = $(if ($ci -eq 8 -or $ci -eq 9) { 1 } else { 0 })
        }
    }
    $stCounts313 = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Express'; safetyBufferCo = 2; userSafetyAddCo = 0
        bclkMhz = 100.0; simulated = $false; startedUtc = $ts313; updatedUtc = $ts313; completedUtc = $ts313
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16; logicalThreads = 32; ccds = 2
            isX3d = $true; archGeneration = 'Zen5'; coMin = -40; coMax = 5; bclkMhz = 100.0
            initialFmaxMhz = 5950; truePeakFmaxMhz = 5950; effectiveMaxTempC = 90.0
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950; scalar = 1 }
        soak = [ordered]@{ cleanSecondsElapsed = 252.0 }
        cores = $cores313
        crashHistory = @(
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase2_BinarySearch';       type = 'CALC_ERROR'; core = 8;     offset = -40;  reason = 'yC error' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase2_BinarySearch';       type = 'CALC_ERROR'; core = 9;     offset = -40;  reason = 'yC error' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase3_ClockStretchMap';    type = 'HARD_CRASH'; core = 8;     offset = -33;  reason = 'StretchMap-Core8-CO-33' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-1_3_5' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = 8;     offset = -31;  reason = 'Hard reboot/crash during Combined-Rotate-Core8' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-8_9' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-0_1' }
        )
    }
    $histEntry313 = Build-RunHistoryEntry -State $stCounts313
    $telemPay313  = Build-AnonymousTelemetryPayload -Config $v313Cfg -State $stCounts313 -SkipLocalCsv
    Assert-True (
        $null -ne $histEntry313 -and [int]$histEntry313.hardCrashes -eq 5 -and [int]$histEntry313.softErrors -eq 2 -and
        $null -ne $telemPay313  -and [int]$telemPay313.hardCrashes  -eq 5 -and [int]$telemPay313.softErrors  -eq 2
    ) "v3.1.3 Build-RunHistoryEntry & Build-AnonymousTelemetryPayload count all 5 HARD_CRASH (incl. 3 unattributed core=null) & 2 soft errors (hist=$($histEntry313.hardCrashes)/$($histEntry313.softErrors), telem=$($telemPay313.hardCrashes)/$($telemPay313.softErrors))"

    # 2. AST-extracted 16-core Record-FailureAndBackoff: full subset backoff + 2nd crash escalating + coupled shared-rail relief + killer-first ordering
    $orchAst313 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $recFailAst313 = $orchAst313.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst313 = $orchAst313.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $p5CoupledScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($addFailAst313.Extent.Text)
$($recFailAst313.Extent.Text)

`$cDict16 = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) {
    `$initC = if (`$i -eq 15) { -27 } elseif (`$i -eq 8) { -35 } elseif (`$i -eq 9) { -35 } else { -40 }
    `$cDict16["`$i"] = @{ combinedCandidate = `$initC; failedOffsets = @(); hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0 }
}
`$st16 = @{
    hardware = @{ coMax = 5; physicalCores = 16 }; crashHistory = @()
    combined = [ordered]@{ stageIdx = 2; rotateCoreIdx = 0; rotateStartCore = 0; rounds = 0; done = `$false; hardCrashes = 0; consecutiveHardCrashes = 0; stageOrder = @(0,1,2,3,4); lastFailedStageIdx = -1; priorityPartialKey = ''; multiCrashReliefApplied = `$false }
    cores = `$cDict16
}

# Crash 1: unattributed Combined-Partial-1_3_5 -> ALL 3 cores (1,3,5) back off +2 (-40 -> -38), stageOrder[0]=2, priorityPartialKey='1_3_5'
Record-FailureAndBackoff -State `$st16 -Phase 'Phase5_CombinedValidation' -Reason 'Hard reboot/crash during Combined-Partial-1_3_5' -ErrorType 'HARD_CRASH' -AttributedCore -1 -FailedStageIdx 2 -TestName 'Combined-Partial-1_3_5' -CandidateCores @(1,3,5)
`$after1 = [PSCustomObject]@{
    C0 = [int]`$st16.cores['0'].combinedCandidate; C1 = [int]`$st16.cores['1'].combinedCandidate
    C3 = [int]`$st16.cores['3'].combinedCandidate; C5 = [int]`$st16.cores['5'].combinedCandidate
    C15 = [int]`$st16.cores['15'].combinedCandidate
    Ord0 = [int]@(`$st16.combined['stageOrder'])[0]; PrioKey = [string]`$st16.combined['priorityPartialKey']
    Consec = [int]`$st16.combined['consecutiveHardCrashes']
}

# Crash 2: unattributed Combined-Partial-8_9 -> primary (8,9) back off +4 (-35 -> -31), AND coupled relief (+2) lifts ALL other aggressive cores (-40 -> -38, -38 -> -36), while mild Core 15 (-27) stays untouched!
Record-FailureAndBackoff -State `$st16 -Phase 'Phase5_CombinedValidation' -Reason 'Hard reboot/crash during Combined-Partial-8_9' -ErrorType 'HARD_CRASH' -AttributedCore -1 -FailedStageIdx 2 -TestName 'Combined-Partial-8_9' -CandidateCores @(8,9)
`$after2 = [PSCustomObject]@{
    C0 = [int]`$st16.cores['0'].combinedCandidate; C1 = [int]`$st16.cores['1'].combinedCandidate
    C5 = [int]`$st16.cores['5'].combinedCandidate; C8 = [int]`$st16.cores['8'].combinedCandidate
    C9 = [int]`$st16.cores['9'].combinedCandidate; C10 = [int]`$st16.cores['10'].combinedCandidate
    C15 = [int]`$st16.cores['15'].combinedCandidate
    Ord0 = [int]@(`$st16.combined['stageOrder'])[0]; PrioKey = [string]`$st16.combined['priorityPartialKey']
    Consec = [int]`$st16.combined['consecutiveHardCrashes']
}
return [PSCustomObject]@{ After1 = `$after1; After2 = `$after2 }
"@
    $p5CoupledRes = & ([scriptblock]::Create($p5CoupledScript)) $v313Cfg
    $a1 = $p5CoupledRes.After1
    $a2 = $p5CoupledRes.After2
    Assert-True (
        $a1.C1 -eq -38 -and $a1.C3 -eq -38 -and $a1.C5 -eq -38 -and $a1.C0 -eq -40 -and $a1.C15 -eq -27 -and
        $a1.Ord0 -eq 2 -and $a1.PrioKey -eq '1_3_5' -and $a1.Consec -eq 1
    ) "v3.1.3 Phase 5 Crash #1 backs off all 3 cores in Combined-Partial-1_3_5 (-40->-38) and sets killer-first stageOrder[0]=2, prio='1_3_5'"
    Assert-True (
        $a2.C8 -eq -31 -and $a2.C9 -eq -31 -and $a2.C0 -eq -38 -and $a2.C10 -eq -38 -and $a2.C1 -eq -36 -and $a2.C5 -eq -36 -and $a2.C15 -eq -27 -and
        $a2.Ord0 -eq 2 -and $a2.PrioKey -eq '8_9' -and $a2.Consec -eq 2
    ) "v3.1.3 Phase 5 Crash #2 escalates primary (8,9: -35->-31) + applies coupled +2 shared-rail relief across aggressive band (C0/C10:-40->-38, C1/C5:-38->-36) while preserving mild C15 (-27)"

    # 3. End-to-end -Simulate -Resume retroactive multi-crash relief from pre-v3.1.3 PAUSED Phase 5 state (4 prior Phase 5 HARD_CRASHes ending with Combined-Partial-0_1)
    $retroDir = Join-Path $simV313Root 'retro_relief'
    $retroCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $retroDir
    Initialize-WorkingDirectories -Config $retroCfg
    $retroCos = @(-38, -36, -40, -38, -40, -27)
    $retroCores = [ordered]@{}
    $retroApic = [ordered]@{}
    for ($ci = 0; $ci -lt 6; $ci++) {
        $retroApic["$($ci * 2)"] = $ci; $retroApic["$($ci * 2 + 1)"] = $ci
        $retroCores["$ci"] = [ordered]@{
            logicalCore = $ci; physicalSlot = $ci; ccd = 0; ccx = 0; apicIds = @(($ci * 2), ($ci * 2 + 1)); cppcPerfRank = 200
            initialCoOffset = 0; bsFailBound = -41; bsPassBound = $retroCos[$ci]; bsSeedOffset = $null; bsInitialized = $true
            bsZeroVerified = $true; bsPassVerified = $true; bsFailWasHard = $false; bsDone = $true; roughLimit = $retroCos[$ci]
            perfCurveDone = $true; perfCurve = @(); perfKnee = $retroCos[$ci]
            deepCandidate = $retroCos[$ci]; deepStageIdx = 5; lastFailedStageIdx = -1; stageOrder = @(0,1,2,3,4)
            completedStageNames = @(); fastScreenPassedForCo = $retroCos[$ci]; canaryPassedForCo = $retroCos[$ci]
            deepDone = $true; deepIsolatedLimit = $retroCos[$ci]
            combinedCandidate = $retroCos[$ci]; combinedLimit = $null
            discoveredFinalCo = $null; userAdjustCo = 0; finalRecommendedCo = $null
            hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0; failedOffsets = @()
        }
    }
    $retroState = [ordered]@{
        schemaVersion = 2; status = 'PAUSED'; pauseReason = 'USER_LOGGED_IN'; profileName = 'Express'; currentPhase = 'Phase5_CombinedValidation'
        simulated = $true; bclkMhz = 100.0; safetyBufferCo = 2; userSafetyAddCo = 0
        startedUtc = $ts313; attemptStartedUtc = $ts313; updatedUtc = $ts313
        abortReason = ''; abortCategory = ''; activeTest = $null; includeCinebench = $false
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; threadsPerCore = 2
            ccds = 1; isX3d = $false; archGeneration = 'Zen4'; codeName = 'Phoenix'; smuType = 'TYPE_APU2'; coMin = -40; coMax = 5; bclkMhz = 100.0
            initialFmaxMhz = 4950; truePeakFmaxMhz = 4950; effectiveMaxTempC = 92.0; apicToCoreMap = $retroApic
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E'
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 4950; scalar = 1 }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 35811.0; peakTempC = 70.75 } }
        combined = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 4; done = $false }
        soak = [ordered]@{ cleanSecondsElapsed = 0.0; cycleIdx = 0; adjustments = 0; done = $false }
        siliconVfSeed = [ordered]@{ enabled = $false; ignoredByUser = $false }
        cores = $retroCores
        crashHistory = @(
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-1_3_5' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = 5;     offset = -29;  reason = 'Hard reboot/crash during Combined-Rotate-Core5' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-2_4' }
            [ordered]@{ timestampUtc = $ts313; phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = $null; reason = 'Hard reboot/crash during Combined-Partial-0_1' }
        )
    }
    Save-JsonAtomic -Path $retroCfg.Paths.StateFile -Data $retroState
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Resume -Simulate -SkipBootGrace -RuntimeRootOverride $retroDir *> $null
    $retroExit = $LASTEXITCODE
    $retroFinalSt = Read-JsonShared -Path $retroCfg.Paths.StateFile -AsHashtable
    $retroEvents  = @(Get-Content -Path $retroCfg.Paths.EventsLog | ForEach-Object { $_ | ConvertFrom-Json })
    $reliefEv = @($retroEvents | Where-Object { $_.eventType -eq 'COMBINED_MULTICRASH_RELIEF' } | Select-Object -First 1)
    $firstCombEv = @($retroEvents | Where-Object { $_.phase -eq 'Phase5_CombinedValidation' -and $_.eventType -in @('COMBINED_STAGE','COMBINED_PARTIAL','COMBINED_ROTATE','COMBINED_CLIFF_DROP') } | Select-Object -First 1)
    Assert-True (
        $retroExit -eq 0 -and
        $retroFinalSt.status -eq 'COMPLETED' -and
        $reliefEv.Count -eq 1 -and
        $reliefEv[0].message -match '0:-32,1:-32,2:-32,3:-32,4:-32,5:-27' -and
        $firstCombEv.Count -eq 1 -and
        $firstCombEv[0].eventType -eq 'COMBINED_PARTIAL' -and
        $firstCombEv[0].message -match '2 cores: 0,1'
    ) "v3.1.3 Retroactive multi-crash relief on resumed PAUSED Phase 5 state lifted stranded -40/-38/-36 cores to -32 (leaving C5 at -27), ran killer Combined-Partial (0,1) FIRST, and completed cleanly (exit=$retroExit)"
}
finally {
    Remove-Item -Path $simV313Root -Recurse -Force -ErrorAction SilentlyContinue
}

# ==============================================================================
# 10m. Shift-Left Headless Browser Mobile & Desktop UI Layout Audit
# ==============================================================================
Write-Host "`n=== 10m. Shift-Left Headless Browser Mobile & Desktop UI Layout Audit ===" -ForegroundColor Cyan
$uiAuditScript = Join-Path $repoRoot 'tests\Invoke-WebUiAudit.mjs'
Assert-True (Test-Path -Path $uiAuditScript) "Shift-left headless UI audit script exists at tests\Invoke-WebUiAudit.mjs"

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($null -ne $nodeCmd -and (Test-Path -Path $uiAuditScript)) {
    $simUiReportRoot = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-ui-audit-$PID"
    try {
        $uiRepCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $simUiReportRoot
        $tsUi = [DateTime]::UtcNow.ToString('O')
        $uiCores = [ordered]@{}
        for ($ci = 0; $ci -lt 16; $ci++) {
            $isCcd0 = ($ci -lt 8)
            $fv = if ($isCcd0) { -36 } else { -25 }
            $uiCores["$ci"] = [ordered]@{
                logicalCore = $ci; ccd = $(if ($isCcd0) { 0 } else { 1 }); physicalSlot = ($ci % 8); cppcPerfRank = (170 + $ci * 3)
                roughLimit = ($fv - 4); perfKnee = ($fv - 4); deepIsolatedLimit = ($fv - 2); combinedLimit = ($fv - 2)
                discoveredFinalCo = $fv; finalRecommendedCo = $fv; userAdjustCo = 0; hardCrashes = $(if ($ci -eq 0) { 1 } else { 0 }); softErrors = 0
                perfCurve = @(@{ co = 0; scoreOpsPerSec = 2400; stretchRatio = 0.998 }, @{ co = $fv; scoreOpsPerSec = 2520; stretchRatio = 0.992 })
            }
        }
        $uiHist = @(
            [ordered]@{
                completedUtc = $tsUi; cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; profileName = 'Overnight'; upgradedFromProfile = 'Standard'
                soakHours = 3.0; avgFinalCo = -26.5
                coMap = '0:-38,1:-38,2:-38,3:-38,4:-38,5:-38,6:-38,7:-38,8:-29,9:-27,10:-25,11:-29,12:-28,13:-26,14:-27,15:-25'
                siliconTier = 'eCLK Overclock (104.0 MHz)'; siliconTopPercent = 3; allCoreOpsPerSec = 35932; yc250mSec = 6.35; hardCrashes = 5; softErrors = 9
            }
        )
        Save-JsonAtomic -Path (Join-Path $uiRepCfg.Paths.StateDir 'run_history.json') -Data $uiHist
        $uiState = [ordered]@{
            schemaVersion = 2; status = 'COMPLETED'; profileName = 'Express'; currentPhase = 'Phase7_FinalBenchmarkAndReport'
            simulated = $true; bclkMhz = 100.0; safetyBufferCo = 2; userSafetyAddCo = 0
            startedUtc = $tsUi; completedUtc = $tsUi; updatedUtc = $tsUi
            hardware = [ordered]@{
                cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16; logicalThreads = 32; ccds = 2
                isX3d = $true; archGeneration = 'Zen5'; codeName = 'Granite Ridge'; coMin = -40; coMax = 5; bclkMhz = 100.0
                effectiveMaxTempC = 90.0; mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'; biosVersion = '2604'
            }
            pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null }
            baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 34210 }; ycruncherMulti = [ordered]@{ computeTimeSec = 6.52 } }
            finalBench = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 36180 }; ycruncherMulti = [ordered]@{ computeTimeSec = 6.21 } }
            soak = [ordered]@{ cleanSecondsElapsed = 1800 }
            cores = $uiCores
            crashHistory = @()
        }
        $repArts = Export-FinalArtifacts -Config $uiRepCfg -State $uiState
        # Also verify empty biosVersion never emits an empty "BIOS " pill in static dashboard.html
        $uiStateNoBios = [ordered]@{}
        foreach ($k in $uiState.Keys) { $uiStateNoBios[$k] = $uiState[$k] }
        $uiStateNoBios['hardware'] = [ordered]@{}
        foreach ($hk in $uiState['hardware'].Keys) { $uiStateNoBios['hardware'][$hk] = $uiState['hardware'][$hk] }
        $uiStateNoBios['hardware']['biosVersion'] = ''
        $noBiosRoot = Join-Path $simUiReportRoot 'no_bios'
        $noBiosCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $noBiosRoot
        $noBiosArts = Export-FinalArtifacts -Config $noBiosCfg -State $uiStateNoBios
        $noBiosHtml = Get-Content -Path $noBiosArts.HtmlDashboard -Raw
        Assert-True ($noBiosHtml -notmatch '<span class="hw-tag">BIOS\s*</span>' -and $noBiosHtml -match '16C/32T' -and $noBiosHtml -match '2 CCD') `
            "ReportGenerator.ps1 omits empty BIOS tag when biosVersion is blank and renders structured CPU spec tags"
        $uiAuditArgs = @($uiAuditScript, '--require-browser', '--static-report', $repArts.HtmlDashboard)
        if (Test-Path -Path $ssrBiosDumpPath) {
            $uiAuditArgs += @('--ssr-bios', $ssrBiosDumpPath)
        }
        $uiAuditOut = & $nodeCmd.Source @uiAuditArgs 2>&1 | Out-String
        $uiAuditExit = $LASTEXITCODE
        Assert-True ($uiAuditExit -eq 0 -and $uiAuditOut -match '0 failed') `
            "Headless Edge/Chrome UI audit passed across mobile (360/390/412), LAN mobile, desktop (1280), extreme stress, SSR BIOS, sync transitions, and static report (exit=$uiAuditExit)"
        if ($uiAuditExit -ne 0) {
            Write-Host $uiAuditOut -ForegroundColor Yellow
        }
    }
    finally {
        Remove-Item -Path $simUiReportRoot -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $ssrBiosDumpPath -Force -ErrorAction SilentlyContinue
    }
}
else {
    Write-Host "  [SKIP] node.exe not found; skipping headless Web UI audit." -ForegroundColor Gray
}

# ==============================================================================
# 10n. v3.2.0 Finish-Line Order, Phase 5 Safe-Side Ramp, Curve Shaper Cap, 12C+ Express Seed & UV1 Transfer Codec
# ==============================================================================
Write-Host "`n=== 10n. v3.2.0 Finish-Line Durability, Phase 5 Safe-Side Ramp, Curve Shaper Cap & UV1 Transfer Codec ===" -ForegroundColor Cyan

$simV320Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v320-$PID"
try {
    New-Item -ItemType Directory -Force -Path $simV320Root | Out-Null
    $orchAst320 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)

    # (a) Phase 7 Finish-Line Order-of-Operations: local artifacts + run_history.json + resume task disable happen BEFORE telemetry!
    $p7Ast320 = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Phase7FinalReport' }, $true)
    $p7OfflineDir = Join-Path $simV320Root 'p7_offline'
    $p7OfflineCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $p7OfflineDir
    Initialize-WorkingDirectories -Config $p7OfflineCfg
    $p7OnlineDir = Join-Path $simV320Root 'p7_online'
    $p7OnlineCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $p7OnlineDir
    Initialize-WorkingDirectories -Config $p7OnlineCfg

    $mkP7State320 = {
        $c16 = [ordered]@{}
        for ($i = 0; $i -lt 16; $i++) {
            $coV = if ($i -lt 8) { -30 } else { -27 }
            $c16["$i"] = [ordered]@{
                logicalCore = $i; physicalSlot = ($i % 8); ccd = $(if ($i -lt 8) { 0 } else { 1 }); cppcPerfRank = (200 - $i * 2)
                roughLimit = ($coV - 4); perfKnee = ($coV - 4); deepIsolatedLimit = ($coV - 2); combinedLimit = ($coV - 2)
                discoveredFinalCo = $coV; userAdjustCo = 0; finalRecommendedCo = $coV; hardCrashes = 0; softErrors = 0
            }
        }
        $tsNow = [DateTime]::UtcNow.ToString('O')
        return [ordered]@{
            schemaVersion = 2; status = 'RUNNING'; profileName = 'Express'; currentPhase = 'Phase7_FinalBenchmarkAndReport'
            simulated = $false; bclkMhz = 100.0; safetyBufferCo = 2; userSafetyAddCo = 0
            startedUtc = $tsNow; attemptStartedUtc = $tsNow; updatedUtc = $tsNow
            hardware = [ordered]@{
                cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16; logicalThreads = 32; threadsPerCore = 2
                ccds = 2; isX3d = $true; archGeneration = 'Zen5'; codeName = 'GraniteRidge'; coMin = -40; coMax = 5; bclkMhz = 100.0
                initialFmaxMhz = 5950; truePeakFmaxMhz = 5950; effectiveMaxTempC = 90.0
                mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'; biosVersion = '2604'
            }
            pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950; scalar = 1 }
            baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 68200.0; peakTempC = 76.0 }; ycruncherMulti = [ordered]@{ computeTimeSec = 3.85; peakTempC = 78.0 } }
            soak = [ordered]@{ cleanSecondsElapsed = 300.0; done = $true }
            cores = $c16
            crashHistory = @()
        }
    }

    $p7OrderScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$st = `$args[1]
`$telemMode = `$args[2]
`$Simulate = `$false
`$script:DisabledTasks = [System.Collections.Generic.List[string]]::new()
`$script:BootResumedBeforeTelem = `$false
`$script:BootResumedFlag = `$false
`$script:PreTelemCheck = `$null

function Update-RunProgress { param(`$State, [string]`$ActiveStageLabel = '') `$State['progress'] = [ordered]@{ activeStageLabel = `$ActiveStageLabel; percentComplete = 100.0 } }
function Save-State { param(`$State) `$State['updatedUtc'] = [DateTime]::UtcNow.ToString('O'); Save-JsonAtomic -Path `$cfg.Paths.StateFile -Data `$State }
function Test-StopRequested { return `$false }
function Get-Session0DesktopYieldDecision { return [PSCustomObject]@{ ShouldYield = `$false; WaitForLogonBurst = `$false; Reason = '' } }
function Apply-ActivePboEnvelope { param(`$State) }
function Apply-ActiveCurveShaper { param(`$State) }
function Get-FmaxHandoffConfig { param(`$State = `$null) return [PSCustomObject]@{ Enabled = `$false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = `$false; ArchGeneration = 'Zen5' } }
function Release-FmaxHandoffClampSafe { param(`$State = `$null) }
function Disable-TuningInterferenceGuard { param([string]`$Phase = '', [string]`$Reason = '') }
function Get-CombinedOffsetMap { param(`$State, [switch]`$UseFinal) `$m = @{}; foreach (`$k in `$State.cores.Keys) { `$m[`$k] = [int]`$State.cores[`$k]['finalRecommendedCo'] }; return `$m }
function Format-CoMapString { param(`$Map) return ((`$Map.Keys | Sort-Object { [int]`$_ } | ForEach-Object { "`${_}:`$(`$Map[`$_])" }) -join ',') }
function Set-SmuCoMap { param(`$Config, `$OffsetMap, [int]`$ClampFmaxMhz = 0, [int]`$RestoreFmaxMhz = 0, [switch]`$KeepClamped) return @{ ok = `$true } }
function Get-EffectiveIncludeCinebench { param(`$State) return `$false }
function Invoke-VerificationBenchmarkSuite { param(`$State, `$CbRepeats, `$MicroBenchSec, `$AllCoreBenchSec, `$EnableCinebench, `$Label) return [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 71450.0; peakTempC = 74.5 }; ycruncherMulti = [ordered]@{ computeTimeSec = 3.62; peakTempC = 76.2 } } }
function Get-ScheduledTask { param([string]`$TaskName, `$ErrorAction) if (`$TaskName -eq 'Undervolty-Resume') { return [PSCustomObject]@{ TaskName = `$TaskName; State = 'Ready' } }; return `$null }
function Disable-ScheduledTask { param([string]`$TaskName, `$ErrorAction) `$script:DisabledTasks.Add(`$TaskName) }
function Resume-BootProfileTaskAfterRun { param(`$State) `$script:BootResumedFlag = `$true }
function Repair-UndervoltyUiTaskOnCompletion { param([string]`$Phase = '') }
function Ensure-BackgroundWebDashboard { param([int]`$Port = 8484) }
function Open-CompletedResultsInBrowser { param(`$Config, `$State, [int]`$Port = 8484) return `$false }
function Get-TelemetryConsent { param(`$Config) return [PSCustomObject]@{ HasDecision = `$true; OptedIn = `$true } }
function Send-UndervoltyTelemetry {
    param(`$Config, `$State)
    `$applyP = Join-Path `$Config.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
    `$mdP    = Join-Path `$Config.Paths.ReportsDir 'FINAL_REPORT.md'
    `$htmlP  = Join-Path `$Config.Paths.ReportsDir 'dashboard.html'
    `$histP  = Join-Path `$Config.Paths.StateDir 'run_history.json'
    `$script:BootResumedBeforeTelem = `$script:BootResumedFlag
    `$script:PreTelemCheck = [PSCustomObject]@{
        ApplyExists      = (Test-Path -Path `$applyP)
        MdExists         = (Test-Path -Path `$mdP)
        HtmlExists       = (Test-Path -Path `$htmlP)
        HistExists       = (Test-Path -Path `$histP)
        ResumeDisarmed   = (`$script:DisabledTasks -contains 'Undervolty-Resume')
        BootTaskResumed  = `$script:BootResumedBeforeTelem
    }
    if (`$telemMode -eq 'throw') {
        throw 'Simulated network timeout during telemetry POST'
    }
    `$sl = [ordered]@{ tier = 'Gold Silicon'; topPercent = 8; percentile = 92; yourAvgCo = -28.5; cohortMeanCo = -21.0; cohortTop10Co = -27.5; cohortLabel = 'Ryzen 9 9950X3D'; liveSampleCount = 42 }
    `$State['siliconLottery'] = `$sl
    Save-JsonAtomic -Path `$Config.Paths.StateFile -Data `$State
    return [PSCustomObject]@{ Ok = `$true; Sent = `$true; SiliconLottery = `$sl }
}
$($p7Ast320.Extent.Text)
Invoke-Phase7FinalReport -State `$st
return `$script:PreTelemCheck
"@

    $stP7Off = & $mkP7State320
    $preOff = & ([scriptblock]::Create($p7OrderScript)) $p7OfflineCfg $stP7Off 'throw'
    $histOff = Read-JsonShared -Path (Join-Path $p7OfflineCfg.Paths.StateDir 'run_history.json')
    Assert-True (
        $null -ne $preOff -and $preOff.ApplyExists -and $preOff.MdExists -and $preOff.HtmlExists -and $preOff.HistExists -and
        $preOff.ResumeDisarmed -and $preOff.BootTaskResumed -and @($histOff).Count -eq 1
    ) "v3.2.0 Phase 7 writes Apply-FinalOverclock.ps1, FINAL_REPORT.md, dashboard.html, and run_history.json & disables Undervolty-Resume BEFORE Send-UndervoltyTelemetry (survives offline failure)"

    $stP7On = & $mkP7State320
    $preOn = & ([scriptblock]::Create($p7OrderScript)) $p7OnlineCfg $stP7On 'ok'
    $histOn = @(Read-JsonShared -Path (Join-Path $p7OnlineCfg.Paths.StateDir 'run_history.json'))
    $mdOn = Get-Content -Path (Join-Path $p7OnlineCfg.Paths.ReportsDir 'FINAL_REPORT.md') -Raw
    $htmlOn = Get-Content -Path (Join-Path $p7OnlineCfg.Paths.ReportsDir 'dashboard.html') -Raw
    $histArchiveDirs = @(Get-ChildItem -Path (Join-Path $p7OnlineCfg.Paths.ReportsDir 'history') -Directory -ErrorAction SilentlyContinue)
    Assert-True (
        $preOn.ApplyExists -and $histOn.Count -eq 1 -and $histOn[0].siliconTier -eq 'Gold Silicon' -and [int]$histOn[0].siliconTopPercent -eq 8 -and
        $mdOn -match 'Gold Silicon' -and $htmlOn -match 'Gold Silicon' -and $histArchiveDirs.Count -eq 1
    ) "v3.2.0 Phase 7 idempotently refreshes FINAL_REPORT.md, dashboard.html, and run_history.json with Silicon Lottery badge without duplicating history entries (entries=$($histOn.Count), dirs=$($histArchiveDirs.Count))"

    # (b) Phase 5 Safe-Side Progressive All-Core Ramp (-Simulate -SimInjectRampSoftFailPct 70) + Ramp Crash Recovery
    $rampDir = Join-Path $simV320Root 'p5_ramp_soft70'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Express -Fresh -Simulate `
        -SimDualCcd -SimArchGeneration Zen5 -SimInjectRampSoftFailPct 70 -RuntimeRootOverride $rampDir *> $null
    $rampExit = $LASTEXITCODE
    $rampState = Read-JsonShared -Path (Join-Path $rampDir 'state\state.json') -AsHashtable
    $rampEvents = @(Get-Content -Path (Join-Path $rampDir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $rampPass55 = @($rampEvents | Where-Object { $_.eventType -eq 'COMBINED_RAMP_PASS' -and $_.message -match '55%' }).Count -eq 1
    $rampSoft70 = @($rampEvents | Where-Object { $_.eventType -eq 'COMBINED_RAMP_SOFT_CEILING' -and $_.message -match '70%' }).Count -eq 1
    $rampHardCrashes = @(@($rampState['crashHistory']) | Where-Object { $null -ne $_ -and ([string](Get-Prop $_ 'phase' '')) -eq 'Phase5_CombinedValidation' -and ([string](Get-Prop $_ 'type' '')) -ieq 'HARD_CRASH' }).Count
    # Core 2 on Dual-CCD sim enters Phase 5 at deepIsolatedLimit=-30 -> 55% rung = Truncate(-30*0.55) = -16; 70% soft-fails -> clamped to -16!
    $c2CombLim = [int]$rampState.cores.'2'.combinedLimit
    Assert-True (
        $rampExit -eq 0 -and $rampState.status -eq 'COMPLETED' -and [bool]$rampState.combined.rampDone -and
        $rampPass55 -and $rampSoft70 -and $rampHardCrashes -eq 0 -and $c2CombLim -eq -16
    ) "v3.2.0 Phase 5 Safe-Side Progressive Ramp (-SimInjectRampSoftFailPct 70) passes 55%, catches 70% soft failure with 0 hard crashes, clamps combinedCandidate to 55% clean map (C2=-16), and completes"

    # Ramp Hard-Crash Recovery (AST-extracted Record-FailureAndBackoff on Combined-Ramp-70pct lifts rampLastCleanMap +2 toward 0 and marks rampDone=true)
    $recFailAst320 = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst320 = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $rampCrashScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$script:Events = [System.Collections.Generic.List[string]]::new()
function Get-Prop { param(`$Obj, [string]`$Name, `$Default = `$null) if (`$null -eq `$Obj) { return `$Default }; if (`$Obj -is [System.Collections.IDictionary] -and `$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }; `$p = `$Obj.PSObject.Properties[`$Name]; if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }; return `$Default }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) `$script:Events.Add(`$EventType) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($addFailAst320.Extent.Text)
$($recFailAst320.Extent.Text)

`$cores16 = [ordered]@{}
`$cleanMap55 = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) {
    `$cores16["`$i"] = @{ combinedCandidate = -40; failedOffsets = @(); hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0 }
    `$cleanMap55["`$i"] = -22
}
`$stRampCrash = @{
    hardware = @{ coMax = 5; physicalCores = 16 }; crashHistory = @()
    combined = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = `$false; rampDone = `$false; rampCurrentPct = 70; rampLastCleanPct = 55; rampLastCleanMap = `$cleanMap55; hardCrashes = 0; consecutiveHardCrashes = 0 }
    cores = `$cores16
}
Record-FailureAndBackoff -State `$stRampCrash -Phase 'Phase5_CombinedValidation' -Reason 'Hard reboot during Combined-Ramp-70pct' -ErrorType 'HARD_CRASH' -AttributedCore -1 -TestName 'Combined-Ramp-70pct'
return [PSCustomObject]@{
    RampDone = [bool]`$stRampCrash.combined['rampDone']
    Core0    = [int]`$stRampCrash.cores['0']['combinedCandidate']
    Core15   = [int]`$stRampCrash.cores['15']['combinedCandidate']
    Events   = (`$script:Events -join ',')
}
"@
    $rcRes = & ([scriptblock]::Create($rampCrashScript)) $cfgStandard
    Assert-True ($rcRes.RampDone -and $rcRes.Core0 -eq -20 -and $rcRes.Core15 -eq -20 -and $rcRes.Events -match 'COMBINED_RAMP_CRASH_RECOVERY') `
        "v3.2.0 Combined-Ramp-* reboot crash recovery clamps 16 cores from -40 to rampLastCleanMap (-22) + 2 = -20 in 1 step and marks rampDone=true"

    # (c) Zen 5 Curve Shaper Crash-Ceiling Cap (-27 final CO with -31 Phase 5 crash floor) & 6s Synchronized Idle Cliff-Drop Gate
    $csPassAst320 = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Zen5CurveShaperPass' }, $true)
    $fmtCsAst320  = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-CurveShaperSpec' }, $true)
    $csCapScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$csTestMode = `$args[1]
`$Simulate = `$true
`$script:CsEvents = [System.Collections.Generic.List[object]]::new()
`$script:SyncCliffCalls = 0

function Update-RunProgress { param(`$State, [string]`$ActiveStageLabel = '') }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Begin-GuardedTest { param(`$State, `$Phase, `$TestName, `$TargetCore, `$CandidateOffset, `$OffsetMap, `$StageCanonicalIdx = -1) }
function End-GuardedTest { param(`$State) }
function Test-StopRequested { return `$false }
function Get-ApicToCoreMap { param(`$State) return @{} }
function Get-EffectiveMaxTempC { param(`$State) return 90.0 }
function Get-EffectiveSafetyBufferCo { param(`$State = `$null, `$HwInfo = `$null) return 2 }
function Get-FmaxHandoffConfig { param(`$State = `$null) return [PSCustomObject]@{ Enabled = `$false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = `$false; ArchGeneration = 'Zen5' } }
function New-FmaxSoftLandingHook { param(`$State) return `$null }
function Release-FmaxHandoffClampSafe { param(`$State = `$null) }
function Start-C0WarmHandoffScope { param(`$Config, [int[]]`$Cores = @(), [switch]`$AllCores, [int]`$MaxSec = 180) return `$null }
function Suspend-C0WarmHandoffScope { param(`$Scope) }
function Resume-C0WarmHandoffScope { param(`$Scope, [int]`$SettleMs = 20) }
function Stop-C0WarmHandoffScope { param(`$Scope) }
function Get-CombinedOffsetMap { param(`$State, [switch]`$UseFinal) `$m = @{}; foreach (`$k in `$State.cores.Keys) { `$m[`$k] = [int]`$State.cores[`$k]['finalRecommendedCo'] }; return `$m }
function Format-CoMapString { param(`$Map) return ((`$Map.Keys | Sort-Object { [int]`$_ } | ForEach-Object { "`${_}:`$(`$Map[`$_])" }) -join ',') }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level = 'INFO', `$Message = '', `$Data = `$null) `$script:CsEvents.Add([PSCustomObject]@{ EventType = `$EventType; Message = `$Message }) }
function Set-SmuCoMap { param(`$Config, `$OffsetMap, [int]`$ClampFmaxMhz = 0, [switch]`$KeepClamped) return @{ ok = `$true } }
function Reset-SmuCo { param(`$Config, [int]`$ClampFmaxMhz = 0, [int]`$RestoreFmaxMhz = 0) return @{ ok = `$true } }
function Set-SmuCurveShaper { param(`$Config, [string]`$Spec) return @{ ok = `$true } }
function Reset-SmuCurveShaper { param(`$Config) return @{ ok = `$true } }
function Invoke-YCruncherStress { param(`$Config, `$TargetCores, `$DurationSec, `$BinaryProfile, `$Tests, `$MemoryMB, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined, [switch]`$UseFmaxSoftLanding, `$BeforeProcessTerminate = `$null, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = '' } }
function Invoke-AllCoreMicroBench { param(`$Config, `$DurationSec, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Ok = `$true; TotalScoreOpsPerSec = 70000.0 } }
function Invoke-Prime95Stress { param(`$Config, `$TargetCores, `$DurationSec, `$Preset, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined, `$BeforeProcessTerminate = `$null, `$C0HandoffScope = `$null) `$stNow = if (`$CoMapStr -match 'max:0,-9') { 'CALC_ERROR' } else { 'PASS' }; return [PSCustomObject]@{ Passed = (`$stNow -eq 'PASS'); Status = `$stNow; Reason = 'sim' } }
function Invoke-PerCoreMicroBench { param(`$Config, `$Core, `$DurationSec, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Ok = `$true; StretchRatio = 0.992; ScoreOpsPerSec = 4500.0 } }
function Invoke-PulseStress {
    param(`$Config, [int]`$TargetCore, [int]`$DurationSec, [string]`$Mode = 'mixed', [switch]`$SyncDrop, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined)
    if (`$TargetCore -eq -1 -and `$Mode -eq 'cliff' -and `$SyncDrop -and `$DurationSec -eq 6) {
        `$script:SyncCliffCalls++
        if (`$csTestMode -eq 'cliff_catch' -and `$CoMapStr -match 'med:0,-12,-12') {
            return [PSCustomObject]@{ Passed = `$false; Status = 'WHEA_ERROR'; Reason = 'Med band sync cliff limit' }
        }
        if (`$csTestMode -eq 'cliff_catch' -and `$CoMapStr -match 'high:0,-9,-9') {
            return [PSCustomObject]@{ Passed = `$false; Status = 'WHEA_ERROR'; Reason = 'Idle C-state cliff transition WHEA' }
        }
    }
    return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = '' }
}
$($fmtCsAst320.Extent.Text)
$($csPassAst320.Extent.Text)

if (`$csTestMode -eq 'cap_9950x3d') {
    # 9950X3D with -27 final CO (+2 safetyBuffer) and observed -31 Phase 5 crash floor -> safeFloor = -31 + 2 + 1 = -28 -> High & Max CS cap = -1 (blocks BOTH High and Max -3/-6/-9!), while Med polishes safely down to absCap -40 (-13 cap -> -12 raw -> -9 final)
    `$cMap = [ordered]@{}
    for (`$i = 0; `$i -lt 16; `$i++) { `$cMap["`$i"] = @{ cppcPerfRank = (200 - `$i); deepIsolatedLimit = -35; combinedLimit = -29; finalRecommendedCo = -27; failedOffsets = @() } }
    `$st = @{
        safetyBufferCo = 2
        hardware = @{ archGeneration = 'Zen5'; physicalCores = 16; threadsPerCore = 2; ccds = 2; cpuName = 'AMD Ryzen 9 9950X3D'; isX3d = `$true; initialFmaxMhz = 5950 }
        combined = @{ rounds = 2; hardCrashes = 1; done = `$true }
        cores = `$cMap
        crashHistory = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = 8; offset = -31; reason = 'Hard reboot during Combined-Rotate-Core8' } )
    }
    Invoke-Zen5CurveShaperPass -State `$st
    return [PSCustomObject]@{ Cs = `$st['curveShaper']; Events = `$script:CsEvents; SyncCliffCalls = `$script:SyncCliffCalls }
}
else {
    # Zen 5 with ample headroom (-20 final CO, 0 failures) -> Med catches -12 (raw -9, final -6), High catches -9 on 6s sync cliff-drop (raw -6, final -3), Max catches -9 (raw -6, final -3)
    `$cMap = [ordered]@{}
    for (`$i = 0; `$i -lt 8; `$i++) { `$cMap["`$i"] = @{ cppcPerfRank = (200 - `$i); deepIsolatedLimit = -22; combinedLimit = -22; finalRecommendedCo = -20; failedOffsets = @() } }
    `$st = @{
        safetyBufferCo = 2
        hardware = @{ archGeneration = 'Zen5'; physicalCores = 8; threadsPerCore = 2; ccds = 1; cpuName = 'AMD Ryzen 7 9800X3D'; isX3d = `$true; initialFmaxMhz = 5250 }
        combined = @{ rounds = 0; hardCrashes = 0; done = `$true }
        cores = `$cMap
        crashHistory = @()
    }
    Invoke-Zen5CurveShaperPass -State `$st
    return [PSCustomObject]@{ Cs = `$st['curveShaper']; Events = `$script:CsEvents; SyncCliffCalls = `$script:SyncCliffCalls }
}
"@
    $csCap9950 = & ([scriptblock]::Create($csCapScript)) $cfgExpress 'cap_9950x3d'
    $hadCapEv9950 = @($csCap9950.Events | Where-Object { $_.EventType -eq 'CURVE_SHAPER_HEADROOM_CAP' }).Count -eq 1
    $hadHighProbe9950 = @($csCap9950.Events | Where-Object { $_.EventType -eq 'CURVE_SHAPER_PROBE' -and $_.Message -match 'Band 1' }).Count
    $hadMaxProbe9950 = @($csCap9950.Events | Where-Object { $_.EventType -eq 'CURVE_SHAPER_PROBE' -and $_.Message -match 'Band 2' }).Count
    Assert-True (
        $hadCapEv9950 -and [int]$csCap9950.Cs['phase5FailCeiling'] -eq -31 -and [int]$csCap9950.Cs['headroomCapHigh'] -eq 0 -and [int]$csCap9950.Cs['headroomCapMax'] -eq 0 -and
        $hadHighProbe9950 -eq 0 -and $hadMaxProbe9950 -eq 0 -and [int]$csCap9950.Cs['highFreqFinal'] -eq 0 -and [int]$csCap9950.Cs['maxFreqFinal'] -eq 0 -and
        [int]$csCap9950.Cs['medFreqFinal'] -eq -9 -and $csCap9950.Cs['spec'] -eq 'med:0,-9,-9'
    ) "v3.3.0 Zen 5 Curve Shaper enforces per-core ceiling invariant on BOTH High & Max (0-yield normalized to 0/0 when Core 8 failed at -31) while safely polishing Med-Freq (-9; spec='$($csCap9950.Cs['spec'])')"

    $csCliffCatch = & ([scriptblock]::Create($csCapScript)) $cfgExpress 'cliff_catch'
    Assert-True (
        $csCliffCatch.SyncCliffCalls -eq 7 -and [int]$csCliffCatch.Cs['medFreqFinal'] -eq -6 -and [int]$csCliffCatch.Cs['highFreqRaw'] -eq -6 -and [int]$csCliffCatch.Cs['highFreqFinal'] -eq -3 -and
        [int]$csCliffCatch.Cs['highBandFailedAt'] -eq -9 -and $csCliffCatch.Cs['spec'] -eq 'med:0,-6,-6;high:0,-3,-3;max:0,-3,-3'
    ) "v3.3.0 Zen 5 Curve Shaper Band 0 (Med) + Band 1 (High) run 6s sync idle cliff-drop on every probe (calls=$($csCliffCatch.SyncCliffCalls)) and compose 'med:0,-6,-6;high:0,-3,-3;max:0,-3,-3'"

    # (d) CPPC-Aware Express Scaling on >= 12-Core Dual-CCD CPUs:
    # Top-2 CPPC preferred cores per CCD (Core 0, 1 on CCD0; Core 8, 9 on CCD1) step gently (-3/-2) and are NEVER sibling-seeded;
    # non-preferred CCD0 siblings seed conservatively at -16 (cap) after >= 2 clean siblings finish at <= -38 with 0 crashes & no weak outlier > -20.
    $p2Ast320 = $orchAst320.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Phase2BinarySearch' }, $true)
    $p2Express16Script = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$Simulate = `$false
`$SimInjectPhase2ZeroFail = `$false
`$script:ProbesByCore = @{}
`$script:SeededCores = [System.Collections.Generic.List[int]]::new()

function Apply-ActivePboEnvelope { param(`$State) }
function Update-RunProgress { param(`$State, [string]`$ActiveStageLabel = '') }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Begin-GuardedTest { param(`$State, `$Phase, `$TestName, `$TargetCore, `$CandidateOffset) }
function End-GuardedTest { param(`$State) }
function Test-StopRequested { return `$false }
function Get-FmaxHandoffConfig { param(`$State = `$null) return [PSCustomObject]@{ Enabled = `$false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = `$false; ArchGeneration = 'Zen5' } }
function Release-FmaxHandoffClampSafe { param(`$State = `$null) }
function Start-C0WarmHandoffScope { param(`$Config, [int[]]`$Cores = @(), [switch]`$AllCores, [int]`$MaxSec = 180) return `$null }
function Stop-C0WarmHandoffScope { param(`$Scope) }
function Set-SmuCoIsolate { param(`$Config, `$Core, `$Offset, [int]`$ClampFmaxMhz = 0, [switch]`$KeepClamped) return @{ ok = `$true } }
function Reset-SmuCo { param(`$Config, [int]`$ClampFmaxMhz = 0, [int]`$RestoreFmaxMhz = 0) return @{ ok = `$true } }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
function Write-RunEvent {
    param(`$Config, `$Phase, `$EventType, `$Level = 'INFO', `$Message = '', `$Data = `$null)
    if (`$EventType -eq 'EXPRESS_CCD_SEED' -and `$Message -match 'Core (\d+)') {
        `$script:SeededCores.Add([int]`$Matches[1])
    }
}
function Invoke-FastSensitivityBattery {
    param(`$State, [int]`$Core, [int]`$Offset, `$C0HandoffScope = `$null)
    if (-not `$script:ProbesByCore.ContainsKey("`$Core")) { `$script:ProbesByCore["`$Core"] = [System.Collections.Generic.List[int]]::new() }
    `$script:ProbesByCore["`$Core"].Add(`$Offset)
    # Core 3 is weaker on CCD 0 (true limit -22, still <= -20); other CCD 0 cores pass down to -40; CCD 1 cores pass to -28
    `$trueLim = if (`$Core -eq 3) { -22 } elseif (`$Core -lt 8) { -42 } else { -28 }
    if (`$Offset -lt `$trueLim) {
        return [PSCustomObject]@{ Passed = `$false; Status = 'CALC_ERROR'; Reason = 'sim limit'; OffendingCore = `$Core; PeakTempC = 65.0; MinStretchRatio = 0.99 }
    }
    return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = ''; OffendingCore = -1; PeakTempC = 65.0; MinStretchRatio = 0.99 }
}
$($addFailAst320.Extent.Text)
$($recFailAst320.Extent.Text)
$($p2Ast320.Extent.Text)

`$c16P2 = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) {
    `$ccdNow = if (`$i -lt 8) { 0 } else { 1 }
    # Give Cores 0 & 7 top-2 CPPC rank on CCD0 (so Core 7 is late in loop yet MUST NOT be sibling-seeded!), and Cores 8 & 9 on CCD1
    `$rankNow = if (`$i -eq 0) { 210 } elseif (`$i -eq 7) { 206 } elseif (`$i -eq 8) { 196 } elseif (`$i -eq 9) { 192 } else { 180 - `$i }
    `$c16P2["`$i"] = [ordered]@{
        logicalCore = `$i; ccd = `$ccdNow; physicalSlot = (`$i % 8); cppcPerfRank = `$rankNow
        bsFailBound = -41; bsPassBound = 5; bsSeedOffset = `$null; bsInitialized = `$false
        bsZeroVerified = `$false; bsPassVerified = `$false; bsFailWasHard = `$false; bsDone = `$false; roughLimit = `$null
        hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0; failedOffsets = @()
    }
}
`$stP2 = @{
    startFromCurrentCo = `$false; bclkMhz = 100.0; crashHistory = @()
    siliconVfSeed = @{ enabled = `$false }
    hardware = @{ physicalCores = 16; coMin = -40; coMax = 5; bclkMhz = 100.0 }
    cores = `$c16P2
}
Invoke-Phase2BinarySearch -State `$stP2
return [PSCustomObject]@{
    C0Probes    = @(`$script:ProbesByCore['0'])
    C2Probes    = @(`$script:ProbesByCore['2'])
    C3Limit     = [int]`$stP2.cores['3']['roughLimit']
    C7Probes    = @(`$script:ProbesByCore['7'])
    C8Probes    = @(`$script:ProbesByCore['8'])
    C10Probes   = @(`$script:ProbesByCore['10'])
    SeededCores = @(`$script:SeededCores)
}
"@
    $p2ExpRes = & ([scriptblock]::Create($p2Express16Script)) $cfgExpress
    Assert-True (
        (($p2ExpRes.C0Probes[0..2] -join ',') -eq '0,-3,-6') -and
        (($p2ExpRes.C2Probes[0..2] -join ',') -eq '0,-16,-20') -and
        $p2ExpRes.C3Limit -ge -22 -and $p2ExpRes.C3Limit -le -20 -and
        (($p2ExpRes.C7Probes[0..2] -join ',') -eq '0,-3,-6') -and
        (-not ($p2ExpRes.SeededCores -contains 7)) -and
        (($p2ExpRes.C8Probes[0..2] -join ',') -eq '0,-3,-6') -and
        (($p2ExpRes.C10Probes[0..2] -join ',') -eq '0,-6,-12') -and
        $p2ExpRes.SeededCores.Count -eq 5
    ) "v3.3.0 Express 16C CPPC-aware Phase 2 steps top-2 preferred cores (C0/C7/C8) at 0,-3,-6 and NEVER seeds C7, caps non-preferred CCD0 siblings conservatively at -16 (0,-16,-20), and keeps CCD1 independent"

    # (e) Offline UV1:... Transfer Code Codec (ConvertTo-UndervoltyTransferCode / Import-UndervoltyTransferCode) for 6C and 16C + Zen 5 Curve Shaper
    $uvDirSrc = Join-Path $simV320Root 'uv1_src'
    $uvDirDst = Join-Path $simV320Root 'uv1_dst'
    $uvCfgSrc = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $uvDirSrc
    $uvCfgDst = Get-UndervoltConfig -ProfileName Overnight -RuntimeRootOverride $uvDirDst
    Initialize-WorkingDirectories -Config $uvCfgSrc
    Initialize-WorkingDirectories -Config $uvCfgDst

    # 6C Profile (8400F @ 103.5 MHz eCLK, Tuned_105W, path stripping check)
    $cores6Uv = [ordered]@{}
    $cos6Expected = @(-5, -9, -8, -9, -10, -6)
    for ($i = 0; $i -lt 6; $i++) {
        $cores6Uv["$i"] = [ordered]@{
            logicalCore = $i; physicalSlot = $i; ccd = 0; cppcPerfRank = (204 - $i * 4)
            discoveredFinalCo = $cos6Expected[$i]; finalRecommendedCo = $cos6Expected[$i]; combinedLimit = ($cos6Expected[$i] - 1)
        }
    }
    $st6Uv = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; userSafetyAddCo = 0; bclkMhz = 103.5
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; ccds = 1; isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 103.5; initialFmaxMhz = 4950 }
        pboEnvelope = [ordered]@{ selectedName = 'Tuned_105W'; ppt = 105; tdc = 85; edc = 155; fmaxMhz = 4950; scalar = 1 }
        cores = $cores6Uv
    }
    $saved6Uv = Save-NamedProfile -Config $uvCfgSrc -State $st6Uv -Name '8400F Daily 103.5' -Notes 'Saved from C:\Users\danie\Desktop\bench.txt stable' -BclkMhz 103.5
    $code6 = ConvertTo-UndervoltyTransferCode -Profile $saved6Uv
    Assert-True ($code6.StartsWith('UV1:') -and ($code6 -notmatch '[=+/]') -and $code6.Length -lt 420) `
        "ConvertTo-UndervoltyTransferCode produces compact URL-safe UV1:... code for 6C profile (len=$($code6.Length))"

    $imp6 = Import-UndervoltyTransferCode -Config $uvCfgDst -TransferCode $code6
    Assert-True (
        $null -ne $imp6 -and $imp6['name'] -eq '8400F Daily 103.5' -and $imp6['cpuName'] -eq 'AMD Ryzen 5 8400F 6-Core Processor' -and
        $imp6['cpuid'] -eq '0x00A70F52' -and [int]$imp6['physicalCores'] -eq 6 -and [Math]::Abs([double]$imp6['bclkMhz'] - 103.5) -lt 0.001 -and
        $imp6['coSummary'] -eq '0:-5,1:-9,2:-8,3:-9,4:-10,5:-6' -and [int]$imp6['pboPpt'] -eq 105 -and [int]$imp6['fmaxMhz'] -eq 4950 -and
        ($imp6['notes'] -notmatch 'C:\\Users')
    ) "Import-UndervoltyTransferCode roundtrips 6C eCLK profile (CO map, BCLK 103.5, PPT 105W, FMax 4950) and strips local filesystem paths"

    # 16C Dual-CCD Profile (9950X3D + Zen 5 Curve Shaper 'high:0,-6,-6;max:0,-3,-3')
    $cores16Uv = [ordered]@{}
    $cos16Expected = @(-34, -32, -35, -30, -33, -31, -34, -29, -26, -25, -27, -24, -28, -25, -26, -23)
    for ($i = 0; $i -lt 16; $i++) {
        $cores16Uv["$i"] = [ordered]@{
            logicalCore = $i; physicalSlot = $i; ccd = $(if ($i -lt 8) { 0 } else { 1 }); cppcPerfRank = (210 - $i * 2)
            discoveredFinalCo = $cos16Expected[$i]; finalRecommendedCo = $cos16Expected[$i]; combinedLimit = ($cos16Expected[$i] - 2)
        }
    }
    $st16Uv = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; userSafetyAddCo = 0; bclkMhz = 100.0
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16; logicalThreads = 32; ccds = 2; isX3d = $true; archGeneration = 'Zen5'; coMax = 5; bclkMhz = 100.0; initialFmaxMhz = 5950 }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950; scalar = 1 }
        curveShaper = [ordered]@{ supported = $true; tuned = $true; done = $true; spec = 'high:0,-6,-6;max:0,-3,-3'; highFreqFinal = -6; maxFreqFinal = -3 }
        cores = $cores16Uv
    }
    $saved16Uv = Save-NamedProfile -Config $uvCfgSrc -State $st16Uv -Name '9950X3D Zen5 Polish' -Notes 'Dual-CCD + CS verified' -BclkMhz 100.0
    $code16 = ConvertTo-UndervoltyTransferCode -Profile $saved16Uv
    $imp16 = Import-UndervoltyTransferCode -Config $uvCfgDst -TransferCode "  `"$code16`"  "
    $reEncoded16 = ConvertTo-UndervoltyTransferCode -Profile $imp16
    $dec16Check = ConvertFrom-UndervoltyTransferCode -TransferCode $reEncoded16
    $expected16Summary = (0..15 | ForEach-Object { "${_}:$($cos16Expected[$_])" }) -join ','
    Assert-True (
        $code16.StartsWith('UV1:') -and ($code16 -notmatch '[=+/]') -and
        $imp16['coSummary'] -eq $expected16Summary -and [int]$imp16['ccds'] -eq 2 -and [bool]$imp16['isX3d'] -and
        $imp16['state']['hardware']['archGeneration'] -eq 'Zen5' -and
        [bool]$imp16['state']['curveShaper']['tuned'] -and
        $imp16['state']['curveShaper']['spec'] -eq 'high:0,-6,-6;max:0,-3,-3' -and
        [int]$imp16['state']['cores']['8']['ccd'] -eq 1 -and [int]$imp16['state']['cores']['8']['physicalSlot'] -eq 0 -and
        $dec16Check.CurveShaperSpec -eq 'high:0,-6,-6;max:0,-3,-3' -and (($dec16Check.CoOffsets -join ',') -eq ($cos16Expected -join ','))
    ) "UV1:... codec roundtrips 16C Dual-CCD 9950X3D profile with Zen 5 Curve Shaper ('high:0,-6,-6;max:0,-3,-3') and 2-CCD topology intact"

    $badCodeRejected = $false
    try {
        [void](Import-UndervoltyTransferCode -Config $uvCfgDst -TransferCode 'UV2:badpayload')
    }
    catch {
        $badCodeRejected = $true
    }
    Assert-True $badCodeRejected "Import-UndervoltyTransferCode cleanly rejects unsupported or corrupt transfer codes"

    # 3. v3.2.1 Windows PowerShell 5.1 Bootstrapper SelfTest, Invoke-SmuHardwareProbe live_smu_cache.json, & Install-BootOverclock auto-generate check
    $ps51ExePath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $bootstrapScriptPath = Join-Path $repoRoot 'scripts\Bootstrap-PowerShell7.ps1'
    if (Test-Path -Path $ps51ExePath) {
        $bsOut = (& $ps51ExePath -NoProfile -ExecutionPolicy Bypass -File $bootstrapScriptPath -SelfTest 2>&1 | Out-String)
        $bsExit = $LASTEXITCODE
        Assert-True ($bsExit -eq 0 -and $bsOut -match 'BOOTSTRAP_SELFTEST_OK') `
            "v3.2.1 Bootstrap-PowerShell7.ps1 parses & passes -SelfTest cleanly under Windows PowerShell 5.1 (exit=$bsExit)"
    }

    $v321ProbeDir = Join-Path $simV320Root 'v321_probe'
    $v321ProbeState = Join-Path $v321ProbeDir 'state'
    New-Item -ItemType Directory -Force -Path $v321ProbeState | Out-Null
    $mockSmuJsonPath = Join-Path $v321ProbeDir 'mock_smu_info.json'
    Set-Content -Path $mockSmuJsonPath -Encoding utf8NoBOM -Value '{"ok":true,"cpu":{"name":"AMD Ryzen 5 8400F 6-Core Processor","cpuid":"0x00A70F52","archGeneration":"Zen4","isX3d":false,"mbVendor":"ASRock","mbName":"B650M-HDV/M.2"},"topology":{"physicalCores":6,"logicalThreads":12,"ccds":1},"pbo":{"fmaxMhz":4950,"configuredPowerLimitW":65,"fusedPowerLimitW":88,"hasNonZeroCo":false},"memoryAndFabric":{"mclkMhz":3000,"uclkMhz":3000,"fclkMhz":2000,"vddcrSocV":1.21,"uclkMode":"1:1","expoActive":true}}'
    $mockSmuCmdPath = Join-Path $v321ProbeDir 'MockSmuCtl.cmd'
    Set-Content -Path $mockSmuCmdPath -Encoding ascii -Value "@echo off`r`ntype `"$mockSmuJsonPath`"`r`nexit /b 0"

    $probeScriptPath = Join-Path $repoRoot 'scripts\Invoke-SmuHardwareProbe.ps1'
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $probeScriptPath -RuntimeRootOverride $v321ProbeDir -SmuCtlPathOverride $mockSmuCmdPath -Quiet *> $null
    $probeExit = $LASTEXITCODE
    $cacheJsonPath = Join-Path $v321ProbeState 'live_smu_cache.json'
    $cacheObj = if (Test-Path -Path $cacheJsonPath) { Read-JsonShared -Path $cacheJsonPath -AsHashtable } else { $null }
    Assert-True (
        $probeExit -eq 0 -and $null -ne $cacheObj -and $cacheObj['source'] -eq 'smu_probe' -and
        (-not [string]::IsNullOrWhiteSpace([string]$cacheObj['bootTimeUtc'])) -and
        [int]$cacheObj['pbo']['fmaxMhz'] -eq 4950 -and [int]$cacheObj['pbo']['configuredPowerLimitW'] -eq 65 -and
        $cacheObj['cpu']['cpuid'] -eq '0x00A70F52'
    ) "v3.2.1 Invoke-SmuHardwareProbe.ps1 writes boot-bound state\live_smu_cache.json with FMax 4950 MHz"

    # Verify Install-BootOverclock.ps1 -Install includes automatic Apply-FinalOverclock.ps1 generation & PawnIO helper wiring
    $bootInstallSrc = Get-Content -Path (Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1') -Raw
    Assert-True (
        ($bootInstallSrc -match 'Export-FinalArtifacts\s+-Config\s+\$cfg\s+-State\s+\$stCheckObj') -and
        ($bootInstallSrc -match 'Ensure-PawnIoDriverRunning')
    ) "v3.2.1 Install-BootOverclock.ps1 auto-generates missing Apply-FinalOverclock.ps1 on -Install and ensures PawnIO before live apply"
}
finally {
    Remove-Item -Path $simV320Root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n=== 10k. v3.3.0 Peer-Review Architecture Suite (Items A-F & v3.2.1 PAUSED 9950X3D Resume) ===" -ForegroundColor Cyan
$simV330Root = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-v330-$PID"
New-Item -ItemType Directory -Force -Path $simV330Root | Out-Null
try {
    $cfgV330 = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $simV330Root
    Initialize-WorkingDirectories -Config $cfgV330

    # A. Get-CcdPreferredCoreInfo identifies top-2 CPPC preferred cores per CCD accurately
    $prefCoresTest = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) {
        $ccdVal = if ($ci -lt 8) { 0 } else { 1 }
        $rkVal = switch ($ci) { 2 { 210 } 5 { 205 } 10 { 200 } 13 { 195 } default { 150 - $ci } }
        $prefCoresTest["$ci"] = @{ logicalCore = $ci; ccd = $ccdVal; cppcPerfRank = $rkVal }
    }
    $prefInfoMap = Get-CcdPreferredCoreInfo -Cores $prefCoresTest -TopPreferredPerCcd 2
    Assert-True (
        $prefInfoMap['2'].IsPreferred -and $prefInfoMap['2'].CppcRankInCcd -eq 1 -and
        $prefInfoMap['5'].IsPreferred -and $prefInfoMap['5'].CppcRankInCcd -eq 2 -and
        (-not $prefInfoMap['0'].IsPreferred) -and
        $prefInfoMap['10'].IsPreferred -and $prefInfoMap['10'].CppcRankInCcd -eq 1 -and
        $prefInfoMap['13'].IsPreferred -and $prefInfoMap['13'].CppcRankInCcd -eq 2 -and
        (-not $prefInfoMap['8'].IsPreferred)
    ) "v3.3.0A Get-CcdPreferredCoreInfo tags exact top-2 CPPC preferred cores per CCD (CCD0: C2/C5, CCD1: C10/C13)"

    # B. Get-CurveShaperPerCoreCeilingCap per-core invariant + +200 MHz Max cap + Med polish + CurveShaper-Med crash lock + Phase 6 Med backoff + UV1 roundtrip
    $weakCoreMap = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) {
        $weakCoreMap["$ci"] = if ($ci -eq 0) {
            # Weak preferred core: finalCo = -14, previously failed at -17 -> safeFloor = -17 + 3 + 1 = -13 -> cap = +1 -> clamped to 0!
            @{ finalRecommendedCo = -14; failedOffsets = @(-17, -20) }
        } else {
            @{ finalRecommendedCo = -30; failedOffsets = @(-38) }
        }
    }
    $capWeak = Get-CurveShaperPerCoreCeilingCap -Cores $weakCoreMap -SafetyBufferCo 3 -Ccds 2 -IsPboBoostActive $true
    Assert-True (
        $capWeak.LimitingCore -eq 0 -and $capWeak.LimitingMaxFailed -eq -17 -and
        $capWeak.EffectiveMaxNegHigh -eq 0 -and $capWeak.EffectiveMaxNegMax -eq 0 -and
        $capWeak.EffectiveMaxNegMed -eq -10
    ) "v3.3.0B Per-core Curve Shaper invariant blocks BOTH High & Max (0/0) when single weak Core 0 failed at -17 (final -14, buf +3), while allowing safe Med polish (-10)"

    $cleanBoostCores = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) { $cleanBoostCores["$ci"] = @{ finalRecommendedCo = -20; failedOffsets = @() } }
    $capBoost = Get-CurveShaperPerCoreCeilingCap -Cores $cleanBoostCores -SafetyBufferCo 3 -Ccds 2 -IsPboBoostActive $true -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    $cleanBoost1Ccd = [ordered]@{}
    for ($ci = 0; $ci -lt 8; $ci++) { $cleanBoost1Ccd["$ci"] = @{ finalRecommendedCo = -20; failedOffsets = @() } }
    $capBoost1Ccd = Get-CurveShaperPerCoreCeilingCap -Cores $cleanBoost1Ccd -SafetyBufferCo 2 -Ccds 1 -IsPboBoostActive $true -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    Assert-True (
        $capBoost.MaxBoostWallCapped -and $capBoost.EffectiveMaxNegMax -eq 0 -and
        $capBoost.EffectiveMaxNegHigh -eq -15 -and $capBoost.EffectiveMaxNegMed -eq -15 -and
        $capBoost1Ccd.MaxBoostWallCapped -and $capBoost1Ccd.EffectiveMaxNegMax -eq -6
    ) "v3.3.0B +200 MHz boost-wall guard normalizes Dual-CCD 0-yield Max cap (-3 + 3 backoff) directly to 0 while keeping Single-CCD at -6 and Med/High headroom intact"

    # CurveShaper-Med crash recovery & Phase 6 High/Max -> Med backoff
    $orchAst330 = [System.Management.Automation.Language.Parser]::ParseFile($orch, [ref]$null, [ref]$null)
    $recFailAst330 = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Record-FailureAndBackoff' }, $true)
    $addFailAst330 = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-FailedOffsetRecord' }, $true)
    $fmtCsAst330   = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-CurveShaperSpec' }, $true)
    $csMedBackoffScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level, `$Message, `$Data) }
function Save-State { param(`$State) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Invoke-ThermalLimitMitigation { param(`$State, `$Phase, `$Reason) return `$true }
function Stop-RunForBaselineInstability { param(`$State, `$Phase, `$Reason) throw "ABORT:`$Reason" }
$($fmtCsAst330.Extent.Text)
$($addFailAst330.Extent.Text)
$($recFailAst330.Extent.Text)

# Crash during CurveShaper-Med-M-12 (raw -9) locks Med to -6 without touching CO
`$stMedCrash = @{
    hardware = @{ coMax = 5; physicalCores = 1 }; crashHistory = @()
    cores = @{ '0' = @{ finalRecommendedCo = -28; hardCrashes = 0; failedOffsets = @() } }
    curveShaper = [ordered]@{ supported = `$true; probeVerified = `$true; done = `$false; tuned = `$false; medFreqRaw = -9; medFreqFinal = 0; highFreqRaw = 0; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0; medBandDone = `$false; highBandDone = `$false; maxBandDone = `$false; activeBand = 'Med'; activeCandidate = -12; spec = '' }
}
Record-FailureAndBackoff -State `$stMedCrash -Phase 'Phase5_CombinedValidation' -Reason 'Hard reboot during CS Med -12' -ErrorType 'HARD_CRASH' -CandidateOffset -12 -TestName 'CurveShaper-Med-M-12'

# Phase 6 soak error backs off High/Max first (keeping Med intact), then backs off Med on next error before touching CO!
`$stP6Med = @{
    hardware = @{ coMax = 5; physicalCores = 1 }; crashHistory = @()
    soak = [ordered]@{ cleanSecondsElapsed = 100.0; adjustments = 0 }
    cores = @{ '0' = @{ finalRecommendedCo = -28; discoveredFinalCo = -28; hardCrashes = 0; softErrors = 0; failedOffsets = @() } }
    curveShaper = [ordered]@{ supported = `$true; done = `$true; tuned = `$true; medFreqFinal = -6; highFreqFinal = -3; maxFreqFinal = 0; spec = 'med:0,-6,-6;high:0,-3,-3' }
}
Record-FailureAndBackoff -State `$stP6Med -Phase 'Phase6_LongSoak' -Reason 'Soak err #1' -ErrorType 'WHEA_ERROR' -AttributedCore 0
`$after1Spec = `$stP6Med.curveShaper['spec']
`$after1Med  = [int]`$stP6Med.curveShaper['medFreqFinal']
`$after1High = [int]`$stP6Med.curveShaper['highFreqFinal']
Record-FailureAndBackoff -State `$stP6Med -Phase 'Phase6_LongSoak' -Reason 'Soak err #2' -ErrorType 'WHEA_ERROR' -AttributedCore 0
return [PSCustomObject]@{
    CrashMedFinal = [int]`$stMedCrash.curveShaper['medFreqFinal']
    CrashMedDone  = [bool]`$stMedCrash.curveShaper['medBandDone']
    CrashMedSpec  = `$stMedCrash.curveShaper['spec']
    CrashCo0      = [int]`$stMedCrash.cores['0']['finalRecommendedCo']
    After1Spec    = `$after1Spec
    After1Med     = `$after1Med
    After1High    = `$after1High
    After2Spec    = `$stP6Med.curveShaper['spec']
    After2Med     = [int]`$stP6Med.curveShaper['medFreqFinal']
    P6Co0         = [int]`$stP6Med.cores['0']['finalRecommendedCo']
}
"@
    $medBkRes = & ([scriptblock]::Create($csMedBackoffScript)) $cfgV330
    Assert-True (
        $medBkRes.CrashMedFinal -eq -6 -and $medBkRes.CrashMedDone -and $medBkRes.CrashMedSpec -eq 'med:0,-6,-6' -and $medBkRes.CrashCo0 -eq -28 -and
        $medBkRes.After1High -eq 0 -and $medBkRes.After1Med -eq -6 -and $medBkRes.After1Spec -eq 'med:0,-6,-6' -and
        $medBkRes.After2Med -eq -3 -and $medBkRes.After2Spec -eq 'med:0,-3,-3' -and $medBkRes.P6Co0 -eq -28
    ) "v3.3.0B CurveShaper-Med crash recovery locks Med=-6, and Phase 6 backs off High/Max before Med before touching per-core CO"

    # UV1 roundtrip preserves Med-Freq Curve Shaper fields
    $uvMedState = [ordered]@{
        status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 3; bclkMhz = 100.0
        hardware = [ordered]@{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 16; ccds = 2; isX3d = $true; archGeneration = 'Zen5'; initialFmaxMhz = 5950 }
        curveShaper = [ordered]@{ supported = $true; tuned = $true; spec = 'med:0,-6,-6;high:0,-3,-3'; medFreqFinal = -6; highFreqFinal = -3; maxFreqFinal = 0 }
        cores = [ordered]@{}
    }
    for ($ci = 0; $ci -lt 16; $ci++) { $uvMedState.cores["$ci"] = [ordered]@{ logicalCore = $ci; discoveredFinalCo = -25; finalRecommendedCo = -25 } }
    $uvMedCode = ConvertTo-UndervoltyTransferCode -State $uvMedState -Name '9950X3D Med CS'
    $uvMedDec = ConvertFrom-UndervoltyTransferCode -TransferCode $uvMedCode
    Assert-True (
        $uvMedDec.CurveShaperSpec -eq 'med:0,-6,-6;high:0,-3,-3' -and
        [int]$uvMedDec.State['curveShaper']['medFreqFinal'] -eq -6 -and
        [int]$uvMedDec.State['curveShaper']['highFreqFinal'] -eq -3
    ) "v3.3.0B UV1 transfer code roundtrips Med-Freq Curve Shaper spec and hydrates medFreqFinal=-6"

    # C. amd3dvcacheSvc & Core Parking Guard snapshot preservation across crash-reboot + clean restore + powercfg /qh parser + FMax clamp sim verification
    $mockQhOut = @"
Power Scheme GUID: 381b4222-f694-41f0-9685-ff5bb260df2e  (Balanced)
  Subgroup GUID: 54533251-82be-4824-96c1-47b60b740d00  (Processor power management)
    Power Setting GUID: 0cc5b647-c1df-4637-891a-dec35c318584  (Processor performance core parking min cores for Processor Power Efficiency Class 1)
      Minimum Possible Setting: 0x00000000
      Maximum Possible Setting: 0x00000064
      Possible Settings increment: 0x00000001
      Possible Settings units: %
    Current AC Power Setting Index: 0x00000000
    Current DC Power Setting Index: 0x00000000
"@
    $parsedCp1 = Get-PowerCfgAcSettingIndex -Setting '0cc5b647-c1df-4637-891a-dec35c318584' -MockOutput $mockQhOut
    $g1 = Suspend-TuningInterferenceGuard -Config $cfgV330 -OriginalFmaxMhz 5950 -DryRun `
        -MockVcacheExisted $true -MockVcacheRunning $true -MockSchemeGuid '381b4222-f694-41f0-9685-ff5bb260df2e' `
        -MockCpMinCoresAc 100 -MockCpMinCores1Ac 0
    # Simulate a second call after a crash reboot where service is already stopped and parking already 100%: MUST preserve original snapshot (vcacheWasRunning=true, origCpMinCores1Ac=0)!
    $g2 = Suspend-TuningInterferenceGuard -Config $cfgV330 -OriginalFmaxMhz 5950 -DryRun `
        -MockVcacheExisted $true -MockVcacheRunning $false -MockSchemeGuid '381b4222-f694-41f0-9685-ff5bb260df2e' `
        -MockCpMinCoresAc 100 -MockCpMinCores1Ac 100
    $guardExistsBeforeRestore = Test-Path -Path $g1.GuardPath
    $gRest = Restore-TuningInterferenceGuard -Config $cfgV330 -DryRun
    $guardRemovedAfterRestore = -not (Test-Path -Path $g1.GuardPath)
    Assert-True (
        $parsedCp1 -eq 0 -and $g1.Active -and $g1.PausedVcacheService -and $g1.UnparkedCoreClasses -eq 1 -and
        $g2.VcacheWasRunning -and [int]$g2.OrigCpMinCores1Ac -eq 0 -and
        $guardExistsBeforeRestore -and $gRest.HadGuard -and $gRest.ServiceRestarted -and $gRest.ParkingRestored -and $guardRemovedAfterRestore
    ) "v3.3.0C Tuning interference guard parses powercfg /qh CPMINCORES1=0%, preserves original snapshot across crash-reboot, and restores cleanly"

    # Volatile FMax handoff clamp + Guardrail #2 protection:
    # Dual-CCD X3D (9950X3D @ 5950 MHz +200 MHz PBO) skips global SetFMax (FmaxClampCount == 0, 5950 untouched) and uses C0HandoffScope;
    # stock-FMax symmetric Zen 5 (9700X @ 5550 MHz) clamps & restores FMax (5550 -> 3800 -> 5550);
    # +200 MHz symmetric Zen 5 (9700X @ 5750 MHz) skips global SetFMax when allowFmaxClampWithPboBoost=false; locked Zen 4 7800X3D skips.
    try {
        Initialize-SmuSimulation -IsX3d -DualCcd -ArchGeneration Zen5 -InitialFmaxMhz 5950
        $c0Sim9950 = Start-C0WarmHandoffScope -Config $cfgV330 -Cores @(8)
        Set-SmuCoIsolate -Config $cfgV330 -Core 8 -Offset -15 -ClampFmaxMhz 3800 | Out-Null
        $entered9950 = Enter-SmuFmaxHandoffClamp -Config $cfgV330 -OriginalFmaxMhz 5950 -ClampMhz 3800 -IsX3d $true -ArchGeneration 'Zen5' -Ccds 2 -IsPboBoostActive $true
        $ycSim9950 = Invoke-YCruncherStress -Config $cfgV330 -TargetCores @(8) -DurationSec 4 -BinaryProfile Kagari -Tests @('VT3') -Phase 'Phase4_DeepIsolated' -C0HandoffScope $c0Sim9950
        Stop-C0WarmHandoffScope -Scope $c0Sim9950
        $sim9950S = Get-SmuSimulationState
        $sim9950FmaxNow = $sim9950S.CurrentFmaxMhz
        $sim9950ClampCnt = $sim9950S.FmaxClampCount
        $sim9950C0Enter = $sim9950S.C0HandoffEnterCount
        $sim9950C0Susp  = $sim9950S.C0HandoffSuspendCount
        $sim9950C0Res   = $sim9950S.C0HandoffResumeCount
        $sim9950C0Act   = $sim9950S.C0HandoffActive

        # Stock-FMax symmetric Zen 5 9700X (8C @ 5550 MHz): clamps & restores cleanly
        Initialize-SmuSimulation -TrueCrashLimits @(-30,-28,-32,-26,-30,-28,-26,-24) -ArchGeneration Zen5 -InitialFmaxMhz 5550
        Set-SmuCoIsolate -Config $cfgV330 -Core 0 -Offset -20 -ClampFmaxMhz 3800 | Out-Null
        $entered9700 = Enter-SmuFmaxHandoffClamp -Config $cfgV330 -OriginalFmaxMhz 5550 -ClampMhz 3800 -IsX3d $false -ArchGeneration 'Zen5' -Ccds 1 -IsPboBoostActive $false
        $fmax9700WhileClamped = (Get-SmuSimulationState).CurrentFmaxMhz
        $exited9700 = Exit-SmuFmaxHandoffClamp -Config $cfgV330 -FallbackOriginalFmaxMhz 5550
        $fmax9700AfterExit = (Get-SmuSimulationState).CurrentFmaxMhz
        $sim9700ClampCnt = (Get-SmuSimulationState).FmaxClampCount
        $sim9700RestCnt = (Get-SmuSimulationState).FmaxRestoreCount

        # +200 MHz PBO symmetric Zen 5 9700X (5750 MHz) skips global SetFMax when allowFmaxClampWithPboBoost=false
        $entered9700Boost = Enter-SmuFmaxHandoffClamp -Config $cfgV330 -OriginalFmaxMhz 5750 -ClampMhz 3800 -IsX3d $false -ArchGeneration 'Zen5' -Ccds 1 -IsPboBoostActive $true

        # Locked Zen 4 7000X3D skips global SetFMax
        Initialize-SmuSimulation -IsX3d -ArchGeneration Zen4 -InitialFmaxMhz 5050
        Set-SmuCoIsolate -Config $cfgV330 -Core 0 -Offset -20 -ClampFmaxMhz 3800 | Out-Null
        $entered7000 = Enter-SmuFmaxHandoffClamp -Config $cfgV330 -OriginalFmaxMhz 5050 -ClampMhz 3800 -IsX3d $true -ArchGeneration 'Zen4' -Ccds 1
        $sim7000ClampCnt = (Get-SmuSimulationState).FmaxClampCount

        Assert-True (
            (-not $entered9950) -and $sim9950ClampCnt -eq 0 -and $sim9950FmaxNow -eq 5950 -and $ycSim9950.Passed -and
            $sim9950C0Enter -eq 1 -and $sim9950C0Susp -eq 1 -and $sim9950C0Res -eq 1 -and (-not $sim9950C0Act) -and
            $entered9700 -and $fmax9700WhileClamped -eq 3800 -and $exited9700 -and $fmax9700AfterExit -eq 5550 -and
            $sim9700ClampCnt -ge 2 -and $sim9700RestCnt -ge 2 -and
            (-not $entered9700Boost) -and
            (-not $entered7000) -and $sim7000ClampCnt -eq 0
        ) "v3.3.0C Guardrail #2: Dual-CCD 9950X3D (5950 MHz) skips global SetFMax (clamps=0, 5950 untouched) and cycles C0HandoffScope (enter=1/susp=1/res=1/active=false), while stock Zen 5 9700X (5550 MHz) clamps & restores (5550->3800->5550), +200 MHz PBO skips, and Zen 4 7000X3D skips"
    }
    finally {
        Disable-SmuSimulation
    }

    # D & E. Multi-window ops_per_APERF noise-guarded stretch detection + live SmuCtl bench --windows 3 schema + Phase 2 cliff wake catch
    $evalJitter = Test-OpsPerAperfStretch -BaselineOpsPerAperf 1160.0 -WindowOpsPerAperf @(1162.0, 1159.0, 1080.0) -DropThresholdPct 3.0
    $evalRealStretch = Test-OpsPerAperfStretch -BaselineOpsPerAperf 1160.0 -WindowOpsPerAperf @(1100.0, 1105.0, 1150.0) -DropThresholdPct 3.0
    Assert-True (
        $evalJitter.Evaluated -and (-not $evalJitter.Stretched) -and
        $evalRealStretch.Evaluated -and $evalRealStretch.Stretched -and $evalRealStretch.StretchedWindows -eq 2
    ) "v3.3.0D Test-OpsPerAperfStretch ignores 1-window IRQ jitter (median 1159 vs 1160) and catches sustained >=2/3 window micro-stretch"

    $benchWinRaw = & $cfg.Paths.SmuCtlExe bench --core 0 --duration-sec 2 --windows 3 2>$null | Out-String
    $benchWinExit = $LASTEXITCODE
    $benchWinJson = $benchWinRaw | ConvertFrom-Json
    Assert-True (
        $benchWinExit -eq 0 -and [bool]$benchWinJson.ok -and [int]$benchWinJson.windowCount -eq 3 -and
        @($benchWinJson.windowMetrics).Count -eq 3 -and [double]$benchWinJson.aperfClockMhz -gt 500.0 -and [double]$benchWinJson.opsPerAperf -gt 0.0
    ) "v3.3.0D SmuCtl bench --windows 3 emits aperfClockMhz=$($benchWinJson.aperfClockMhz), opsPerAperf=$($benchWinJson.opsPerAperf), and 3 windowMetrics"

    # Simulated Phase 2 cliff wake check catches a 3D V-Cache core at -30 even when steady load TrueCrashLimits is -40!
    try {
        Initialize-SmuSimulation -TrueCrashLimits @(-40, -40, -40, -40, -40, -40) `
            -ClockStretchKnees @(-40, -40, -40, -40, -40, -40) `
            -CliffWakeLimits @(-28, -40, -40, -40, -40, -40) -IsX3d -ArchGeneration Zen5
        Set-SmuCoIsolate -Config $cfgV330 -Core 0 -Offset -32 | Out-Null
        $steadyPass = Invoke-YCruncherStress -Config $cfgV330 -TargetCores @(0) -DurationSec 5 -BinaryProfile Kizuna -Tests @('VT3') -Phase 'Phase2_BinarySearch'
        $cliffFail = Invoke-PulseStress -Config $cfgV330 -TargetCore 0 -DurationSec 4 -Mode 'cliff' -Phase 'Phase2_BinarySearch'
        Assert-True ($steadyPass.Passed -and (-not $cliffFail.Passed) -and ($cliffFail.Status -in @('CALC_ERROR', 'WHEA_ERROR')) -and $cliffFail.OffendingCore -eq 0) `
            "v3.3.0E Phase 2 --mode cliff wake pulse catches C6 wake instability on Core 0 at CO=-32 even when steady y-cruncher passes (-40) (status=$($cliffFail.Status))"
    }
    finally {
        Disable-SmuSimulation
    }

    # F. MOVEFILE_WRITE_THROUGH (Save-JsonAtomic), +200 MHz Dual-CCD safety buffer (+3 Standard / +2 Overnight), Watchdog BIOS advisor, & backward-compatible resume of v3.2.1 PAUSED 9950X3D state.json
    $wtJsonPath = Join-Path $simV330Root 'state\write_through_test.json'
    Save-JsonAtomic -Path $wtJsonPath -Data ([ordered]@{ step = 1; mode = 'create' })
    Save-JsonAtomic -Path $wtJsonPath -Data ([ordered]@{ step = 2; mode = 'overwrite' })
    $wtLoaded = Read-JsonShared -Path $wtJsonPath -AsHashtable
    Assert-True (
        ('Undervolty.NativeFileOps' -as [type]) -ne $null -and
        $null -ne $wtLoaded -and [int]$wtLoaded['step'] -eq 2 -and $wtLoaded['mode'] -eq 'overwrite'
    ) "v3.3.0F Save-JsonAtomic uses Undervolty.NativeFileOps (MoveFileExW MOVEFILE_WRITE_THROUGH) for create & overwrite"

    $buf9950StdBoost = Resolve-RecommendedSafetyBufferCo -BaseBufferCo 2 -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -Ccds 2 -PhysicalCores 16 -FmaxMhz 5950 -IsX3d $true -ArchGeneration 'Zen5'
    $buf9950OvnBoost = Resolve-RecommendedSafetyBufferCo -BaseBufferCo 1 -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -Ccds 2 -PhysicalCores 16 -FmaxMhz 5950 -IsX3d $true -ArchGeneration 'Zen5'
    $buf9950Stock    = Resolve-RecommendedSafetyBufferCo -BaseBufferCo 2 -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -Ccds 2 -PhysicalCores 16 -FmaxMhz 5750 -IsX3d $true -ArchGeneration 'Zen5'
    $buf9800Boost    = Resolve-RecommendedSafetyBufferCo -BaseBufferCo 2 -CpuName 'AMD Ryzen 7 9800X3D 8-Core Processor'  -Ccds 1 -PhysicalCores 8  -FmaxMhz 5450 -IsX3d $true -ArchGeneration 'Zen5'
    Assert-True (
        $buf9950StdBoost.BufferCo -eq 3 -and $buf9950StdBoost.BonusCo -eq 1 -and
        $buf9950OvnBoost.BufferCo -eq 2 -and $buf9950OvnBoost.BonusCo -eq 1 -and
        $buf9950Stock.BufferCo -eq 2 -and $buf9950Stock.BonusCo -eq 0 -and
        $buf9800Boost.BufferCo -eq 2 -and $buf9800Boost.BonusCo -eq 0
    ) "v3.3.0F Resolve-RecommendedSafetyBufferCo adds +1 only on +200 MHz Dual-CCD (9950X3D@5950: Std +3, Ovn +2; stock 5750 & 9800X3D unchanged +2)"

    $advWd = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
        -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -SkipLiveSystemQueries
    Assert-True (
        $null -ne $advWd.watchdogTimerGuidance -and
        $advWd.watchdogTimerGuidance.biosPath -match 'Core Watchdog Timer' -and
        @($advWd.unlocks).Count -eq 5 -and @($advWd.biosChecklist).Count -eq 4
    ) "v3.3.0F HardwareAdvisor emits watchdogTimerGuidance while keeping Blissful Ignorance unlocks(5)/checklist(4) counts intact"

    # Backward-compatible resume of a v3.2.1 PAUSED Dual-CCD 9950X3D Standard state.json (CCD0 Cores 0-5 verified -29, CCD1 Core 6 mid-search at -15, missing v3.3 fields!)
    $resume9950Dir = Join-Path $simV330Root 'resume_v321_9950x3d'
    $resume9950StateDir = Join-Path $resume9950Dir 'state'
    New-Item -ItemType Directory -Force -Path $resume9950StateDir | Out-Null
    $legacyCores = [ordered]@{}
    for ($ci = 0; $ci -lt 12; $ci++) {
        $ccdC = if ($ci -lt 6) { 0 } else { 1 }
        $slotC = if ($ci -lt 6) { $ci } else { $ci - 6 }
        $doneP2 = ($ci -lt 6)
        $apicBase = ($ccdC * 16) + ($slotC * 2)
        $legacyCores["$ci"] = [ordered]@{
            logicalCore = $ci; physicalSlot = (($ccdC * 8) + $slotC); ccd = $ccdC; ccx = $ccdC; apicIds = @($apicBase, ($apicBase + 1))
            cppcPerfRank = (196 - $ci * 4); initialCoOffset = 0
            bsFailBound = if ($doneP2) { -31 } else { -41 }
            bsPassBound = if ($doneP2) { -29 } elseif ($ci -eq 6) { -15 } else { 5 }
            bsSeedOffset = $null; bsInitialized = ($ci -le 6); bsZeroVerified = ($ci -le 6); bsPassVerified = ($ci -le 6); bsFailWasHard = $false
            bsDone = $doneP2; roughLimit = if ($doneP2) { -29 } else { $null }
            perfCurveDone = $false; perfCurve = @(); perfKnee = $null
            deepCandidate = $null; deepStageIdx = 0; lastFailedStageIdx = -1; stageOrder = @(0, 1, 2, 3, 4); completedStageNames = @()
            fastScreenPassedForCo = $null; canaryPassedForCo = $null; deepDone = $false; deepIsolatedLimit = $null
            combinedCandidate = $null; combinedLimit = $null; discoveredFinalCo = $null; userAdjustCo = 0; finalRecommendedCo = $null
            hardCrashes = 0; softErrors = 0; consecutiveCrashes = 0; failedOffsets = if ($doneP2) { @(-31) } else { @() }
        }
    }
    $legacyState = [ordered]@{
        schemaVersion = 2; status = 'PAUSED'; profileName = 'Standard'; safetyBufferCo = 2; userSafetyAddCo = 0; bclkMhz = 100.0
        includeCinebench = $false; startFromCurrentCo = $false; simulated = $true
        startedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); attemptStartedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); updatedUtc = [DateTime]::UtcNow.AddMinutes(-10).ToString('O')
        currentPhase = 'Phase2_BinarySearch'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 9 9950X3D 12-Core Processor [SIMULATED]'; codeName = 'GraniteRidge'; cpuid = '0x00B40F40'
            smuVersion = '98.80.0'; smuType = 'TYPE_CPU4'; mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
            biosVersion = '2503'; agesaVersion = 'ComboAm5PI 1.3.0.1'; ccds = 2; isX3d = $true; archGeneration = 'Zen5'
            recommendedMaxTempC = 90.0; effectiveMaxTempC = 90.0; apicToCoreMap = @{}; physicalCores = 12; logicalThreads = 24; threadsPerCore = 2
            initialFmaxMhz = 5950; bclkMhz = 100.0; truePeakFmaxMhz = 5950; fusedPowerLimitW = 170; configuredPowerLimitW = 170
            curveShaper = [ordered]@{ supported = $true; hasNonZero = $false; tiers = @() }; hasNonZeroInitialCo = $false; coMin = -40; coMax = 5
        }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 70000.0; peakTempC = 72.0 }; ycruncherMulti = [ordered]@{ computeTimeSec = 5.0; peakTempC = 70.0 }; ycruncherSingle = [ordered]@{ computeTimeSec = 3.0; peakTempC = 65.0 }; perCoreBench = [ordered]@{} }
        pboSweepRuns = @()
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950; fmaxSteppedDown = $false; scalar = 1 }
        cores = $legacyCores
        combined = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = $false }
        curveShaper = [ordered]@{ supported = $true; probeVerified = $false; done = $false; tuned = $false; skippedReason = ''; spec = ''; highFreqRaw = 0; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0; highBandDone = $false; maxBandDone = $false }
        soak = [ordered]@{ cleanSecondsElapsed = 0.0; cycleIdx = 0; adjustments = 0; done = $false }
        finalBench = $null; activeTest = $null; crashHistory = @(); rebootInjected = $false
    }
    Save-JsonAtomic -Path (Join-Path $resume9950StateDir 'state.json') -Data $legacyState

    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Standard -Resume -Simulate `
        -SimIsX3d -SimDualCcd -SimArchGeneration Zen5 -SimInitialFmaxMhz 5950 `
        -RuntimeRootOverride $resume9950Dir *> $null
    $res9950Exit = $LASTEXITCODE
    $res9950State = Read-JsonShared -Path (Join-Path $resume9950StateDir 'state.json') -AsHashtable
    $res9950Events = @(Get-Content -Path (Join-Path $resume9950Dir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $resumedEv = @($res9950Events | Where-Object { $_.eventType -eq 'STATE_RESUMED_FROM_PAUSE' }).Count -eq 1
    $noSwapEv  = @($res9950Events | Where-Object { $_.eventType -in @('CPU_SWAP_STATE_ARCHIVED', 'STATE_CREATED', 'PHASE0_RAM_GATE') }).Count -eq 0
    $c0P2Probes = @($res9950Events | Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 0 isolated probe' }).Count
    $c6FirstProbe = @($res9950Events | Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 6 isolated probe at CO=(-?\d+)' } | ForEach-Object { [int]$Matches[1] } | Select-Object -First 1)
    Assert-True (
        $res9950Exit -eq 0 -and
        $resumedEv -and $noSwapEv -and $c0P2Probes -eq 0 -and
        $c6FirstProbe.Count -eq 1 -and [int]$c6FirstProbe[0] -eq -17 -and
        $res9950State['status'] -eq 'COMPLETED' -and
        [int]$res9950State['safetyBufferCo'] -eq 3 -and
        [int]$res9950State['cores']['0']['roughLimit'] -eq -29 -and
        [int]$res9950State['cores']['5']['roughLimit'] -eq -29 -and
        $res9950State['cores']['6']['bsDone'] -eq $true -and
        [bool]$res9950State['curveShaper']['done'] -eq $true -and
        $res9950State['curveShaper'].ContainsKey('medFreqFinal')
    ) "v3.3.0 Backward-compatible resume of v3.2.1 PAUSED 9950X3D Standard state resumes in-place (0 re-probes on CCD0, Core 6 steps -15 -> -17, upgrades safetyBufferCo -> +3, completes Phase 5b/6/7)"

    # Hardening regressions (Review Round 1):
    # 1. Get-CcdPreferredCoreInfo rejects uniform/flat CPPC ranks, protects #2 boundary ties, and excludes flat baseline ties
    $flatCppcCores = [ordered]@{}
    $tie2CppcCores = [ordered]@{}
    $singleTopCppc = [ordered]@{}
    for ($ci = 0; $ci -lt 8; $ci++) {
        $flatCppcCores["$ci"] = @{ logicalCore = $ci; ccd = 0; cppcPerfRank = 166 }
        $tie2Rank = switch ($ci) { 0 { 236 } 1 { 231 } 2 { 231 } default { 226 - $ci } }
        $tie2CppcCores["$ci"] = @{ logicalCore = $ci; ccd = 0; cppcPerfRank = $tie2Rank }
        $singleRank = if ($ci -eq 0) { 236 } else { 200 }
        $singleTopCppc["$ci"] = @{ logicalCore = $ci; ccd = 0; cppcPerfRank = $singleRank }
    }
    $flatInfo = Get-CcdPreferredCoreInfo -Cores $flatCppcCores -TopPreferredPerCcd 2
    $tie2Info = Get-CcdPreferredCoreInfo -Cores $tie2CppcCores -TopPreferredPerCcd 2
    $sTopInfo = Get-CcdPreferredCoreInfo -Cores $singleTopCppc -TopPreferredPerCcd 2
    Assert-True (
        (-not $flatInfo['0'].HasCppcData) -and (-not $flatInfo['0'].IsPreferred) -and (-not $flatInfo['1'].IsPreferred) -and
        $tie2Info['0'].IsPreferred -and $tie2Info['1'].IsPreferred -and $tie2Info['2'].IsPreferred -and (-not $tie2Info['3'].IsPreferred) -and
        $tie2Info['1'].CppcRankInCcd -eq 2 -and $tie2Info['2'].CppcRankInCcd -eq 2 -and
        $sTopInfo['0'].IsPreferred -and (-not $sTopInfo['1'].IsPreferred)
    ) "v3.3.0A Get-CcdPreferredCoreInfo rejects uniform ranks, protects #2 boundary ties (C0/C1/C2), and ignores flat baseline ties"

    # 2. Get-CurveShaperPerCoreCeilingCap separates attributed per-core Phase 5 crashes from unattributed crashes (no cross-core minFinalCo distortion!)
    $asymCores = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) {
        $asymCores["$ci"] = if ($ci -eq 8) {
            @{ finalRecommendedCo = -14; failedOffsets = @(-24) }
        } else {
            @{ finalRecommendedCo = -30; failedOffsets = @(-40) }
        }
    }
    $asymAttrP5 = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = 8; offset = -21; reason = 'Combined-Rotate-Core8' } )
    $capAsymAttr = Get-CurveShaperPerCoreCeilingCap -Cores $asymCores -SafetyBufferCo 3 -Ccds 2 -CrashHistory $asymAttrP5 -IsPboBoostActive $false -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    $asymUnattrP5 = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = -28; reason = 'All-core unattributed reboot' } )
    $capAsymUnattr = Get-CurveShaperPerCoreCeilingCap -Cores $asymCores -SafetyBufferCo 3 -Ccds 2 -CrashHistory $asymUnattrP5 -IsPboBoostActive $false -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    Assert-True (
        $capAsymAttr.LimitingCore -eq 8 -and $capAsymAttr.EffectiveMaxNegHigh -eq -6 -and $capAsymAttr.EffectiveMaxNegMax -eq -6 -and
        $capAsymUnattr.EffectiveMaxNegHigh -eq 0 -and $capAsymUnattr.EffectiveMaxNegMax -eq 0
    ) "v3.3.0B Guardrail #4: Attributed Phase 5 Core 8 crash (-21 vs final -14, buf +3, csBackoff +3) yields exact -6 raw probe cap (-20 live >= -20, -17 post-backoff >= -17; not crushed by Core 0 -30), while unattributed crash caps to 0"

    # 3. Invoke-Zen5CurveShaperPass skips pointless Band 1/2 probes when effectiveMaxNeg + safetyBackoff >= 0 (e.g. +200 MHz Dual-CCD Max cap -3 with backoff +3)
    $noOpCsTest = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$script:CsBenchCalls = 0
`$script:CsBand2Probes = 0
function Save-State { param(`$State) }
function Update-RunProgress { param(`$State, `$ActiveStageLabel) }
function Export-FinalArtifacts { param(`$Config, `$State) }
function Begin-GuardedTest { param(`$State, `$Phase, `$TestName, `$TargetCore, `$CandidateOffset, `$OffsetMap, `$StageCanonicalIdx = -1) }
function End-GuardedTest { param(`$State) }
function Test-StopRequested { return `$false }
function Get-ApicToCoreMap { param(`$State) return @{} }
function Get-EffectiveMaxTempC { param(`$State) return 90.0 }
function Get-EffectiveSafetyBufferCo { param(`$State = `$null, `$HwInfo = `$null) return 3 }
function Get-FmaxHandoffConfig { param(`$State = `$null) return [PSCustomObject]@{ Enabled = `$false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = `$true; ArchGeneration = 'Zen5' } }
function New-FmaxSoftLandingHook { param(`$State) return `$null }
function Release-FmaxHandoffClampSafe { param(`$State = `$null) }
function Start-C0WarmHandoffScope { param(`$Config, [int[]]`$Cores = @(), [switch]`$AllCores, [int]`$MaxSec = 180) return `$null }
function Suspend-C0WarmHandoffScope { param(`$Scope) }
function Resume-C0WarmHandoffScope { param(`$Scope, [int]`$SettleMs = 20) }
function Stop-C0WarmHandoffScope { param(`$Scope) }
function Get-CombinedOffsetMap { param(`$State, [switch]`$UseFinal) `$m = @{}; foreach (`$k in `$State.cores.Keys) { `$m[`$k] = [int]`$State.cores[`$k]['finalRecommendedCo'] }; return `$m }
function Format-CoMapString { param(`$Map) return '0:-20' }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level = 'INFO', `$Message = '', `$Data = `$null) if (`$EventType -eq 'CURVE_SHAPER_PROBE' -and `$Message -match 'Band 2') { `$script:CsBand2Probes++ } }
function Set-SmuCoMap { param(`$Config, `$OffsetMap, [int]`$ClampFmaxMhz = 0, [switch]`$KeepClamped) return @{ ok = `$true } }
function Reset-SmuCo { param(`$Config, [int]`$ClampFmaxMhz = 0, [int]`$RestoreFmaxMhz = 0) return @{ ok = `$true } }
function Set-SmuCurveShaper { param(`$Config, [string]`$Spec) return @{ ok = `$true } }
function Reset-SmuCurveShaper { param(`$Config) return @{ ok = `$true } }
function Invoke-YCruncherStress { param(`$Config, `$TargetCores, `$DurationSec, `$BinaryProfile, `$Tests, `$MemoryMB, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined, [switch]`$UseFmaxSoftLanding, `$BeforeProcessTerminate = `$null, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = '' } }
function Invoke-AllCoreMicroBench { param(`$Config, `$DurationSec, `$C0HandoffScope = `$null) `$script:CsBenchCalls++; return [PSCustomObject]@{ Ok = `$true; TotalScoreOpsPerSec = 70000.0 } }
function Invoke-Prime95Stress { param(`$Config, `$TargetCores, `$DurationSec, `$Preset, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined, `$BeforeProcessTerminate = `$null, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = '' } }
function Invoke-PerCoreMicroBench { param(`$Config, `$Core, `$DurationSec, `$C0HandoffScope = `$null) return [PSCustomObject]@{ Ok = `$true; StretchRatio = 0.995; ScoreOpsPerSec = 4500.0 } }
function Invoke-PulseStress { param(`$Config, [int]`$TargetCore, [int]`$DurationSec, [string]`$Mode = 'mixed', [switch]`$SyncDrop, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined) return [PSCustomObject]@{ Passed = `$true; Status = 'PASS'; Reason = '' } }
$($fmtCsAst330.Extent.Text)
$(($orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Zen5CurveShaperPass' }, $true)).Extent.Text)
`$cMap = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) { `$cMap["`$i"] = @{ cppcPerfRank = (200 - `$i); finalRecommendedCo = -20; failedOffsets = @() } }
`$st = @{
    safetyBufferCo = 3
    hardware = @{ archGeneration = 'Zen5'; physicalCores = 16; threadsPerCore = 2; ccds = 2; cpuName = 'AMD Ryzen 9 9950X3D'; isX3d = `$true; initialFmaxMhz = 5950 }
    pboEnvelope = @{ fmaxMhz = 5950; fmaxSteppedDown = `$false }
    combined = @{ rounds = 0; hardCrashes = 0; done = `$true }
    cores = `$cMap
    crashHistory = @()
}
Invoke-Zen5CurveShaperPass -State `$st
return [PSCustomObject]@{ Band2Probes = `$script:CsBand2Probes; MaxFinal = [int]`$st.curveShaper['maxFreqFinal']; HighFinal = [int]`$st.curveShaper['highFreqFinal']; MedFinal = [int]`$st.curveShaper['medFreqFinal'] }
"@
    $noOpCsRes = & ([scriptblock]::Create($noOpCsTest)) $cfgV330
    Assert-True (
        $noOpCsRes.Band2Probes -eq 0 -and $noOpCsRes.MaxFinal -eq 0 -and $noOpCsRes.MedFinal -lt 0 -and $noOpCsRes.HighFinal -lt 0
    ) "v3.3.0B Dual-CCD +200 MHz skips zero-yield Band 2 Max-Freq probe (-3 cap + 3 backoff = 0) while polishing Med & High"

    # 4. Resolve-RecommendedSafetyBufferCo honors pboEnvelope.fmaxSteppedDown (5950 -> 5750 drops +1 bonus back to 0)
    $stSteppedDown = @{
        hardware    = @{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; ccds = 2; physicalCores = 16; isX3d = $true; archGeneration = 'Zen5'; initialFmaxMhz = 5950 }
        pboEnvelope = @{ fmaxMhz = 5750; fmaxSteppedDown = $true }
    }
    $bufStepDown = Resolve-RecommendedSafetyBufferCo -BaseBufferCo 2 -State $stSteppedDown
    Assert-True ($bufStepDown.BufferCo -eq 2 -and $bufStepDown.BonusCo -eq 0 -and $bufStepDown.FmaxMhz -eq 5750) `
        "v3.3.0F Resolve-RecommendedSafetyBufferCo honors pboEnvelope.fmaxSteppedDown (5950 -> 5750 removes +1 bonus)"

    # 5. Set-SmuCoIsolate / Set-SmuCoMap -KeepClamped & already-clamped auto-restore flow + Sync-SmuFmaxClampResult unsupported caching (symmetric Zen 5 9700X @ 5550 MHz)
    try {
        Initialize-SmuSimulation -TrueCrashLimits @(-30,-28,-32,-26,-30,-28,-26,-24) -ArchGeneration Zen5 -InitialFmaxMhz 5550
        Set-SmuCoIsolate -Config $cfgV330 -Core 0 -Offset -20 -ClampFmaxMhz 3800 -KeepClamped | Out-Null
        $clampedAfterKeep = (Test-SmuFmaxHandoffClamped) -and ((Get-SmuSimulationState).CurrentFmaxMhz -eq 3800)
        # Subsequent Set-SmuCoMap without -KeepClamped must automatically restore true original 5550 MHz (not get stuck at 3800!)
        Set-SmuCoMap -Config $cfgV330 -OffsetMap @{ '0' = -20 } -ClampFmaxMhz 3800 | Out-Null
        $restoredAfterMap = (-not (Test-SmuFmaxHandoffClamped)) -and ((Get-SmuSimulationState).CurrentFmaxMhz -eq 5550)
        # Live JSON sync marks UnsupportedCached on restoreMismatch
        Sync-SmuFmaxClampResult -SmuResult ([PSCustomObject]@{ fmaxClamp = [PSCustomObject]@{ note = 'clamped'; restoreMismatch = $true; restored = $false; applied = $true; originalFmaxMhz = 5550; requestedMhz = 3800 } }) -ClampFmaxMhz 3800
        $cachedUnsupported = -not (Enter-SmuFmaxHandoffClamp -Config $cfgV330 -OriginalFmaxMhz 5550 -ClampMhz 3800 -IsX3d $false -ArchGeneration 'Zen5')
        Assert-True ($clampedAfterKeep -and $restoredAfterMap -and $cachedUnsupported) `
            "v3.3.0C Set-SmuCoIsolate -KeepClamped holds 3800 MHz on symmetric 9700X, subsequent Set-SmuCoMap auto-restores 5550 MHz, and restoreMismatch caches UnsupportedCached"
    }
    finally {
        Disable-SmuSimulation
    }

    # 6. SmuCtl bench --windows 3 emits QueryThreadCycleTime residency & SMT contention metadata cleanly (portable across all CPUs & CI VMs)
    Assert-True (
        ($null -ne $benchWinJson.contendedWindows) -and ($null -ne $benchWinJson.allWindowsContended) -and
        ($null -ne $benchWinJson.windowMetrics[0].threadCpuRatio) -and
        ($null -ne $benchWinJson.windowMetrics[0].contended) -and
        [double]$benchWinJson.windowMetrics[0].threadCpuRatio -gt 0.0 -and
        [double]$benchWinJson.windowMetrics[0].threadCpuRatio -le 1.0 -and
        [double]$benchWinJson.opsPerAperf -gt 0.0
    ) "v3.3.0D SmuCtl bench --windows 3 emits QueryThreadCycleTime residency & SMT contention metadata (ratio=$($benchWinJson.windowMetrics[0].threadCpuRatio), contended=$($benchWinJson.contendedWindows), opsPerAperf=$($benchWinJson.opsPerAperf))"

    # 7. Restore-TuningInterferenceGuard preserves tuning_service_guard.json when restore fails (does not lose user snapshot!)
    $failGuardDir = Join-Path $simV330Root 'guard_fail_preserve'
    $cfgFailGuard = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $failGuardDir
    Initialize-WorkingDirectories -Config $cfgFailGuard
    $gFailSnap = Suspend-TuningInterferenceGuard -Config $cfgFailGuard -OriginalFmaxMhz 5950 -DryRun `
        -MockVcacheExisted $false -MockVcacheRunning $false -MockSchemeGuid '00000000-0000-0000-0000-000000000000' `
        -MockCpMinCoresAc 100 -MockCpMinCores1Ac 0
    $gFailRest = Restore-TuningInterferenceGuard -Config $cfgFailGuard
    $guardPreservedOnFail = Test-Path -Path $gFailSnap.GuardPath
    Assert-True ($gFailRest.HadGuard -and (-not $gFailRest.Restored) -and $guardPreservedOnFail) `
        "v3.3.0C Restore-TuningInterferenceGuard preserves tuning_service_guard.json when powercfg/SCM restore fails"

    # 8. Install-BootOverclock.ps1 generated Invoke-BootProfileSafe.ps1 uses MOVEFILE_WRITE_THROUGH & ConsoleCloseGuard restores tuning_service_guard.json
    $bootScriptSrc = Get-Content -Path (Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1') -Raw
    Assert-True (
        ($bootScriptSrc -match 'MOVEFILE_WRITE_THROUGH') -and ($bootScriptSrc -match 'MoveFileExW') -and
        ($orchSrc -match 'tuning_service_guard\.json' -and $orchSrc -match 'sc\.exe')
    ) "v3.3.0C/F Install-BootOverclock.ps1 pre-commit guard uses MoveFileExW(MOVEFILE_WRITE_THROUGH) and ConsoleCloseGuard restores tuning_service_guard.json"

    # 9. Backward-compatible resume of a Phase 4 v3.2.1 PAUSED Dual-CCD 9950X3D state matching real host shape (CCD0 verified -29, Core 6 queued at -15 with failedOffsets)
    $resumeP4Dir = Join-Path $simV330Root 'resume_v321_phase4_9950x3d'
    $resumeP4StateDir = Join-Path $resumeP4Dir 'state'
    New-Item -ItemType Directory -Force -Path $resumeP4StateDir | Out-Null
    $p4Cores = [ordered]@{}
    for ($ci = 0; $ci -lt 12; $ci++) {
        $ccdC = if ($ci -lt 6) { 0 } else { 1 }
        $slotC = if ($ci -lt 6) { $ci } else { $ci - 6 }
        $doneP4 = ($ci -lt 6)
        $apicBase = ($ccdC * 16) + ($slotC * 2)
        $p4Cores["$ci"] = [ordered]@{
            logicalCore = $ci; physicalSlot = (($ccdC * 8) + $slotC); ccd = $ccdC; ccx = $ccdC; apicIds = @($apicBase, ($apicBase + 1))
            cppcPerfRank = if ($ci -eq 6 -or $ci -eq 7) { 236 } else { 200 - $ci * 4 }; initialCoOffset = 0
            bsFailBound = -41; bsPassBound = -35; bsSeedOffset = $null; bsInitialized = $true; bsZeroVerified = $true; bsPassVerified = $true; bsFailWasHard = $false
            bsDone = $true; roughLimit = if ($doneP4) { -40 } else { -31 }
            perfCurveDone = $true; perfCurve = @(); perfKnee = if ($doneP4) { -40 } else { -31 }
            deepCandidate = if ($doneP4) { -29 } elseif ($ci -eq 6) { -15 } else { -31 }
            deepStageIdx = if ($doneP4) { 5 } else { 0 }; lastFailedStageIdx = if ($ci -eq 6) { 1 } else { -1 }
            stageOrder = if ($ci -eq 6) { @(1, 0, 2, 3, 4) } else { @(0, 1, 2, 3, 4) }
            completedStageNames = if ($doneP4) { @('yCruncher-Kagari-AVX2','yCruncher-Kizuna-AVX512','Prime95-SSE-Huge','Prime95-AVX2-Small','Transient-CState-Pulse') } else { @() }
            fastScreenPassedForCo = $null; canaryPassedForCo = if ($doneP4) { -29 } else { $null }
            deepDone = $doneP4; deepIsolatedLimit = if ($doneP4) { -29 } else { $null }
            combinedCandidate = if ($doneP4) { -29 } else { $null }; combinedLimit = $null; discoveredFinalCo = $null; userAdjustCo = 0; finalRecommendedCo = $null
            hardCrashes = if ($ci -eq 6) { 4 } else { 0 }; softErrors = if ($ci -eq 6) { 1 } else { 0 }; consecutiveCrashes = if ($ci -eq 6) { 2 } else { 0 }
            failedOffsets = if ($ci -eq 6) { @(-40, -33, -31, -21, -19) } else { @() }
        }
    }
    $p4LegacyState = [ordered]@{
        schemaVersion = 2; status = 'PAUSED'; profileName = 'Standard'; safetyBufferCo = 2; userSafetyAddCo = 0; bclkMhz = 100.0
        includeCinebench = $false; startFromCurrentCo = $false; simulated = $true
        startedUtc = [DateTime]::UtcNow.AddHours(-2).ToString('O'); attemptStartedUtc = [DateTime]::UtcNow.AddHours(-2).ToString('O'); updatedUtc = [DateTime]::UtcNow.AddMinutes(-5).ToString('O')
        currentPhase = 'Phase4_DeepIsolated'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 9 9950X3D 12-Core Processor [SIMULATED]'; codeName = 'GraniteRidge'; cpuid = '0x00B40F40'
            smuVersion = '98.87.0'; smuType = 'TYPE_CPU4'; mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'
            biosVersion = '2604'; agesaVersion = 'V9 ComboAm5PI 1.3.0.1f Patch A'; ccds = 2; isX3d = $true; archGeneration = 'Zen5'
            recommendedMaxTempC = 90.0; effectiveMaxTempC = 90.0; apicToCoreMap = @{}; physicalCores = 12; logicalThreads = 24; threadsPerCore = 2
            initialFmaxMhz = 5950; bclkMhz = 100.0; truePeakFmaxMhz = 5950; fusedPowerLimitW = 225; configuredPowerLimitW = 170
            curveShaper = [ordered]@{ supported = $true; hasNonZero = $false; tiers = @() }; hasNonZeroInitialCo = $false; coMin = -40; coMax = 5
        }
        baseline = [ordered]@{ allCoreBench = [ordered]@{ totalScoreOpsPerSec = 70000.0; peakTempC = 72.0 }; ycruncherMulti = [ordered]@{ computeTimeSec = 5.0; peakTempC = 70.0 }; ycruncherSingle = [ordered]@{ computeTimeSec = 3.0; peakTempC = 65.0 }; perCoreBench = [ordered]@{} }
        pboSweepRuns = @()
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950; fmaxSteppedDown = $false; scalar = 1 }
        cores = $p4Cores
        combined = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = $false }
        curveShaper = [ordered]@{ supported = $true; probeVerified = $false; done = $false; tuned = $false; skippedReason = ''; spec = ''; highFreqRaw = 0; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0; highBandDone = $false; maxBandDone = $false }
        soak = [ordered]@{ cleanSecondsElapsed = 0.0; cycleIdx = 0; adjustments = 0; done = $false }
        finalBench = $null; activeTest = $null; crashHistory = @(); rebootInjected = $false
    }
    Save-JsonAtomic -Path (Join-Path $resumeP4StateDir 'state.json') -Data $p4LegacyState
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Standard -Resume -Simulate `
        -SimIsX3d -SimDualCcd -SimArchGeneration Zen5 -SimInitialFmaxMhz 5950 `
        -RuntimeRootOverride $resumeP4Dir *> $null
    $resP4Exit = $LASTEXITCODE
    $resP4State = Read-JsonShared -Path (Join-Path $resumeP4StateDir 'state.json') -AsHashtable
    $resP4Events = @(Get-Content -Path (Join-Path $resumeP4Dir 'logs\events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    $p4C0Stages = @($resP4Events | Where-Object { $_.phase -eq 'Phase4_DeepIsolated' -and $_.eventType -eq 'GAUNTLET_STAGE' -and $_.message -match '^Core 0 ' }).Count
    $p4C6Final = [int]$resP4State['cores']['6']['finalRecommendedCo']
    $p4CsHigh = [int]$resP4State['curveShaper']['highFreqFinal']
    $p4CsMax  = [int]$resP4State['curveShaper']['maxFreqFinal']
    # Per-core Curve Shaper invariant must hold for Core 6 (maxFailed = -19, safetyBuffer = 3 => safeFloor = -15 => finalCo + CS >= -15!)
    $p4CsInvariantOk = (($p4C6Final + $p4CsHigh) -ge -15) -and (($p4C6Final + $p4CsMax) -ge -15)
    Assert-True (
        $resP4Exit -eq 0 -and $p4C0Stages -eq 0 -and
        $resP4State['status'] -eq 'COMPLETED' -and
        [int]$resP4State['safetyBufferCo'] -eq 3 -and
        [int]$resP4State['cores']['0']['deepIsolatedLimit'] -eq -29 -and
        $p4C6Final -ge -15 -and $p4CsInvariantOk
    ) "v3.3.0 Phase 4 PAUSED v3.2.1 9950X3D resume preserves CCD0 (-29, 0 re-runs), resumes Core 6 at -15, upgrades safetyBuffer -> +3, and enforces per-core CS invariant (C6=$p4C6Final, High=$p4CsHigh, Max=$p4CsMax)"

    # 10. Late-window post-stop $LiveErrorCheck after soft-landing termination in Wait-StressProcessWithWatchdog + Med/High/Max advisor copy check
    $lateErrDir = Join-Path $simV330Root 'late_live_err_check'
    $lateErrCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $lateErrDir
    Initialize-WorkingDirectories -Config $lateErrCfg
    $lateStdoutLog = Join-Path $lateErrDir 'late_window_stdout.log'
    $lateStderrLog = Join-Path $lateErrDir 'late_window_stderr.log'
    $lateReadyFile = Join-Path $lateErrDir 'child_ready.flag'
    $lateTriggerFile = Join-Path $lateErrDir 'after_first_poll.flag'
    $lateState = @{ softLandingRan = $false; softLandingUtc = $null; postCheckDelayMs = -1.0; procExitedAtPostCheck = $false; inLoopChecks = 0; postStopChecks = 0 }
    $lateProc = $null
    $cleanState = @{ softLandingRan = $false; procExitedAtPostCheck = $false; postStopChecks = 0 }
    $cleanProc = $null
    $natState = @{ postExitChecks = 0 }
    $natProc = $null
    $readSharedLog = {
        param([string]$p)
        if (-not (Test-Path -Path $p)) { return '' }
        try {
            $fs = [System.IO.FileStream]::new($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try { $sr = [System.IO.StreamReader]::new($fs); return $sr.ReadToEnd() } finally { $fs.Dispose() }
        } catch { return '' }
    }
    try {
        Initialize-SmuSimulation -IsX3d -DualCcd -ArchGeneration Zen5 -InitialFmaxMhz 5950
        # 10a: Real child process writes late-window error to redirected stdout AFTER first in-loop poll and stays alive until soft-landing Kill($true)
        $lateChildCode = @"
Set-Content -Path '$($lateReadyFile -replace "'","''")' -Value 'ready' -Encoding ascii
while (-not (Test-Path -Path '$($lateTriggerFile -replace "'","''")')) { Start-Sleep -Milliseconds 30 }
[Console]::Out.WriteLine('Hardware Error: late-window mismatch flushed to stdout')
[Console]::Out.Flush()
Start-Sleep -Seconds 30
"@
        $lateChildEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($lateChildCode))
        $lateProc = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-EncodedCommand', $lateChildEnc) `
            -RedirectStandardOutput $lateStdoutLog -RedirectStandardError $lateStderrLog -NoNewWindow -PassThru
        $readyDeadline = [DateTime]::UtcNow.AddSeconds(10)
        while ((-not (Test-Path -Path $lateReadyFile)) -and (-not $lateProc.HasExited) -and ([DateTime]::UtcNow -lt $readyDeadline)) {
            Start-Sleep -Milliseconds 40
        }
        $lateLiveCheck = {
            if ($lateState.softLandingRan) {
                $lateState.postStopChecks++
                $lateState.procExitedAtPostCheck = [bool]$lateProc.HasExited
                if ($null -ne $lateState.softLandingUtc) {
                    $lateState.postCheckDelayMs = ([DateTime]::UtcNow - $lateState.softLandingUtc).TotalMilliseconds
                }
            } else {
                $lateState.inLoopChecks++
                if (-not (Test-Path -Path $lateTriggerFile)) {
                    Set-Content -Path $lateTriggerFile -Value 'go' -Encoding ascii
                }
            }
            $txt = (& $readSharedLog $lateStdoutLog) + "`n" + (& $readSharedLog $lateStderrLog)
            if ($txt -match 'Hardware Error') { return "y-cruncher reported error: $($txt.Trim())" }
            return $null
        }
        $lateSoftLanding = {
            $lateState.softLandingRan = $true
            $lateState.softLandingUtc = [DateTime]::UtcNow
        }
        $lateWdRes = Wait-StressProcessWithWatchdog -Config $lateErrCfg -Process $lateProc -DurationSec 2 `
            -StartUtc ([DateTime]::UtcNow) -Phase 'Phase4_DeepIsolated' -TestName 'LateWindowErrorCheck' `
            -TargetCores @(0) -ThreadsPerCore 2 -PhysicalCores 12 `
            -LiveErrorCheck $lateLiveCheck -BeforeProcessTerminate $lateSoftLanding

        # 10b: Clean run with soft-landing + whitespace-only post-stop $LiveErrorCheck stays PASS and runs after exit
        $cleanProc = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 30') -PassThru -WindowStyle Hidden
        $cleanLiveCheck = {
            if ($cleanState.softLandingRan) {
                $cleanState.postStopChecks++
                $cleanState.procExitedAtPostCheck = [bool]$cleanProc.HasExited
                return '   '
            }
            return $null
        }
        $cleanSoftLanding = { $cleanState.softLandingRan = $true }
        $cleanWdRes = Wait-StressProcessWithWatchdog -Config $lateErrCfg -Process $cleanProc -DurationSec 2 `
            -StartUtc ([DateTime]::UtcNow) -Phase 'Phase4_DeepIsolated' -TestName 'LateWindowCleanCheck' `
            -TargetCores @(0) -ThreadsPerCore 2 -PhysicalCores 12 `
            -LiveErrorCheck $cleanLiveCheck -BeforeProcessTerminate $cleanSoftLanding

        # 10c: Natural exit (-ExpectNaturalExit) runs post-exit $LiveErrorCheck exactly once (no duplicate post-loop check)
        $natProc = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Milliseconds 150; exit 0') -PassThru -WindowStyle Hidden
        $natLiveCheck = {
            if ($natProc.HasExited) { $natState.postExitChecks++ }
            return $null
        }
        $natWdRes = Wait-StressProcessWithWatchdog -Config $lateErrCfg -Process $natProc -DurationSec 5 `
            -StartUtc ([DateTime]::UtcNow) -Phase 'Phase4_DeepIsolated' -TestName 'NaturalExitSinglePostCheck' `
            -TargetCores @(0) -ThreadsPerCore 2 -PhysicalCores 12 `
            -ExpectNaturalExit -LiveErrorCheck $natLiveCheck

        $advCsOpp = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
            -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
            -CurveShaperSupported $true -CurveShaperHasNonZero $false -SkipLiveSystemQueries
        $advCsAct = Get-Am5HardwareAdvisorReport -CpuName 'AMD Ryzen 9 9950X3D 16-Core Processor' -ArchGeneration 'Zen5' -IsX3d $true -Ccds 2 `
            -MbVendor 'ASUSTeK COMPUTER INC.' -MbName 'ROG STRIX X870E-E GAMING WIFI' -BclkMhz 100.0 `
            -CurveShaperSupported $true -CurveShaperHasNonZero $true -SkipLiveSystemQueries

        Assert-True (
            $lateState.softLandingRan -and $lateState.inLoopChecks -eq 1 -and $lateState.postStopChecks -eq 1 -and
            $lateState.procExitedAtPostCheck -and $lateState.postCheckDelayMs -ge 120.0 -and
            $lateProc.HasExited -and (-not $lateWdRes.Passed) -and $lateWdRes.Status -eq 'CALC_ERROR' -and
            $lateWdRes.Reason -match 'late-window mismatch flushed to stdout' -and
            $cleanState.softLandingRan -and $cleanState.postStopChecks -eq 1 -and $cleanState.procExitedAtPostCheck -and
            $cleanProc.HasExited -and $cleanWdRes.Passed -and $cleanWdRes.Status -eq 'PASS' -and
            $natProc.HasExited -and $natWdRes.Passed -and $natWdRes.Status -eq 'PASS' -and $natState.postExitChecks -eq 1 -and
            ($advCsOpp.zen5CurveShaper.shortSummary -match 'Med/High/Max bands') -and
            ($advCsAct.zen5CurveShaper.actionHint -match 'Med/High/Max bands')
        ) "v3.3.0 Wait-StressProcessWithWatchdog post-stop LiveErrorCheck catches real redirected-stdout late-window CALC_ERROR after soft-landing stop (delay=$([Math]::Round($lateState.postCheckDelayMs,0))ms, exited=$($lateState.procExitedAtPostCheck)), ignores whitespace/keeps clean PASS, avoids duplicate natural-exit checks (natChecks=$($natState.postExitChecks)), and HardwareAdvisor reports Med/High/Max bands"
    }
    finally {
        Disable-SmuSimulation
        if ($null -ne $lateProc) {
            Stop-ProcessTreeSafe -Process $lateProc
            $lateProc.Dispose()
        }
        if ($null -ne $cleanProc) {
            Stop-ProcessTreeSafe -Process $cleanProc
            $cleanProc.Dispose()
        }
        if ($null -ne $natProc) {
            Stop-ProcessTreeSafe -Process $natProc
            $natProc.Dispose()
        }
    }

    # 11. Guardrail #2 Live SmuCtl.exe hold-c0 + bench --hold-event named-event C0 warm handoff & <200ms stop / parent-exit auto-termination
    $liveC0Scope = $null
    $liveParentProc = $null
    $orphanHoldProc = $null
    try {
        Disable-SmuSimulation
        $liveC0Scope = Start-C0WarmHandoffScope -Config $cfgV330 -Cores @(0) -MaxSec 30
        $c0ReadyOk = ($null -ne $liveC0Scope) -and (-not $liveC0Scope.Simulated) -and ($null -ne $liveC0Scope.Process) -and
                     (-not $liveC0Scope.Process.HasExited) -and $liveC0Scope.ReadyEvent.WaitOne(0) -and $liveC0Scope.HoldEvent.WaitOne(0)

        # Single-core bench --hold-event suspends hold-c0 after 25ms warmup and re-arms holdEvent in finally before unpinning
        $c0BenchRaw = & $cfg.Paths.SmuCtlExe bench --core 0 --duration-sec 1 --windows 3 --hold-event $liveC0Scope.HoldEventName 2>$null | Out-String
        $c0BenchExit = $LASTEXITCODE
        $c0BenchJson = $c0BenchRaw | ConvertFrom-Json
        $holdRearmedAfterSingle = ($null -ne $liveC0Scope.HoldEvent) -and $liveC0Scope.HoldEvent.WaitOne(0) -and (-not $liveC0Scope.Process.HasExited)

        # All-core bench --hold-event also resets & re-arms holdEvent cleanly
        $c0AllRaw = & $cfg.Paths.SmuCtlExe bench --all-cores --duration-sec 1 --hold-event $liveC0Scope.HoldEventName 2>$null | Out-String
        $c0AllExit = $LASTEXITCODE
        $c0AllJson = $c0AllRaw | ConvertFrom-Json
        $holdRearmedAfterAll = ($null -ne $liveC0Scope.HoldEvent) -and $liveC0Scope.HoldEvent.WaitOne(0) -and (-not $liveC0Scope.Process.HasExited)

        # Suspend -> verify holdEvent reset -> Stop -> verify < 200ms clean exit
        Suspend-C0WarmHandoffScope -Scope $liveC0Scope
        $holdResetWhileSusp = -not $liveC0Scope.HoldEvent.WaitOne(0)
        $c0ProcRef = $liveC0Scope.Process
        $stopSw = [System.Diagnostics.Stopwatch]::StartNew()
        Stop-C0WarmHandoffScope -Scope $liveC0Scope
        $stopSw.Stop()
        $liveC0Scope = $null
        $stopFastMs = $stopSw.Elapsed.TotalMilliseconds

        # Parent-exit orphan prevention: child pwsh launches hold-c0 with --parent-pid $PID and immediately exits; hold-c0 must auto-exit < 200ms!
        $orphanPidFile = Join-Path $simV330Root 'hold_c0_orphan.pid'
        $orphanEvBase = "Local\UndervoltyC0OrphanTest_${PID}_$([Guid]::NewGuid().ToString('N').Substring(0,8))"
        $orphanLauncherCode = @"
`$hEv = [System.Threading.EventWaitHandle]::new(`$true, [System.Threading.EventResetMode]::ManualReset, '$orphanEvBase')
`$rEv = [System.Threading.EventWaitHandle]::new(`$false, [System.Threading.EventResetMode]::ManualReset, '${orphanEvBase}_ready')
`$psi = [System.Diagnostics.ProcessStartInfo]::new()
`$psi.FileName = '$($cfg.Paths.SmuCtlExe -replace "'","''")'
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
foreach (`$a in @('hold-c0','--cores','0','--event','$orphanEvBase','--ready-event','${orphanEvBase}_ready','--parent-pid',"`$PID",'--max-sec','30')) { `$psi.ArgumentList.Add(`$a) }
`$hp = [System.Diagnostics.Process]::Start(`$psi)
[void]`$rEv.WaitOne(1500)
Set-Content -Path '$($orphanPidFile -replace "'","''")' -Value "`$(`$hp.Id)" -Encoding ascii
`$hEv.Dispose(); `$rEv.Dispose()
exit 0
"@
        $orphanEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($orphanLauncherCode))
        $liveParentProc = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-EncodedCommand', $orphanEnc) -PassThru -WindowStyle Hidden
        $liveParentProc.WaitForExit(10000) | Out-Null
        $parentExitSw = [System.Diagnostics.Stopwatch]::StartNew()
        $holdChildPid = if (Test-Path -Path $orphanPidFile) { [int]((Get-Content -Path $orphanPidFile -Raw).Trim()) } else { 0 }
        $orphanExitedFast = $false
        if ($holdChildPid -gt 0) {
            try {
                $orphanHoldProc = [System.Diagnostics.Process]::GetProcessById($holdChildPid)
                $orphanExitedFast = $orphanHoldProc.WaitForExit(200)
            }
            catch [System.ArgumentException] {
                $orphanExitedFast = $true
            }
        }
        $parentExitSw.Stop()

        Assert-True (
            $c0ReadyOk -and
            $c0BenchExit -eq 0 -and [bool]$c0BenchJson.ok -and [bool]$c0BenchJson.holdEventHandedOff -and [double]$c0BenchJson.opsPerAperf -gt 0.0 -and $holdRearmedAfterSingle -and
            $c0AllExit -eq 0 -and [bool]$c0AllJson.ok -and [bool]$c0AllJson.holdEventHandedOff -and $holdRearmedAfterAll -and
            $holdResetWhileSusp -and $stopFastMs -lt 200.0 -and
            $holdChildPid -gt 0 -and $orphanExitedFast
        ) "v3.3.0 Guardrail #2 Live SmuCtl hold-c0 + bench --hold-event ready/reset/re-arm succeeded (single & all-core), Stop exited in $([Math]::Round($stopFastMs,1))ms (<200ms), and parent-exit auto-terminated hold-c0 in $([Math]::Round($parentExitSw.Elapsed.TotalMilliseconds,1))ms (<200ms)"
    }
    finally {
        if ($null -ne $liveC0Scope) { try { Stop-C0WarmHandoffScope -Scope $liveC0Scope } catch {} }
        if ($null -ne $orphanHoldProc) { try { if (-not $orphanHoldProc.HasExited) { $orphanHoldProc.Kill($true) }; $orphanHoldProc.Dispose() } catch {} }
        if ($null -ne $liveParentProc) { try { if (-not $liveParentProc.HasExited) { $liveParentProc.Kill($true) }; $liveParentProc.Dispose() } catch {} }
    }

    # 12. Guardrail #2 Get-FmaxHandoffConfig decision matrix (Dual-CCD X3D & +200 MHz PBO skip; stock symmetric Zen 5 clamps)
    $fmaxCfgAst = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-FmaxHandoffConfig' }, $true)
    $fmaxMatrixScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
$($fmaxCfgAst.Extent.Text)
return [PSCustomObject]@{
    R9950Boost  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; isX3d = `$true;  archGeneration = 'Zen5'; ccds = 2; physicalCores = 16; initialFmaxMhz = 5950 }; pboEnvelope = @{ fmaxMhz = 5950; fmaxSteppedDown = `$false } }
    R9950Stock  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; isX3d = `$true;  archGeneration = 'Zen5'; ccds = 2; physicalCores = 16; initialFmaxMhz = 5750 }; pboEnvelope = @{ fmaxMhz = 5750; fmaxSteppedDown = `$false } }
    R9700Stock  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 7 9700X 8-Core Processor';    isX3d = `$false; archGeneration = 'Zen5'; ccds = 1; physicalCores = 8;  initialFmaxMhz = 5550 }; pboEnvelope = @{ fmaxMhz = 5550; fmaxSteppedDown = `$false } }
    R9700Boost  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 7 9700X 8-Core Processor';    isX3d = `$false; archGeneration = 'Zen5'; ccds = 1; physicalCores = 8;  initialFmaxMhz = 5750 }; pboEnvelope = @{ fmaxMhz = 5750; fmaxSteppedDown = `$false } }
    R9800Stock  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 7 9800X3D 8-Core Processor';  isX3d = `$true;  archGeneration = 'Zen5'; ccds = 1; physicalCores = 8;  initialFmaxMhz = 5250 }; pboEnvelope = @{ fmaxMhz = 5250; fmaxSteppedDown = `$false } }
    R9800Boost  = Get-FmaxHandoffConfig -State @{ hardware = @{ cpuName = 'AMD Ryzen 7 9800X3D 8-Core Processor';  isX3d = `$true;  archGeneration = 'Zen5'; ccds = 1; physicalCores = 8;  initialFmaxMhz = 5450 }; pboEnvelope = @{ fmaxMhz = 5450; fmaxSteppedDown = `$false } }
}
"@
    $fmMat = & ([scriptblock]::Create($fmaxMatrixScript)) $cfgV330
    Assert-True (
        (-not $fmMat.R9950Boost.Enabled) -and $fmMat.R9950Boost.Reason -eq 'dual_ccd_x3d_asymmetric_ceiling' -and
        (-not $fmMat.R9950Stock.Enabled) -and $fmMat.R9950Stock.Reason -eq 'dual_ccd_x3d_asymmetric_ceiling' -and
        $fmMat.R9700Stock.Enabled -and $fmMat.R9700Stock.ClampMhz -eq 3800 -and $fmMat.R9700Stock.OriginalFmaxMhz -eq 5550 -and
        (-not $fmMat.R9700Boost.Enabled) -and $fmMat.R9700Boost.Reason -eq 'pbo_boost_override_protected' -and
        $fmMat.R9800Stock.Enabled -and $fmMat.R9800Stock.ClampMhz -eq 3800 -and
        (-not $fmMat.R9800Boost.Enabled) -and $fmMat.R9800Boost.Reason -eq 'pbo_boost_override_protected'
    ) "v3.3.0 Guardrail #2 Get-FmaxHandoffConfig skips Dual-CCD X3D (9950X3D @ 5950 & 5750) and +200 MHz PBO boost (9700X @ 5750, 9800X3D @ 5450), while enabling stock symmetric Zen 5 (9700X @ 5550, 9800X3D @ 5250)"

    # 13. Guardrail #3 Stale tuning_service_guard.json power-cut self-heal in generated Invoke-BootProfileSafe.ps1 & Invoke-SelfHealStaleTuningGuardIfIdle
    $g3BootDir = Join-Path $simV330Root 'guard3_boot_heal'
    New-Item -ItemType Directory -Force -Path $g3BootDir | Out-Null
    $g3BootAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'scripts\Install-BootOverclock.ps1'), [ref]$null, [ref]$null)
    $g3WrFn = $g3BootAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-SafeBootWrapper' }, $true)
    $g3Apply = Join-Path $g3BootDir 'Dummy-Apply.ps1'
    $g3Wrap  = Join-Path $g3BootDir 'Invoke-BootProfileSafe.ps1'
    $g3Guard = Join-Path $g3BootDir 'boot_apply_guard.json'
    $g3Log   = Join-Path $g3BootDir 'boot_apply.log'
    $g3StatePath = Join-Path $g3BootDir 'state.json'
    $g3TuningGuard = Join-Path $g3BootDir 'tuning_service_guard.json'
    Set-Content -Path $g3Apply -Value 'exit 0' -Encoding utf8NoBOM
    & ([scriptblock]::Create($g3WrFn.Extent.Text + "`nWrite-SafeBootWrapper -TargetWrapperPath `$args[0] -TargetApplyScript `$args[1] -TargetGuardPath `$args[2] -TargetLogPath `$args[3] -WindowMinutes 1")) $g3Wrap $g3Apply $g3Guard $g3Log
    $g3WrapTxt = (Get-Content -Path $g3Wrap -Raw) -replace '\$guardSec\s*=\s*60', '$guardSec = 0'
    Set-Content -Path $g3Wrap -Value $g3WrapTxt -Encoding utf8NoBOM

    # 13a: state.json = RUNNING (<24h) -> Invoke-BootProfileSafe.ps1 exits early and leaves tuning_service_guard.json intact
    Save-JsonAtomic -Path $g3StatePath -Data ([ordered]@{ status = 'RUNNING'; updatedUtc = [DateTime]::UtcNow.ToString('O') })
    Save-JsonAtomic -Path $g3TuningGuard -Data ([ordered]@{ active = $true; vcacheExisted = $true; vcacheWasRunning = $true; powerSchemeGuid = '381b4222-f694-41f0-9685-ff5bb260df2e'; origCpMinCoresAc = 100; origCpMinCores1Ac = 0; originalFmaxMhz = $null })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $g3Wrap -SkipSystemTaskCheck -SkipEventLogForensics -DryRunGuardRestore *> $null
    $g3RunningKept = Test-Path -Path $g3TuningGuard

    # 13b: state.json = PAUSED -> Invoke-BootProfileSafe.ps1 self-heals guard, logs recovery, and deletes tuning_service_guard.json
    Save-JsonAtomic -Path $g3StatePath -Data ([ordered]@{ status = 'PAUSED'; updatedUtc = [DateTime]::UtcNow.ToString('O') })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $g3Wrap -SkipSystemTaskCheck -SkipEventLogForensics -DryRunGuardRestore *> $null
    $g3PausedDeleted = -not (Test-Path -Path $g3TuningGuard)
    $g3LogTxt1 = if (Test-Path -Path $g3Log) { Get-Content -Path $g3Log -Raw } else { '' }
    $g3LoggedHealed = ($g3LogTxt1 -match 'Self-healed stale tuning_service_guard\.json' -and $g3LogTxt1 -match 'parkingRestored=True' -and $g3LogTxt1 -match 'amd3dvcacheSvcStarted=True')

    # 13c: Failed restore (non-existent scheme GUID without DryRun) preserves tuning_service_guard.json intact
    Save-JsonAtomic -Path $g3TuningGuard -Data ([ordered]@{ active = $true; vcacheExisted = $false; vcacheWasRunning = $false; powerSchemeGuid = '00000000-0000-0000-0000-000000000000'; origCpMinCoresAc = 100; origCpMinCores1Ac = 0; originalFmaxMhz = $null })
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $g3Wrap -SkipSystemTaskCheck -SkipEventLogForensics *> $null
    $g3FailPreserved = Test-Path -Path $g3TuningGuard
    $g3LogTxt2 = if (Test-Path -Path $g3Log) { Get-Content -Path $g3Log -Raw } else { '' }
    $g3LoggedFail = ($g3LogTxt2 -match 'restore partially failed.*keeping guard file intact')

    # 13d: Invoke-SelfHealStaleTuningGuardIfIdle respects RUNNING state and heals PAUSED/missing state
    $g3IdleDir = Join-Path $simV330Root 'guard3_idle_heal'
    $g3IdleCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $g3IdleDir
    Initialize-WorkingDirectories -Config $g3IdleCfg
    $g3IdleSnap = Suspend-TuningInterferenceGuard -Config $g3IdleCfg -DryRun -MockVcacheExisted $true -MockVcacheRunning $true -MockCpMinCoresAc 100 -MockCpMinCores1Ac 0
    Save-JsonAtomic -Path $g3IdleCfg.Paths.StateFile -Data ([ordered]@{ status = 'RUNNING'; updatedUtc = [DateTime]::UtcNow.ToString('O') })
    $healWhileRun = Invoke-SelfHealStaleTuningGuardIfIdle -Config $g3IdleCfg -DryRun
    $stillPresentWhileRun = Test-Path -Path $g3IdleSnap.GuardPath
    Save-JsonAtomic -Path $g3IdleCfg.Paths.StateFile -Data ([ordered]@{ status = 'PAUSED'; updatedUtc = [DateTime]::UtcNow.ToString('O') })
    $healWhilePaused = Invoke-SelfHealStaleTuningGuardIfIdle -Config $g3IdleCfg -DryRun
    $removedWhilePaused = -not (Test-Path -Path $g3IdleSnap.GuardPath)

    Assert-True (
        $g3RunningKept -and $g3PausedDeleted -and $g3LoggedHealed -and $g3FailPreserved -and $g3LoggedFail -and
        ($null -eq $healWhileRun) -and $stillPresentWhileRun -and
        ($null -ne $healWhilePaused) -and $healWhilePaused.HadGuard -and $healWhilePaused.Restored -and $removedWhilePaused
    ) "v3.3.0 Guardrail #3 Invoke-BootProfileSafe.ps1 & Invoke-SelfHealStaleTuningGuardIfIdle skip RUNNING runs, self-heal & delete stale guard when PAUSED, and preserve guard intact on partial failure"

    # 14. Guardrail #4 Get-CurveShaperPerCoreCeilingCap dual pre-backoff/post-backoff invariants & strict negative failedOffsets filtering
    $g4TightRawCores = [ordered]@{ '0' = @{ finalRecommendedCo = -17; failedOffsets = @(-19) }; '1' = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $g4CapTight = Get-CurveShaperPerCoreCeilingCap -Cores $g4TightRawCores -SafetyBufferCo 3 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4HighBufCores = [ordered]@{ '0' = @{ finalRecommendedCo = -14; failedOffsets = @(-24) }; '1' = @{ finalRecommendedCo = -28; failedOffsets = @() } }
    $g4CapHighBuf = Get-CurveShaperPerCoreCeilingCap -Cores $g4HighBufCores -SafetyBufferCo 5 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4LowBufCores = [ordered]@{ '0' = @{ finalRecommendedCo = -14; failedOffsets = @(-21) }; '1' = @{ finalRecommendedCo = -28; failedOffsets = @() } }
    $g4CapLowBuf = Get-CurveShaperPerCoreCeilingCap -Cores $g4LowBufCores -SafetyBufferCo 2 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4CleanEmptyCores = [ordered]@{ '0' = @{ finalRecommendedCo = -30; failedOffsets = @() }; '1' = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $g4CapCleanEmpty = Get-CurveShaperPerCoreCeilingCap -Cores $g4CleanEmptyCores -SafetyBufferCo 3 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4NonNegFailCores = [ordered]@{ '0' = @{ finalRecommendedCo = -10; failedOffsets = @(0, -25) }; '1' = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $g4CapNonNegFail = Get-CurveShaperPerCoreCeilingCap -Cores $g4NonNegFailCores -SafetyBufferCo 3 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4QuantZeroCores = [ordered]@{ '0' = @{ finalRecommendedCo = -14; failedOffsets = @(-20) }; '1' = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $g4CapQuantZero = Get-CurveShaperPerCoreCeilingCap -Cores $g4QuantZeroCores -SafetyBufferCo 3 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g4ZeroFinalCores = [ordered]@{ '0' = @{ finalRecommendedCo = 0; failedOffsets = @(-5) }; '1' = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $g4CapZeroFinal = Get-CurveShaperPerCoreCeilingCap -Cores $g4ZeroFinalCores -SafetyBufferCo 3 -Ccds 2 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    Assert-True (
        $g4CapTight.EffectiveMaxNegHigh -eq 0 -and $g4CapTight.EffectiveMaxNegMax -eq 0 -and $g4CapTight.EffectiveMaxNegMed -eq -10 -and
        $g4CapHighBuf.EffectiveMaxNegHigh -eq -7 -and $g4CapHighBuf.EffectiveMaxNegMax -eq -7 -and
        $g4CapLowBuf.EffectiveMaxNegHigh -eq -6 -and $g4CapLowBuf.EffectiveMaxNegMax -eq -6 -and
        ($null -eq $g4CapCleanEmpty.LimitingCore) -and $g4CapCleanEmpty.EffectiveMaxNegHigh -eq -6 -and $g4CapCleanEmpty.EffectiveMaxNegMax -eq -6 -and $g4CapCleanEmpty.EffectiveMaxNegMed -eq -10 -and
        $g4CapNonNegFail.EffectiveMaxNegHigh -eq 0 -and $g4CapNonNegFail.EffectiveMaxNegMax -eq 0 -and
        $g4CapQuantZero.EffectiveMaxNegHigh -eq 0 -and $g4CapQuantZero.EffectiveMaxNegMax -eq 0 -and
        $g4CapZeroFinal.EffectiveMaxNegHigh -eq 0 -and $g4CapZeroFinal.EffectiveMaxNegMax -eq 0 -and $g4CapZeroFinal.EffectiveMaxNegMed -eq 0
    ) "v3.3.0 Guardrail #4 Get-CurveShaperPerCoreCeilingCap enforces both live probeCap and post-backoff finalCap (safeBuf>backoff=-7, safeBuf<backoff=-6, 0-yield tight=-1->0 & quantized -5->0), handles empty failedOffsets cleanly (-6/-6/-10), and clamps non-negative failures/finalCo>=0 to 0"

    # 15. Live Resume-C0WarmHandoffScope respawn after --max-sec expiry, 0ms suspended CPU, proactive near-expiry recycle, and protected parent-pid handling
    $respScope = $null
    $nearScope = $null
    try {
        Disable-SmuSimulation
        $respScope = Start-C0WarmHandoffScope -Config $cfgV330 -Cores @(0) -MaxSec 1
        $respPid1 = if ($null -ne $respScope -and $null -ne $respScope.Process) { $respScope.Process.Id } else { -1 }
        Suspend-C0WarmHandoffScope -Scope $respScope
        Start-Sleep -Milliseconds 120
        $cpuA = $respScope.Process.TotalProcessorTime.TotalMilliseconds
        Start-Sleep -Milliseconds 350
        $cpuB = $respScope.Process.TotalProcessorTime.TotalMilliseconds
        $suspCpuDeltaMs = $cpuB - $cpuA
        $waitExpSw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($waitExpSw.ElapsedMilliseconds -lt 1500 -and (-not $respScope.Process.HasExited)) { Start-Sleep -Milliseconds 50 }
        $expiredAtMax = $respScope.Process.HasExited
        Resume-C0WarmHandoffScope -Scope $respScope -SettleMs 20
        $respPid2 = if ($null -ne $respScope.Process) { $respScope.Process.Id } else { -1 }
        $respAlive2 = ($null -ne $respScope.Process) -and (-not $respScope.Process.HasExited)
        $respReady2 = ($null -ne $respScope.ReadyEvent) -and $respScope.ReadyEvent.WaitOne(0)
        Start-Sleep -Milliseconds 80
        $respCpuSpinMs = if ($respAlive2) { $respScope.Process.TotalProcessorTime.TotalMilliseconds } else { 0.0 }
        Stop-C0WarmHandoffScope -Scope $respScope
        $respStoppedClean = $respScope.Stopped -and ($null -eq $respScope.Process) -and ($null -eq $respScope.HoldEvent)
        $respScope = $null

        # Proactive near-expiry recycle (MaxSec=180, simulated StartedUtc=-175s -> recycles fresh PID before expiry)
        $nearScope = Start-C0WarmHandoffScope -Config $cfgV330 -Cores @(0) -MaxSec 180
        $nearPid1 = $nearScope.Process.Id
        $nearScope.StartedUtc = [DateTime]::UtcNow.AddSeconds(-175)
        Resume-C0WarmHandoffScope -Scope $nearScope -SettleMs 10
        $nearPid2 = if ($null -ne $nearScope.Process) { $nearScope.Process.Id } else { -1 }
        $nearRecycledOk = ($nearPid2 -gt 0 -and $nearPid2 -ne $nearPid1 -and (-not $nearScope.Process.HasExited) -and $nearScope.ReadyEvent.WaitOne(0))
        Stop-C0WarmHandoffScope -Scope $nearScope
        $nearScope = $null

        # Protected alive parent PID (PID 4 System, ERROR_ACCESS_DENIED) must NOT falsely report parent_already_exited
        $p4EvName = "Local\UndervoltyPid4Test_${PID}_$([Guid]::NewGuid().ToString('N').Substring(0,8))"
        $p4Ev = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $p4EvName)
        try {
            $p4Json = ((& $cfg.Paths.SmuCtlExe hold-c0 --cores 0 --event $p4EvName --parent-pid 4 --max-sec 1 2>$null | Out-String) | ConvertFrom-Json)
            $p4ExitCode = $LASTEXITCODE
        }
        finally {
            $p4Ev.Dispose()
        }

        Assert-True (
            $respPid1 -gt 0 -and $suspCpuDeltaMs -le 5.0 -and $expiredAtMax -and
            $respPid2 -gt 0 -and $respPid2 -ne $respPid1 -and $respAlive2 -and $respReady2 -and $respCpuSpinMs -gt 10.0 -and $respStoppedClean -and
            $nearRecycledOk -and
            $p4ExitCode -eq 0 -and [string]$p4Json.exitReason -eq 'max_sec' -and [double]$p4Json.elapsedSec -ge 0.8
        ) "v3.3.0 Guardrail #2 Live C0 warm-handoff respawn after --max-sec (suspCpu=$([Math]::Round($suspCpuDeltaMs,2))ms, pid $respPid1->$respPid2, spin=$([Math]::Round($respCpuSpinMs,1))ms), proactive near-expiry recycle, and protected parent-pid=4 alive check all succeeded"
    }
    finally {
        if ($null -ne $respScope) { try { Stop-C0WarmHandoffScope -Scope $respScope } catch {} }
        if ($null -ne $nearScope) { try { Stop-C0WarmHandoffScope -Scope $nearScope } catch {} }
    }

    # 16. Live Wait-StressProcessWithWatchdog + C0HandoffScope ordering (normal stop, early <200ms crash, mid-run crash) & Invoke-CoreMicroBenchCanary stop.requested zero-gap re-arm
    $wfC0Scope = $null
    $wfProc1 = $null
    $wfProc2 = $null
    $wfProc3 = $null
    $wfTmpDir = Join-Path $simV330Root 'live_c0_handoff_order'
    try {
        Disable-SmuSimulation
        $wfCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $wfTmpDir
        Initialize-WorkingDirectories -Config $wfCfg
        $wfC0Scope = Start-C0WarmHandoffScope -Config $wfCfg -Cores @(0) -MaxSec 60

        # 16a: Normal duration completion -> suspended at 200ms, BeforeProcessTerminate re-arms HoldEvent BEFORE child is killed
        $wfProc1 = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 20') -PassThru -WindowStyle Hidden
        $swW1 = [System.Diagnostics.Stopwatch]::StartNew()
        while ($swW1.ElapsedMilliseconds -lt 200 -and (-not $wfProc1.HasExited)) { Start-Sleep -Milliseconds 25 }
        if (-not $wfProc1.HasExited) { Suspend-C0WarmHandoffScope -Scope $wfC0Scope }
        $wf1SuspOk = (-not $wfC0Scope.HoldEvent.WaitOne(0)) -and $wfC0Scope.Suspended
        $wf1ArmedBeforeKill = $false
        $wf1Hook = {
            Resume-C0WarmHandoffScope -Scope $wfC0Scope -SettleMs 20
            if ($wfC0Scope.HoldEvent.WaitOne(0) -and (-not $wfProc1.HasExited)) {
                $script:wf1ArmedBeforeKillLocal = $true
            }
        }
        $script:wf1ArmedBeforeKillLocal = $false
        $wf1Res = Wait-StressProcessWithWatchdog -Config $wfCfg -Process $wfProc1 -DurationSec 1 -StartUtc ([DateTime]::UtcNow) `
            -Phase 'Test' -TestName 'C0OrderNormal' -TargetCores @(0) -BeforeProcessTerminate $wf1Hook
        $wf1ArmedBeforeKill = [bool]$script:wf1ArmedBeforeKillLocal
        $wf1DoneOk = $wf1Res.Passed -and $wfProc1.HasExited -and $wfC0Scope.HoldEvent.WaitOne(0) -and (-not $wfC0Scope.Suspended)
        $wfProc1.Dispose(); $wfProc1 = $null

        # 16b: Early crash (<200ms) -> HoldEvent never suspended (stays armed throughout)
        $wfProc2 = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', 'exit 7') -PassThru -WindowStyle Hidden
        $swW2 = [System.Diagnostics.Stopwatch]::StartNew()
        while ($swW2.ElapsedMilliseconds -lt 200 -and (-not $wfProc2.HasExited)) { Start-Sleep -Milliseconds 25 }
        if (-not $wfProc2.HasExited) { Suspend-C0WarmHandoffScope -Scope $wfC0Scope }
        $wf2StayedArmed = $wfC0Scope.HoldEvent.WaitOne(0) -and (-not $wfC0Scope.Suspended)
        $wfProc2.WaitForExit(2000) | Out-Null; $wfProc2.Dispose(); $wfProc2 = $null

        # 16c: Mid-run crash (~400ms after suspend) -> finally re-arms HoldEvent cleanly
        $wfProc3 = Start-Process -FilePath (Resolve-PwshExecutable) -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Milliseconds 450; exit 9') -PassThru -WindowStyle Hidden
        $wf3SuspOk = $false
        try {
            $swW3 = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swW3.ElapsedMilliseconds -lt 200 -and (-not $wfProc3.HasExited)) { Start-Sleep -Milliseconds 25 }
            if (-not $wfProc3.HasExited) { Suspend-C0WarmHandoffScope -Scope $wfC0Scope }
            $wf3SuspOk = (-not $wfC0Scope.HoldEvent.WaitOne(0)) -and $wfC0Scope.Suspended
            $wf3Res = Wait-StressProcessWithWatchdog -Config $wfCfg -Process $wfProc3 -DurationSec 10 -StartUtc ([DateTime]::UtcNow) `
                -Phase 'Test' -TestName 'C0OrderMidCrash' -TargetCores @(0)
        }
        finally {
            if ($wfC0Scope.Suspended) { Resume-C0WarmHandoffScope -Scope $wfC0Scope -SettleMs 0 }
            Stop-ProcessTreeSafe -Process $wfProc3
            $wfProc3.Dispose(); $wfProc3 = $null
        }
        $wf3RearmedOk = ($wf3Res.Status -eq 'CALC_ERROR') -and $wfC0Scope.HoldEvent.WaitOne(0) -and (-not $wfC0Scope.Suspended)

        # 16d: Invoke-CoreMicroBenchCanary interrupted via stop.requested must re-arm HoldEvent BEFORE SmuCtl bench exits (zero C0 gap!)
        $canaryStopSentinel = Join-Path $wfCfg.Paths.StateDir 'stop.requested'
        $rsCanary = [runspacefactory]::CreateRunspace()
        $rsCanary.Open()
        $psCanary = [powershell]::Create()
        $psCanary.Runspace = $rsCanary
        [void]$psCanary.AddScript({
            param($evName, $sentinel, $holdPidVal)
            $ev = [System.Threading.EventWaitHandle]::OpenExisting($evName)
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                while ($sw.ElapsedMilliseconds -lt 5000 -and $ev.WaitOne(0)) { Start-Sleep -Milliseconds 5 }
                $benchP = Get-Process -Name 'SmuCtl' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $holdPidVal } | Select-Object -First 1
                $gapObserved = $false
                $benchFound = ($null -ne $benchP)
                if ($benchFound) {
                    Set-Content -Path $sentinel -Value 'stop' -Encoding ascii
                    $pollSw = [System.Diagnostics.Stopwatch]::StartNew()
                    while ($pollSw.ElapsedMilliseconds -lt 4000) {
                        $dead = $benchP.HasExited
                        $armed = $ev.WaitOne(0)
                        if ($dead -and (-not $armed)) { $gapObserved = $true; break }
                        if ($armed) { break }
                    }
                }
                return [PSCustomObject]@{ BenchFound = $benchFound; GapObserved = $gapObserved }
            }
            finally { $ev.Dispose() }
        }).AddArgument($wfC0Scope.HoldEventName).AddArgument($canaryStopSentinel).AddArgument($wfC0Scope.Process.Id)
        $arCanary = $psCanary.BeginInvoke()
        $wf4Res = Invoke-CoreMicroBenchCanary -Config $wfCfg -Core 0 -DurationSec 6 -Phase 'Test' -C0HandoffScope $wfC0Scope
        $wf4Probe = ($psCanary.EndInvoke($arCanary) | Select-Object -First 1)
        $psCanary.Dispose(); $rsCanary.Dispose()
        Remove-Item -Path $canaryStopSentinel -Force -ErrorAction SilentlyContinue

        Assert-True (
            $wf1SuspOk -and $wf1ArmedBeforeKill -and $wf1DoneOk -and
            $wf2StayedArmed -and
            $wf3SuspOk -and $wf3RearmedOk -and
            $wf4Res.Status -eq 'USER_STOP' -and $wf4Probe.BenchFound -and (-not $wf4Probe.GapObserved) -and $wfC0Scope.HoldEvent.WaitOne(0)
        ) "v3.3.0 Guardrail #2 Live C0 warm-handoff ordering verified: normal stop re-arms HoldEvent before worker kill, <200ms crash stays armed, mid-run crash re-arms in finally, and canary USER_STOP re-arms HoldEvent before bench exits (gap=$($wf4Probe.GapObserved))"
    }
    finally {
        if ($null -ne $wfProc1) { try { Stop-ProcessTreeSafe -Process $wfProc1; $wfProc1.Dispose() } catch {} }
        if ($null -ne $wfProc2) { try { Stop-ProcessTreeSafe -Process $wfProc2; $wfProc2.Dispose() } catch {} }
        if ($null -ne $wfProc3) { try { Stop-ProcessTreeSafe -Process $wfProc3; $wfProc3.Dispose() } catch {} }
        if ($null -ne $wfC0Scope) { try { Stop-C0WarmHandoffScope -Scope $wfC0Scope } catch {} }
    }

    # 17. Unattributed Phase 5 offset=0 CS ceiling clamp & custom fmaxClampUpperBoundMhz + SCM pending-state handling in tuning guard
    $g4UnattrZeroCores = [ordered]@{ '0' = @{ finalRecommendedCo = -14; failedOffsets = @() }; '1' = @{ finalRecommendedCo = -14; failedOffsets = @() } }
    $g4UnattrZeroHist = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = 0; reason = 'All-core stock reboot' } )
    $g4CapUnattrZero = Get-CurveShaperPerCoreCeilingCap -Cores $g4UnattrZeroCores -SafetyBufferCo 3 -Ccds 2 -CrashHistory $g4UnattrZeroHist -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    $g3CustomDir = Join-Path $simV330Root 'guard3_custom_clamp'
    $g3CustomCfg = Get-UndervoltConfig -ProfileName Standard -RuntimeRootOverride $g3CustomDir
    Initialize-WorkingDirectories -Config $g3CustomCfg
    $g3CustomCfg.Safety.fmaxHandoffClampMhz = 4100
    $g3CustomSnap = Suspend-TuningInterferenceGuard -Config $g3CustomCfg -DryRun -OriginalFmaxMhz 5550 -MockVcacheExisted $true -MockVcacheRunning $true -MockCpMinCoresAc 100 -MockCpMinCores1Ac 0
    $g3CustomJson = Read-JsonShared -Path $g3CustomSnap.GuardPath -AsHashtable
    $g3WrapSourceTxt = Get-Content -Path $g3Wrap -Raw

    Assert-True (
        $g4CapUnattrZero.EffectiveMaxNegHigh -eq 0 -and $g4CapUnattrZero.EffectiveMaxNegMax -eq 0 -and
        [int]$g3CustomJson['fmaxClampUpperBoundMhz'] -eq 4200 -and
        ($g3WrapSourceTxt -match 'fmaxClampUpperBoundMhz') -and
        ($g3WrapSourceTxt -match 'StartPending') -and ($g3WrapSourceTxt -match 'Resume-Service')
    ) "v3.3.0 Guardrails #3/#4: unattributed Phase 5 offset=0 crash clamps High/Max CS to 0, tuning_service_guard.json persists custom fmaxClampUpperBoundMhz=4200, and generated Invoke-BootProfileSafe.ps1 reads fmaxClampUpperBoundMhz and handles StartPending/Paused SCM states"

    # 18. USB Parity Port: Zen 5 Komari binary resolution, BKT #2 default, ANSI stripping, FailedSubtest extraction, & -ShortBisectFloor
    $komariDir = Join-Path $simV330Root 'fake_ycruncher'
    $komariBin = Join-Path $komariDir 'Binaries'
    New-Item -ItemType Directory -Force -Path $komariBin | Out-Null
    $fKomari = Join-Path $komariBin '24-ZN5 ~ Komari.exe'
    $fKizuna = Join-Path $komariBin '22-ZN4 ~ Kizuna.exe'
    $fKagari = Join-Path $komariBin '19-ZN2 ~ Kagari.exe'
    $fYcMain = Join-Path $komariDir 'y-cruncher.exe'
    Set-Content -Path $fKomari -Value 'stub' -Encoding ascii
    Set-Content -Path $fKizuna -Value 'stub' -Encoding ascii
    Set-Content -Path $fKagari -Value 'stub' -Encoding ascii
    Set-Content -Path $fYcMain -Value 'stub' -Encoding ascii
    $fakeYcCfg = [PSCustomObject]@{ Paths = [PSCustomObject]@{ YCruncherBin = $komariBin; YCruncherExe = $fYcMain } }

    $resKomariExplicit = Resolve-YCruncherBinaryPath -Config $fakeYcCfg -BinaryProfile Komari
    $resAutoZen5       = Resolve-YCruncherBinaryPath -Config $fakeYcCfg -BinaryProfile Auto -ArchGeneration 'Zen5'
    $resAutoZen4       = Resolve-YCruncherBinaryPath -Config $fakeYcCfg -BinaryProfile Auto -ArchGeneration 'Zen4'
    $resAutoUnset      = Resolve-YCruncherBinaryPath -Config $fakeYcCfg -BinaryProfile Auto
    Remove-Item -Path $fKomari -Force
    $resKomariFallback = Resolve-YCruncherBinaryPath -Config $fakeYcCfg -BinaryProfile Komari

    $ycCmdMeta = Get-Command Invoke-YCruncherStress
    $ycValidateAttr = @($ycCmdMeta.Parameters['BinaryProfile'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } | Select-Object -First 1)
    $hasKomariSet = ($null -ne $ycValidateAttr) -and ($ycValidateAttr.ValidValues -contains 'Komari') -and ($ycValidateAttr.ValidValues -contains 'Auto')
    $hasShortBisectParam = $ycCmdMeta.Parameters.ContainsKey('ShortBisectFloor')
    $ycDefaultTestsOk = ($ycRunnerSrc -match "\`$Tests\s*=\s*@\('VT3',\s*'BKT',\s*'N63',\s*'BBP'\)")
    $ycBothFloorsOk = ($ycRunnerSrc -match '\[Math\]::Max\(4,\s*\[int\]\[Math\]::Floor\(\$DurationSec') -and ($ycRunnerSrc -match '\[Math\]::Max\(8,\s*\[int\]\[Math\]::Floor\(\$DurationSec')

    $esc = [char]27
    $ansiSample = "${esc}[36mVT3 Pass: 1 Fail: 0${esc}[0m`n${esc}[1;33mRunning BKT${esc}[0m`n${esc}[1;31mAlgorithmFailedException: Checksum Mismatch${esc}[0m"
    $strippedAnsi = Remove-AnsiEscapeCodes -Text $ansiSample
    $detSubBkt = Get-YCruncherFailingSubtest -Text $ansiSample
    $detSubN63 = Get-YCruncherFailingSubtest -Text "${esc}[31mError(s) encountered in test: N63${esc}[0m"
    $detSubVst = Get-YCruncherFailingSubtest -Text "Starting VST`nHardware Error detected"

    Assert-True (
        $resKomariExplicit -eq $fKomari -and $resAutoZen5 -eq $fKomari -and $resAutoZen4 -eq $fKizuna -and
        $resAutoUnset -eq $fKomari -and $resKomariFallback -eq $fKizuna -and
        $hasKomariSet -and $hasShortBisectParam -and $ycDefaultTestsOk -and $ycBothFloorsOk -and
        ($strippedAnsi -notmatch '\x1B\[') -and ($strippedAnsi -match 'AlgorithmFailedException') -and
        $detSubBkt -eq 'BKT' -and $detSubN63 -eq 'N63' -and $detSubVst -eq 'VST'
    ) "USB Parity #1: Komari/Auto binary selection (Zen5->Komari, Zen4->Kizuna, fallback->Kizuna), BKT #2 default, ANSI CSI stripping, FailedSubtest extraction (BKT/N63/VST), & opt-in -ShortBisectFloor (4s/8s) verified"

    # 19. USB Parity Port: SmuCtl hold-c0 --max-sec 0 (unlimited until --stop-file), Start-C0WarmHandoffScope MaxSec=0 default, SmuCtl bench peakEffectiveMhz/loadVidV & SMN fuse topology markers
    $stopFlag19 = Join-Path $simV330Root "holdc0_stop_$PID.flag"
    Remove-Item -Path $stopFlag19 -Force -ErrorAction SilentlyContinue
    $psi19 = [System.Diagnostics.ProcessStartInfo]::new($cfg.Paths.SmuCtlExe)
    $psi19.UseShellExecute = $false
    $psi19.CreateNoWindow = $true
    $psi19.RedirectStandardOutput = $true
    foreach ($tok in @('hold-c0', '--cores', '0', '--max-sec', '0', '--stop-file', $stopFlag19, '--parent-pid', "$PID")) {
        $psi19.ArgumentList.Add($tok)
    }
    $proc19 = [System.Diagnostics.Process]::Start($psi19)
    $outTask19 = $proc19.StandardOutput.ReadToEndAsync()
    $aliveAt350ms = $false
    $exitedOnStop = $false
    $json19 = $null
    try {
        Start-Sleep -Milliseconds 350
        $aliveAt350ms = (-not $proc19.HasExited)
        Set-Content -Path $stopFlag19 -Value 'stop' -Encoding ascii
        $exitedOnStop = $proc19.WaitForExit(1500)
        if ($exitedOnStop -and $outTask19.Wait(1000)) {
            $json19 = ($outTask19.Result | ConvertFrom-Json)
        }
    }
    finally {
        if (-not $proc19.HasExited) { try { $proc19.Kill($true) } catch {} }
        $proc19.Dispose()
        Remove-Item -Path $stopFlag19 -Force -ErrorAction SilentlyContinue
    }
    $c0ScopeDefMax = [int](Get-Command Start-C0WarmHandoffScope).Parameters['MaxSec'].Aliases.Contains('MaxSeconds')
    $simScopeDef0 = $null
    try {
        Initialize-SmuSimulation -ArchGeneration Zen5
        $simScopeDef0 = Start-C0WarmHandoffScope -Config $cfgV330 -Cores @(0)
        $simScopeMax0 = ($null -ne $simScopeDef0) -and ([int]$simScopeDef0.MaxSec -eq 0)
        Stop-C0WarmHandoffScope -Scope $simScopeDef0
    }
    finally {
        Disable-SmuSimulation
    }
    $bench19 = ((& $cfg.Paths.SmuCtlExe bench --core 0 --duration-sec 1 2>$null | Out-String) | ConvertFrom-Json)
    $smuProgSrc = Get-Content -Path (Join-Path $repoRoot 'src\SmuCtl\Program.cs') -Raw
    $smnFuseMarkersOk = ($smuProgSrc -match '0x0005D3BC') -and ($smuProgSrc -match '0x30081CD0') -and ($smuProgSrc -match '0x304A03DC') -and ($smuProgSrc -match '0x0005D528') -and ($smuProgSrc -match 'smn_fuses\+x2apic') -and ($smuProgSrc -match 'topologySource')
    Assert-True (
        $aliveAt350ms -and $exitedOnStop -and $null -ne $json19 -and $json19.ok -and ([int]$json19.maxSec -eq 0) -and ([string]$json19.exitReason -eq 'stop_file') -and
        $c0ScopeDefMax -and $simScopeMax0 -and
        $null -ne $bench19 -and $bench19.ok -and ($null -ne $bench19.PSObject.Properties['peakEffectiveMhz']) -and ([double]$bench19.peakEffectiveMhz -gt 0.0) -and ($null -ne $bench19.PSObject.Properties['loadVidV']) -and
        $smnFuseMarkersOk
    ) "USB Parity #2: SmuCtl hold-c0 --max-sec 0 (unlimited until --stop-file), Start-C0WarmHandoffScope MaxSec=0 default, SmuCtl bench peakEffectiveMhz/loadVidV, and SMN die-harvesting fuse topology helper verified"

    # 20. USB Parity Port: Phase 7 Cool-First 1T top-CPPC core selection, tied-#1/deepest secondary candidates, and 1T-before-AllCore ordering
    $selTopAst = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Select-TopBoostCore' }, $true)
    $selPkAst  = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Select-PeakBoostCandidateCores' }, $true)
    $benchSuiteAst = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-VerificationBenchmarkSuite' }, $true)
    $p7SelScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$Simulate = `$true
`$IncludeCinebench = `$false
`$script:BenchCallOrder = [System.Collections.Generic.List[string]]::new()
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level = 'INFO', `$Message = '', `$Data = `$null) }
function Invoke-PerCoreMicroBench {
    param(`$Config, [int]`$Core, [int]`$DurationSec = 5)
    `$script:BenchCallOrder.Add("1T:C`$Core")
    `$pk = if (`$Core -eq 9) { 5945.2 } elseif (`$Core -eq 8) { 5912.0 } else { 5710.0 }
    return [PSCustomObject]@{ Ok = `$true; Core = `$Core; ScoreOpsPerSec = 5100.0; ReportedMhz = `$pk; EffectiveMhz = (`$pk - 15.0); PeakEffectiveMhz = `$pk; StretchRatio = 0.997; TctlC = 58.0; LoadVidV = 1.245 }
}
function Invoke-AllCoreMicroBench {
    param(`$Config, [int]`$DurationSec = 8)
    `$script:BenchCallOrder.Add('ALL_CORE')
    return [PSCustomObject]@{ Ok = `$true; TotalScoreOpsPerSec = 76200.0; PeakTempC = 76.0; PerCoreOpsPerSec = @(4762.5); ChecksumValid = `$true; LoadVidV = 1.185 }
}
function Invoke-YCruncherBench {
    param(`$Config, [string]`$Digits = '250m', [switch]`$SingleCore, [int]`$Core = 0, [int]`$ThreadsPerCore = 2)
    if (`$SingleCore) { `$script:BenchCallOrder.Add("YC1T:C`$Core") } else { `$script:BenchCallOrder.Add('YCMC') }
    return [PSCustomObject]@{ Ok = `$true; Digits = `$Digits; SingleCore = [bool]`$SingleCore; ComputeTimeSec = 3.12; WallTimeSec = 3.20; PeakTempC = 64.0 }
}
$($selTopAst.Extent.Text)
$($selPkAst.Extent.Text)
$($benchSuiteAst.Extent.Text)

`$dualCores = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) {
    `$ccd = if (`$i -lt 8) { 0 } else { 1 }
    `$rk = if (`$i -eq 8 -or `$i -eq 9) { 236 } elseif (`$i -eq 12) { 220 } elseif (`$i -eq 0) { 216 } else { 190 - `$i }
    `$fco = if (`$i -eq 8) { -24 } elseif (`$i -eq 9) { -31 } elseif (`$i -eq 12) { -36 } else { -28 }
    `$dualCores["`$i"] = @{ logicalCore = `$i; ccd = `$ccd; cppcPerfRank = `$rk; finalRecommendedCo = `$fco }
}
`$stDual = @{
    currentPhase = 'Phase7_FinalBenchmarkAndReport'
    hardware = @{ physicalCores = 16; threadsPerCore = 2 }
    baseline = @{ loadVidV = 1.245 }
    cores = `$dualCores
}
`$topC = Select-TopBoostCore -State `$stDual
`$candC = @(Select-PeakBoostCandidateCores -State `$stDual -TopCore `$topC)

# Tie across CCDs (Core 0 ccd=0 cppc=236 vs Core 8 ccd=1 cppc=236) -> must tie-break to higher CCD (Core 8)!
`$stTieCcd = @{ cores = [ordered]@{ '0' = @{ logicalCore = 0; ccd = 0; cppcPerfRank = 236 }; '8' = @{ logicalCore = 8; ccd = 1; cppcPerfRank = 236 } } }
`$tieTop = Select-TopBoostCore -State `$stTieCcd

`$suiteOut = Invoke-VerificationBenchmarkSuite -State `$stDual -MicroBenchSec 2 -AllCoreBenchSec 2 -Label 'Final'
return [PSCustomObject]@{ Top = `$topC; Cands = `$candC; TieTop = `$tieTop; Order = `$script:BenchCallOrder.ToArray(); Suite = `$suiteOut }
"@
    $p7SelRes = & ([scriptblock]::Create($p7SelScript)) $cfgExpress
    $idx1tFirst = [Array]::IndexOf($p7SelRes.Order, '1T:C8')
    $idxYc1t    = [Array]::IndexOf($p7SelRes.Order, 'YC1T:C8')
    $idxAllCore = [Array]::IndexOf($p7SelRes.Order, 'ALL_CORE')
    Assert-True (
        $p7SelRes.Top -eq 8 -and $p7SelRes.TieTop -eq 8 -and
        $p7SelRes.Cands.Count -eq 2 -and $p7SelRes.Cands[0] -eq 9 -and $p7SelRes.Cands[1] -eq 12 -and
        $idx1tFirst -eq 0 -and $p7SelRes.Order[1] -eq '1T:C9' -and $p7SelRes.Order[2] -eq '1T:C12' -and
        $idxYc1t -gt $idx1tFirst -and $idxAllCore -gt $idxYc1t -and
        [int]$p7SelRes.Suite['topBoostCore'] -eq 8 -and
        [double]$p7SelRes.Suite['peakSingleCoreMhz'] -eq 5945.2 -and
        [int]$p7SelRes.Suite['peakSingleCoreIndex'] -eq 9 -and
        [double]$p7SelRes.Suite['loadVidV'] -eq 1.185 -and
        [double]$p7SelRes.Suite['loadVidDeltaMv'] -eq -60.0
    ) "USB Parity #3: Phase 7 Cool-First 1T selects top-CPPC core C8 (tie-break higher CCD), probes secondary candidates [C9,C12] before hot All-Core, fixes yC-1T to C8, and records peakSingleCoreMhz=5945.2, loadVidV=1.185, loadVidDeltaMv=-60.0 mV"

    # 21. USB Parity Port: Phase 5 Dual-CCD bisect (16 -> 8 -> 4 -> 2 -> 1), FailedSubtest BKT replay first with -ShortBisectFloor, single-core isolation
    $ccdGrpAst  = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-CcdCoreGroups' }, $true)
    $splitBisAst = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Split-Phase5BisectHalves' }, $true)
    $resHistAst = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-Phase5BisectResolvedCrashHistory' }, $true)
    $bisectAst  = $orchAst330.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Phase5BinaryBisect' }, $true)
    $bisectTestScript = @"
Set-StrictMode -Version Latest
`$cfg = `$args[0]
`$Simulate = `$true
`$script:BisectProbes = [System.Collections.Generic.List[object]]::new()
`$script:BackoffCalls = [System.Collections.Generic.List[object]]::new()
function Test-StopRequested { return `$false }
function Save-State { param(`$State) }
function Update-RunProgress { param(`$State, `$ActiveStageLabel) }
function Begin-GuardedTest { param(`$State, `$Phase, `$TestName, `$TargetCore = `$null, `$CandidateOffset = `$null, `$OffsetMap = `$null, `$StageCanonicalIdx = -1) }
function End-GuardedTest { param(`$State) }
function Get-ApicToCoreMap { param(`$State) return @{} }
function Get-EffectiveMaxTempC { param(`$State) return 90.0 }
function Get-FmaxHandoffConfig { param(`$State = `$null) return [PSCustomObject]@{ Enabled = `$false; ClampMhz = 0; OriginalFmaxMhz = 0 } }
function New-FmaxSoftLandingHook { param(`$State) return `$null }
function Release-FmaxHandoffClampSafe { param(`$State = `$null) }
function Start-C0WarmHandoffScope { param(`$Config, [int[]]`$Cores = @(), [switch]`$AllCores, [int]`$MaxSec = 0) return `$null }
function Stop-C0WarmHandoffScope { param(`$Scope) }
function Format-CoMapString { param(`$Map) return 'bisect' }
function Write-RunEvent { param(`$Config, `$Phase, `$EventType, `$Level = 'INFO', `$Message = '', `$Data = `$null) }
function Set-SmuCoMap { param(`$Config, `$OffsetMap, [int]`$ClampFmaxMhz = 0) return @{ ok = `$true } }
function Reset-SmuCo { param(`$Config, [int]`$ClampFmaxMhz = 0, [int]`$RestoreFmaxMhz = 0) return @{ ok = `$true } }
function Invoke-YCruncherStress {
    param(`$Config, [int[]]`$TargetCores, [int]`$DurationSec, `$BinaryProfile, [string[]]`$Tests, `$MemoryMB, `$ThreadsPerCore, `$PhysicalCores, `$ApicToCoreMap, `$EffectiveMaxTempC, `$Phase, `$CoMapStr, `$IsCombined, [switch]`$UseFmaxSoftLanding, `$BeforeProcessTerminate = `$null, `$C0HandoffScope = `$null, [switch]`$ShortBisectFloor)
    `$script:BisectProbes.Add([PSCustomObject]@{ Cores = @(`$TargetCores); FirstTest = `$Tests[0]; ShortFloor = [bool]`$ShortBisectFloor; Bin = `$BinaryProfile })
    `$hasCulprit = (`$TargetCores -contains 11)
    return [PSCustomObject]@{ Passed = (-not `$hasCulprit); Status = if (`$hasCulprit) { 'CALC_ERROR' } else { 'PASS' }; Reason = if (`$hasCulprit) { 'BKT error' } else { '' }; OffendingCore = -1; FailedSubtest = if (`$hasCulprit) { 'BKT' } else { '' } }
}
function Record-FailureAndBackoff {
    param(`$State, `$Phase, `$Reason, `$ErrorType, `$TargetCore = `$null, `$CandidateOffset = `$null, `$AttributedCore = -1, `$FailedStageIdx = -1, `$TestName = '', `$CandidateCores = @())
    `$script:BackoffCalls.Add([PSCustomObject]@{ TargetCore = `$TargetCore; AttributedCore = `$AttributedCore; ErrorType = `$ErrorType })
}
$($ccdGrpAst.Extent.Text)
$($splitBisAst.Extent.Text)
$($resHistAst.Extent.Text)
$($bisectAst.Extent.Text)

`$cMap16 = [ordered]@{}
`$coMap16 = [ordered]@{}
for (`$i = 0; `$i -lt 16; `$i++) {
    `$ccd = if (`$i -lt 8) { 0 } else { 1 }
    `$rk = if (`$ccd -eq 1) { 236 - (`$i - 8) } else { 200 - `$i }
    `$cMap16["`$i"] = @{ logicalCore = `$i; ccd = `$ccd; cppcPerfRank = `$rk; combinedCandidate = -30 }
    `$coMap16["`$i"] = -30
}
`$stBis = @{
    hardware = @{ physicalCores = 16; threadsPerCore = 2 }
    cores = `$cMap16
    crashHistory = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = `$null; offset = -30; reason = 'Unattributed all-core crash' } )
    combined = @{
        bisect = [ordered]@{
            active = `$true; candidates = @(0..15); workloadKind = 'YC'; binaryProfile = 'Auto'; p95Preset = 'Blend_AllCore'
            failedSubtest = 'BKT'; sourceTestName = 'Combined-AllCore-yCruncher'; sourceStageIdx = 0
            fromHardCrash = `$true; narrowedFromPool = `$false; coMap = `$coMap16; stepsCompleted = 0
        }
    }
}
`$resBis = Invoke-Phase5BinaryBisect -State `$stBis
return [PSCustomObject]@{ Res = `$resBis; Probes = `$script:BisectProbes.ToArray(); Backoffs = `$script:BackoffCalls.ToArray(); BisectCleared = (`$null -eq `$stBis.combined['bisect']); ResolvedCore = `$stBis.crashHistory[0]['resolvedByBisectCore'] }
"@
    $bisOut = & ([scriptblock]::Create($bisectTestScript)) $cfgExpress
    $allShortFloor = (@($bisOut.Probes | Where-Object { -not $_.ShortFloor }).Count -eq 0)
    $allBktFirst = (@($bisOut.Probes | Where-Object { $_.FirstTest -ne 'BKT' }).Count -eq 0)
    $firstHalfWasCcd1 = ($bisOut.Probes.Count -gt 0 -and $bisOut.Probes[0].Cores.Count -eq 8 -and $bisOut.Probes[0].Cores[0] -eq 8 -and $bisOut.Probes[0].Cores[7] -eq 15)
    Assert-True (
        $bisOut.Res.Handled -and $bisOut.Res.CulpritCore -eq 11 -and $bisOut.BisectCleared -and
        $firstHalfWasCcd1 -and $allShortFloor -and $allBktFirst -and
        $bisOut.Backoffs.Count -eq 1 -and [int]$bisOut.Backoffs[0].TargetCore -eq 11 -and
        [int]$bisOut.ResolvedCore -eq 11
    ) "USB Parity #4: Phase 5 binary bisect splits Dual-CCD on CCD1 boundary first (16->8->4->2->1), replays FailedSubtest 'BKT' first with -ShortBisectFloor, isolates Core 11 cleanly, and annotates resolvedByBisectCore=11"

    # 22. USB Parity Port: Get-CurveShaperPerCoreCeilingCap folds phase5UnattributedFailCeiling into EffectiveMaxNegMed while preserving attributed rotation cap_9950x3d
    $medCores30 = [ordered]@{}
    for ($ci = 0; $ci -lt 16; $ci++) { $medCores30["$ci"] = @{ finalRecommendedCo = -30; failedOffsets = @() } }
    $medUnattrMinus37 = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = -37; reason = 'Unattributed all-core crash' } )
    $medUnattrMinus32 = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = -32; reason = 'Tight unattributed all-core crash' } )
    $medResolvedBisect = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = $null; offset = -32; resolvedByBisectCore = 8; reason = 'Resolved by bisect' } )
    $medAttrCore8 = @( @{ phase = 'Phase5_CombinedValidation'; type = 'HARD_CRASH'; core = 8; offset = -31; reason = 'Combined-Rotate-Core8' } )

    $capMed37 = Get-CurveShaperPerCoreCeilingCap -Cores $medCores30 -SafetyBufferCo 3 -Ccds 2 -CrashHistory $medUnattrMinus37 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    $capMed32 = Get-CurveShaperPerCoreCeilingCap -Cores $medCores30 -SafetyBufferCo 3 -Ccds 2 -CrashHistory $medUnattrMinus32 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    $capMedRes = Get-CurveShaperPerCoreCeilingCap -Cores $medCores30 -SafetyBufferCo 3 -Ccds 2 -CrashHistory $medResolvedBisect -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3
    $capMedAttr = Get-CurveShaperPerCoreCeilingCap -Cores $medCores30 -SafetyBufferCo 3 -Ccds 2 -CrashHistory $medAttrCore8 -CurveShaperSafetyBackoff 3 -CurveShaperStepSize 3

    Assert-True (
        [int]$capMed37.Phase5UnattributedFailCeiling -eq -37 -and $capMed37.EffectiveMaxNegMed -eq -6 -and
        [int]$capMed32.Phase5UnattributedFailCeiling -eq -32 -and $capMed32.EffectiveMaxNegMed -eq 0 -and
        ($null -eq $capMedRes.Phase5UnattributedFailCeiling) -and $capMedRes.EffectiveMaxNegMed -eq -10 -and
        ($null -eq $capMedAttr.Phase5UnattributedFailCeiling) -and $capMedAttr.EffectiveMaxNegMed -eq -10
    ) "USB Parity #5: Get-CurveShaperPerCoreCeilingCap folds unattributed Phase 5 ceiling into EffectiveMaxNegMed (-37->-6, -32->0) while keeping attributed/bisect-resolved crashes governed by absEffectiveCoCapMed (-10)"

    # 23. Automated Windows GPU Undervolt Finder cross-ecosystem E2E (isolated temp dir, simulated — zero live GPU mutations)
    . (Join-Path $repoRoot 'scripts\lib\GpuTuner.ps1')
    $gpuIsoRoot = Join-Path $simV330Root 'gpu_e2e_iso'
    $gpuFinderScript = Join-Path $repoRoot 'scripts\Start-GpuUndervoltFinder.ps1'
    $gpuSimRaw = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $gpuFinderScript -Goal SweetSpot -Profile Standard -Simulate -RuntimeRootOverride $gpuIsoRoot | Out-String).Trim()
    $gpuSimExit = $LASTEXITCODE
    $gpuSimObj = $gpuSimRaw | ConvertFrom-Json
    $gpuIsoCfg = Get-UndervoltConfig -RuntimeRootOverride $gpuIsoRoot
    $gpuDiscState = Get-GpuDiscoveryState -Config $gpuIsoCfg
    $gpuSavedList = @(Get-SavedGpuProfiles -Config $gpuIsoCfg)
    $gpuDryPlan = if ($gpuSavedList.Count -gt 0) { Apply-GpuUndervoltProfile -Profile $gpuSavedList[0].filePath } else { $null }
    $gpuReadOnlyCaps = Get-GpuCapabilities
    Assert-True (
        $gpuSimExit -eq 0 -and
        [bool]$gpuSimObj.ok -and
        $gpuSimObj.status -eq 'COMPLETED' -and
        [int]$gpuSimObj.coreOffsetMhz -eq 255 -and
        [int]$gpuSimObj.memOffsetMhz -eq 1500 -and
        $gpuDiscState['status'] -eq 'COMPLETED' -and
        $gpuSavedList.Count -eq 1 -and
        $null -ne $gpuDryPlan -and $gpuDryPlan.DryRun -and (-not $gpuDryPlan.Applied) -and
        [int]$gpuReadOnlyCaps.nvmlClockOffsetV1Size -eq 24 -and
        $gpuReadOnlyCaps.nvmlClockOffsetV1Version -eq '0x01000018'
    ) "Automated Windows GPU Finder E2E: Start-GpuUndervoltFinder.ps1 -Simulate completes 5 phases (+255 MHz core, +1500 MHz mem), saves schemaVersion=1 .uvgpu.json readable by GpuTuner.ps1 dry-run, and NVML v1 struct ABI is 24 bytes / 0x01000018"
}
finally {
    Remove-Item -Path $simV330Root -Recurse -Force -ErrorAction SilentlyContinue
}

# Verify ZERO pollution of live repo logs\events.jsonl and state\state.json across ALL tests (skip if a real hardware run is currently active!)
$liveRunNow = Get-ActiveRunInfo -Config $cfg
if ($liveRunNow.IsActive) {
    Write-Host "  [INFO] Skipping live repo unchanged check while an active Undervolty hardware run is in progress ($($liveRunNow.ProfileName))." -ForegroundColor Gray
}
else {
    $repoEventsExistedAfter = Test-Path $repoEventsPath
    $repoEventsLenAfter = if ($repoEventsExistedAfter) { (Get-Item $repoEventsPath).Length } else { -1 }
    $repoStateExistedAfter = Test-Path $repoStatePath
    $repoStateWriteAfter = if ($repoStateExistedAfter) { (Get-Item $repoStatePath).LastWriteTimeUtc } else { [DateTime]::MinValue }
    Assert-True ($repoEventsExistedBefore -eq $repoEventsExistedAfter -and $repoEventsLenBefore -eq $repoEventsLenAfter) "Test suite left repo logs\events.jsonl completely untouched (RuntimeRootOverride isolation)"
    Assert-True ($repoStateExistedBefore -eq $repoStateExistedAfter -and $repoStateWriteBefore -eq $repoStateWriteAfter) "Test suite left repo state\state.json completely untouched (RuntimeRootOverride isolation)"
}

if (-not $SkipLiveBench) {
    Write-Host "`n=== 11. Live Real-Hardware y-cruncher Bench & Phase 0 Stress Watchdog Check ===" -ForegroundColor Cyan
    $liveYc = Invoke-YCruncherBench -Config $cfg -Digits 25m -SingleCore -Core 0
    Assert-True ($liveYc.Ok -and $liveYc.ComputeTimeSec -gt 0.5) "Live y-cruncher 25m 1T benchmark succeeded ($($liveYc.ComputeTimeSec)s)"

    $repoActiveRunPath = Join-Path $cfg.Paths.StateDir 'active_run.json'
    $repoActiveRunBeforeLive = Test-Path -Path $repoActiveRunPath
    $liveStressIso = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-livestress-$PID"
    try {
        $liveStressCfg = Get-UndervoltConfig -ProfileName Express -RuntimeRootOverride $liveStressIso
        $liveStressRes = Invoke-YCruncherStress -Config $liveStressCfg -TargetCores @(0, 1) -DurationSec 8 `
            -BinaryProfile Kizuna -Tests @('VT3') -MemoryMB 256 -ThreadsPerCore 2 -PhysicalCores 6 `
            -Phase 'LiveSelfTest' -CoMapStr 'all:0' -IsCombined $false
        $genCfgPath = Join-Path $liveStressCfg.Paths.WorkDir 'ycruncher\stress_run.cfg'
        $genCfgText = if (Test-Path $genCfgPath) { Get-Content -Path $genCfgPath -Raw } else { '' }
        Assert-True ($genCfgText -match 'LogicalCores\s*:\s*\[0 1 2 3\]') "Live y-cruncher stress_run.cfg wrote real LogicalCores [0 1 2 3] (no System.Int32[] bug)"
        Assert-True ($liveStressRes.Passed -and $liveStressRes.Status -eq 'PASS') "Live real-hardware Invoke-YCruncherStress + Wait-StressProcessWithWatchdog passed (Status=$($liveStressRes.Status), Elapsed=$($liveStressRes.ElapsedSec)s, Reason=$($liveStressRes.Reason))"
    }
    finally {
        Remove-Item -Path $liveStressIso -Recurse -Force -ErrorAction SilentlyContinue
    }
    Assert-True ((Test-Path -Path $repoActiveRunPath) -eq $repoActiveRunBeforeLive) "Live Section 11 stress watchdog did not pollute repo state\active_run.json"
}

Write-Host "`n=========================================================" -ForegroundColor Cyan
Write-Host "  TEST SUMMARY: $($script:Passed) PASSED, $($script:Failed) FAILED" -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
Write-Host "=========================================================" -ForegroundColor Cyan

if ($script:Failed -gt 0) { exit 1 }
exit 0

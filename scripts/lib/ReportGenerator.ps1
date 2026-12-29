#Requires -Version 7.0
Set-StrictMode -Version Latest

if (-not (Get-Command Get-QrCodeSvg -ErrorAction SilentlyContinue)) {
    $qrLib = Join-Path $PSScriptRoot 'QrCode.ps1'
    if (Test-Path -Path $qrLib) { . $qrLib }
}
if (-not (Get-Command Get-SiliconIntelligenceModel -ErrorAction SilentlyContinue)) {
    $siLib = Join-Path $PSScriptRoot 'SiliconIntelligence.ps1'
    if (Test-Path -Path $siLib) { . $siLib }
}

function Format-SignedCo {
    param([Nullable[int]]$Val)
    if ($null -eq $Val) { return 'N/A' }
    if ($Val -gt 0) { return "+$Val" }
    return "$Val"
}

function Format-PctDelta {
    param([double]$Base, [double]$Final, [switch]$LowerIsBetter)
    if ($Base -le 0 -or $Final -le 0) { return 'N/A' }
    $pct = if ($LowerIsBetter) {
        (($Base - $Final) / $Base) * 100.0
    } else {
        (($Final - $Base) / $Base) * 100.0
    }
    $sign = if ($pct -ge 0) { '+' } else { '' }
    return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}{1:F2}%', $sign, $pct)
}

function Format-DurationMinutes {
    param($Minutes)
    if ($null -eq $Minutes) { return 'Estimating...' }
    $m = [double]$Minutes
    if ($m -le 0) { return '< 1m' }
    if ($m -lt 60) { return ('~{0}m' -f [Math]::Ceiling($m)) }
    $hrs = [Math]::Floor($m / 60.0)
    $rem = [Math]::Round($m - ($hrs * 60.0))
    if ($hrs -ge 24) {
        $days = [Math]::Floor($hrs / 24.0)
        $remHrs = $hrs - ($days * 24)
        return ('~{0}d {1}h' -f [int]$days, [int]$remHrs)
    }
    return ('~{0}h {1}m' -f [int]$hrs, [int]$rem)
}

function Get-VendorBiosGuide {
    param(
        [string]$MbVendor = '',
        [string]$MbName = ''
    )
    $v = if ($null -ne $MbVendor) { $MbVendor.Trim() } else { '' }
    $m = if ($null -ne $MbName) { $MbName.Trim() } else { '' }

    $detected = ''
    # Stage 1: Exact motherboard vendor string match
    if ($v -imatch 'ASUS|ASUSTEK') { $detected = 'ASUS' }
    elseif ($v -imatch 'MSI|MICRO-STAR') { $detected = 'MSI' }
    elseif ($v -imatch 'GIGABYTE') { $detected = 'Gigabyte' }
    elseif ($v -imatch 'ASROCK') { $detected = 'ASRock' }

    # Stage 2: Board model fallback when vendor string is empty/generic
    if ([string]::IsNullOrWhiteSpace($detected)) {
        if ($m -imatch 'ASUS|\bROG\b|\bTUF\b|STRIX|CROSSHAIR|PROART|\bPRIME\b') { $detected = 'ASUS' }
        elseif ($m -imatch '\bMSI\b|\bMPG\b|\bMAG\b|\bMEG\b|TOMAHAWK|CARBON|MORTAR|GODLIKE') { $detected = 'MSI' }
        elseif ($m -imatch 'GIGABYTE|AORUS|\bAERO\b|\bEAGLE\b|DS3H') { $detected = 'Gigabyte' }
        elseif ($m -imatch 'ASROCK|TAICHI|STEEL LEGEND|PHANTOM GAMING|PRO RS|RIPTIDE|LIVEMIXER|\bNOVA\b') { $detected = 'ASRock' }
        else { $detected = 'Generic AM5' }
    }

    switch ($detected) {
        'ASUS' {
            return [PSCustomObject]@{
                Vendor             = 'ASUS'
                EntryKey           = 'Del or F2 -> F7 (Advanced Mode)'
                PboPath            = 'Ai Tweaker -> Precision Boost Overdrive'
                CurveOptimizerPath = 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer'
                MenuNote           = 'Or use Advanced -> AMD Overclocking -> Precision Boost Overdrive; never set conflicting values in both menus!'
                SaveKey            = 'F10'
            }
        }
        'MSI' {
            return [PSCustomObject]@{
                Vendor             = 'MSI'
                EntryKey           = 'Del -> F7 (Advanced Mode)'
                PboPath            = 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive'
                CurveOptimizerPath = 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer'
                MenuNote           = 'Accept the AMD Overclocking disclaimer if prompted; avoid duplicating PBO/CO under Settings -> AMD Overclocking.'
                SaveKey            = 'F10'
            }
        }
        'Gigabyte' {
            return [PSCustomObject]@{
                Vendor             = 'Gigabyte'
                EntryKey           = 'Del -> F2 (Advanced Mode)'
                PboPath            = 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive'
                CurveOptimizerPath = 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer'
                MenuNote           = 'Also accessible under Settings -> AMD Overclocking -> Precision Boost Overdrive; configure in only one menu.'
                SaveKey            = 'F10'
            }
        }
        'ASRock' {
            return [PSCustomObject]@{
                Vendor             = 'ASRock'
                EntryKey           = 'F2 or Del -> F6 (Advanced Mode)'
                PboPath            = 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive'
                CurveOptimizerPath = 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer'
                MenuNote           = 'Also accessible under Advanced -> AMD Overclocking -> Precision Boost Overdrive; avoid configuring both menus.'
                SaveKey            = 'F10'
            }
        }
        default {
            return [PSCustomObject]@{
                Vendor             = 'Generic AM5'
                EntryKey           = 'Del or F2 -> Advanced Mode'
                PboPath            = 'Advanced -> AMD Overclocking -> Precision Boost Overdrive'
                CurveOptimizerPath = 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer'
                MenuNote           = 'Exact top-level tab names vary by OEM/board; AMD Overclocking -> Precision Boost Overdrive is the universal AGESA path.'
                SaveKey            = 'F10'
            }
        }
    }
}

function Get-RunProgressSummary {
    param([Parameter(Mandatory)]$State)

    $status = [string](Get-Prop $State 'status' 'RUNNING')
    $curPhase = [string](Get-Prop $State 'currentPhase' 'Phase0_Baseline')
    $prog = Get-Prop $State 'progress' $null

    $phaseMap = @{
        'Phase0_Baseline'                = 0
        'Phase1_PboEnvelope'             = 1
        'Phase2_BinarySearch'            = 2
        'Phase3_ClockStretchMap'         = 3
        'Phase4_DeepIsolated'            = 4
        'Phase5_CombinedValidation'      = 5
        'Phase6_LongSoak'                = 6
        'Phase7_FinalBenchmarkAndReport' = 7
    }
    $fallbackIdx = if ($phaseMap.ContainsKey($curPhase)) { [int]$phaseMap[$curPhase] } else { 0 }
    $totalPhases = [Math]::Max(1, [int](Get-Prop $prog 'totalPhases' 8))
    $phaseIndex = [int](Get-Prop $prog 'phaseIndex' $fallbackIdx)
    $stageLabel = [string](Get-Prop $prog 'activeStageLabel' $curPhase)
    $estMinRaw = Get-Prop $prog 'estimatedRemainingMin' $null

    $pct = if ($status -eq 'COMPLETED') {
        100.0
    }
    elseif ($null -ne (Get-Prop $prog 'percentComplete' $null)) {
        [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, [double](Get-Prop $prog 'percentComplete' 0))), 1)
    }
    else {
        [Math]::Round(([Math]::Max(0, [Math]::Min($totalPhases, $phaseIndex)) / [double]$totalPhases) * 100.0, 1)
    }

    $etaText = if ($status -eq 'COMPLETED') {
        'Completed'
    }
    elseif ($status -like 'ABORTED*') {
        'Halted'
    }
    else {
        Format-DurationMinutes -Minutes $estMinRaw
    }

    return [PSCustomObject]@{
        PhaseIndex            = $phaseIndex
        TotalPhases           = $totalPhases
        PercentComplete       = $pct
        EstimatedRemainingMin = if ($status -eq 'COMPLETED') { 0 } else { $estMinRaw }
        EtaText               = $etaText
        ActiveStageLabel      = $stageLabel
    }
}

function ConvertTo-HtmlSafe {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function ConvertTo-SafeEmbeddedJson {
    param(
        $InputObject,
        [int]$Depth = 12
    )
    $raw = ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress
    if ($null -eq $raw) { return 'null' }
    # Prevent </script> tag breakout or HTML parser interference inside inline <script> blocks
    return $raw.Replace('<', '\u003c').Replace('>', '\u003e').Replace('&', '\u0026')
}

function Export-FinalArtifacts {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State
    )
    $reportsDir = $Config.Paths.ReportsDir
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null

    $mdPath = Join-Path $reportsDir 'FINAL_REPORT.md'
    $htmlPath = Join-Path $reportsDir 'dashboard.html'
    $applyPath = Join-Path $reportsDir 'Apply-FinalOverclock.ps1'
    $ccPath = Join-Path $reportsDir 'CoreCycler-Export.ini'

    $hw = Get-Prop $State 'hardware' $null
    $coreCount = [int](Get-Prop $hw 'physicalCores' 0)
    $logicalThreads = [int](Get-Prop $hw 'logicalThreads' ($coreCount * 2))
    $cpuName = [string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')
    $codeName = [string](Get-Prop $hw 'codeName' 'AM5')
    $cpuid = [string](Get-Prop $hw 'cpuid' 'N/A')
    $smuVersion = [string](Get-Prop $hw 'smuVersion' 'N/A')
    $mbVendor = [string](Get-Prop $hw 'mbVendor' '')
    $mbName = [string](Get-Prop $hw 'mbName' 'AM5 Motherboard')
    $biosVersion = [string](Get-Prop $hw 'biosVersion' 'N/A')
    $agesaVersion = [string](Get-Prop $hw 'agesaVersion' 'N/A')
    $isX3d = [bool](Get-Prop $hw 'isX3d' ($cpuName -match 'X3D'))
    $archGen = [string](Get-Prop $hw 'archGeneration' '')

    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $Config.Safety 'coMax' 5))
    $bufRaw = Get-Prop $State 'safetyBufferCo' $null
    if ($null -eq $bufRaw) { $bufRaw = Get-Prop $Config.Profile 'safetyBufferCo' $null }
    if ($null -eq $bufRaw) { $bufRaw = Get-Prop $Config.Safety 'safetyBufferCo' 1 }
    $buf = [int]$bufRaw
    $userSafetyAdd = [int](Get-Prop $State 'userSafetyAddCo' 0)
    $statusStr = [string](Get-Prop $State 'status' 'RUNNING')
    $isAborted = ($statusStr -like 'ABORTED*')
    $isCompleted = ($statusStr -eq 'COMPLETED')
    $bclkMhz = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $State 'bclkMhz' 100.0))
    if ($bclkMhz -lt 95.0 -or $bclkMhz -gt 120.0) { $bclkMhz = 100.0 }
    $initFmaxHw = [int](Get-Prop $hw 'initialFmaxMhz' 0)
    $truePeakFmaxMhz = [int](Get-Prop $hw 'truePeakFmaxMhz' 0)
    if ($truePeakFmaxMhz -le 0 -and $initFmaxHw -gt 0) {
        $truePeakFmaxMhz = [int][Math]::Round($initFmaxHw * ($bclkMhz / 100.0))
    }
    $abortCategory = [string](Get-Prop $State 'abortCategory' '')

    $cfgMaxTemp = [double](Get-Prop $Config.Safety 'maxTempC' 92.0)
    $recMaxTemp = [double](Get-Prop $hw 'recommendedMaxTempC' 0)
    $effMaxTemp = [double](Get-Prop $hw 'effectiveMaxTempC' 0)
    if ($effMaxTemp -le 0) {
        $effMaxTemp = if ($recMaxTemp -gt 0) { [Math]::Min($cfgMaxTemp, $recMaxTemp) } else { $cfgMaxTemp }
    }

    $pbo = Get-Prop $State 'pboEnvelope' $null
    $csState = Get-Prop $State 'curveShaper' $null
    $csTuned = [bool](Get-Prop $csState 'tuned' $false)
    $csSpec = ([string](Get-Prop $csState 'spec' '')).Trim()
    $csMedFinal = [int](Get-Prop $csState 'medFreqFinal' 0)
    $csHighFinal = [int](Get-Prop $csState 'highFreqFinal' 0)
    $csMaxFinal = [int](Get-Prop $csState 'maxFreqFinal' 0)
    $csMedRaw = [int](Get-Prop $csState 'medFreqRaw' 0)
    $csHighRaw = [int](Get-Prop $csState 'highFreqRaw' 0)
    $csMaxRaw = [int](Get-Prop $csState 'maxFreqRaw' 0)
    $base = Get-Prop $State 'baseline' $null
    $fin = Get-Prop $State 'finalBench' $null
    $soakObj = Get-Prop $State 'soak' $null
    $soakHrs = [Math]::Round(([double](Get-Prop $soakObj 'cleanSecondsElapsed' 0.0)) / 3600.0, 2)
    $coresMap = Get-Prop $State 'cores' $null
    $progressInfo = Get-RunProgressSummary -State $State
    $biosGuide = Get-VendorBiosGuide -MbVendor $mbVendor -MbName $mbName

    # Determine CCD count (from state.hardware.ccds or distinct CCDs across active cores)
    $ccds = [int](Get-Prop $hw 'ccds' 0)
    if ($ccds -le 0) {
        $distinctCcds = [System.Collections.Generic.HashSet[int]]::new()
        for ($i = 0; $i -lt $coreCount; $i++) {
            $csCheck = Get-Prop $coresMap "$i" $null
            [void]$distinctCcds.Add([int](Get-Prop $csCheck 'ccd' 0))
        }
        $ccds = [Math]::Max(1, $distinctCcds.Count)
    }

    # Build per-core summary rows
    $coreRows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $coreCount; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        $roughLimit = Get-Prop $cs 'roughLimit' $null
        $perfKnee = Get-Prop $cs 'perfKnee' $null
        $deepLimit = Get-Prop $cs 'deepIsolatedLimit' $null
        $combLimit = Get-Prop $cs 'combinedLimit' $null
        $finalRec = Get-Prop $cs 'finalRecommendedCo' $null

        $finalCo = if ($isAborted) { $null }
                   elseif ($null -ne $finalRec) { [int]$finalRec }
                   elseif ($null -ne $combLimit) { [Math]::Min($coMax, [int]$combLimit + $buf) }
                   elseif ($null -ne $deepLimit) { [Math]::Min($coMax, [int]$deepLimit + $buf) }
                   else { $null }
        $discFinal = if ($null -ne $finalCo) { Get-Prop $cs 'discoveredFinalCo' $finalCo } else { $null }
        $userAdj = [int](Get-Prop $cs 'userAdjustCo' 0)

        $ccdNum = [int](Get-Prop $cs 'ccd' 0)
        $ccdLabel = if ($ccds -gt 1 -and $isX3d -and $ccdNum -eq 0) {
            'CCD 0 (V-Cache)'
        }
        elseif ($ccds -gt 1 -and $isX3d) {
            "CCD $ccdNum (Freq)"
        }
        elseif ($isX3d -and $ccdNum -eq 0) {
            'CCD 0 (V-Cache)'
        }
        else {
            "CCD $ccdNum"
        }

        $basePerCore = Get-Prop $base 'perCoreBench' $null
        $finPerCore = Get-Prop $fin 'perCoreBench' $null
        $baseCoreEntry = Get-Prop $basePerCore "$i" $null
        $finCoreEntry = Get-Prop $finPerCore "$i" $null

        $baseOps = [double](Get-Prop $baseCoreEntry 'scoreOpsPerSec' 0.0)
        $finOps = [double](Get-Prop $finCoreEntry 'scoreOpsPerSec' 0.0)
        $finEff = [double](Get-Prop $finCoreEntry 'effectiveMhz' 0.0)
        $finStretch = [double](Get-Prop $finCoreEntry 'stretchRatio' 1.0)

        $coreRows.Add([PSCustomObject]@{
            LogicalCore       = $i
            Ccd               = $ccdNum
            CcdLabel          = $ccdLabel
            PhysicalSlot      = [int](Get-Prop $cs 'physicalSlot' $i)
            CppcRank          = [int](Get-Prop $cs 'cppcPerfRank' 0)
            RoughLimit        = $roughLimit
            PerfKnee          = $perfKnee
            DeepIsolatedLimit = $deepLimit
            CombinedLimit     = $combLimit
            DiscoveredFinalCo = if ($null -ne $discFinal) { [int]$discFinal } else { $null }
            UserAdjustCo      = $userAdj
            FinalCo           = $finalCo
            BiosSign          = if ($null -eq $finalCo) { 'Unverified' } elseif ($finalCo -le 0) { 'Negative' } else { 'Positive' }
            BiosMagnitude     = if ($null -eq $finalCo) { $null } else { [Math]::Abs($finalCo) }
            HardCrashes       = [int](Get-Prop $cs 'hardCrashes' 0)
            SoftErrors        = [int](Get-Prop $cs 'softErrors' 0)
            BaseOps           = $baseOps
            FinalOps          = $finOps
            OpsDelta          = Format-PctDelta -Base $baseOps -Final $finOps
            FinalEffMhz       = $finEff
            FinalStretch      = $finStretch
        })
    }

    $getNum = {
        param($obj, [string]$k1, [string]$k2)
        $v1 = Get-Prop $obj $k1 $null
        if ($null -eq $v1) { return 0.0 }
        $v2 = Get-Prop $v1 $k2 $null
        if ($null -eq $v2) { return 0.0 }
        return [double]$v2
    }

    $cbMcBase  = & $getNum $base 'cinebenchMulti'  'avgScore'
    $cbMcFin   = & $getNum $fin  'cinebenchMulti'  'avgScore'
    $cbMcBaseT = & $getNum $base 'cinebenchMulti'  'peakTempC'
    $cbMcFinT  = & $getNum $fin  'cinebenchMulti'  'peakTempC'

    $cbScBase  = & $getNum $base 'cinebenchSingle' 'avgScore'
    $cbScFin   = & $getNum $fin  'cinebenchSingle' 'avgScore'
    $cbScBaseT = & $getNum $base 'cinebenchSingle' 'peakTempC'
    $cbScFinT  = & $getNum $fin  'cinebenchSingle' 'peakTempC'

    $acBase    = & $getNum $base 'allCoreBench'    'totalScoreOpsPerSec'
    if ($acBase -le 0) { $acBase = & $getNum $base 'allCoreBench' 'scoreOpsPerSec' }
    $acFin     = & $getNum $fin  'allCoreBench'    'totalScoreOpsPerSec'
    if ($acFin -le 0) { $acFin = & $getNum $fin 'allCoreBench' 'scoreOpsPerSec' }
    $acBaseT   = & $getNum $base 'allCoreBench'    'peakTempC'
    $acFinT    = & $getNum $fin  'allCoreBench'    'peakTempC'

    $ycMcBase  = & $getNum $base 'ycruncherMulti'  'computeTimeSec'
    $ycMcFin   = & $getNum $fin  'ycruncherMulti'  'computeTimeSec'
    $ycMcBaseT = & $getNum $base 'ycruncherMulti'  'peakTempC'
    $ycMcFinT  = & $getNum $fin  'ycruncherMulti'  'peakTempC'

    $ycScBase  = & $getNum $base 'ycruncherSingle' 'computeTimeSec'
    $ycScFin   = & $getNum $fin  'ycruncherSingle' 'computeTimeSec'
    $ycScBaseT = & $getNum $base 'ycruncherSingle' 'peakTempC'
    $ycScFinT  = & $getNum $fin  'ycruncherSingle' 'peakTempC'

    $fmtTemp = {
        param([double]$t)
        if ($t -gt 0) { return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}°C', $t) }
        return '—'
    }

    # --- 1. Markdown Final Report ---
    $md = [System.Text.StringBuilder]::new()
    [void]$md.AppendLine("# Undervolty — AMD Ryzen AM5 Per-Core Overclock & Undervolt Report")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("- **Generated (UTC):** $([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))Z")
    [void]$md.AppendLine("- **Run Status:** ``$(Get-Prop $State 'status' 'RUNNING')`` (Phase: ``$(Get-Prop $State 'currentPhase' '')`` | Progress: **$($progressInfo.PercentComplete)%** | ETA: **$($progressInfo.EtaText)**)")
    $thermalLabel = if ($isX3d) { "``${effMaxTemp}°C`` **(X3D V-Cache Auto Thermal Cap)**" } else { "``${effMaxTemp}°C``" }
    $upgFrom = [string](Get-Prop $State 'upgradedFromProfile' '')
    $upgSuffix = if (-not [string]::IsNullOrWhiteSpace($upgFrom)) { " *(Deepened from ``$upgFrom`` — Phases 0-3 preserved)*" } else { '' }
    $dialNote = if ($userSafetyAdd -gt 0) { " | **Safety Margin Dial:** ``+$userSafetyAdd``" } else { '' }
    [void]$md.AppendLine("- **Profile:** ``$(Get-Prop $State 'profileName' $Config.ProfileName)``$upgSuffix | **Safety Buffer:** ``+$buf`` CO$dialNote | **Thermal Cap:** $thermalLabel")
    $archStr = if ($archGen) { "$archGen / $codeName" } else { $codeName }
    $bclkSuffix = if ([Math]::Abs($bclkMhz - 100.0) -ge 0.25) {
        $peakTag = if ($truePeakFmaxMhz -gt 0) { " -> ~${truePeakFmaxMhz} MHz peak" } else { '' }
        " | **eCLK/BCLK:** ``$([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $bclkMhz)) MHz``$peakTag"
    } else { '' }
    [void]$md.AppendLine("- **CPU:** $cpuName (``$archStr``, ${coreCount}C/${logicalThreads}T, ${ccds} CCD$(if ($ccds -gt 1) { 's' }), CPUID ``$cpuid``, SMU ``$smuVersion``)$bclkSuffix")
    $vendorTag = if (-not [string]::IsNullOrWhiteSpace($mbVendor)) { "$mbVendor — " } else { '' }
    [void]$md.AppendLine("- **Motherboard / BIOS:** ${vendorTag}$mbName (BIOS ``$biosVersion``, AGESA ``$agesaVersion`` | Guide: **$($biosGuide.Vendor)**)")
    $crashHistory = @(Get-Prop $State 'crashHistory' @())
    $hardCrashTotal = @($crashHistory | Where-Object { (Get-Prop $_ 'type' '') -eq 'HARD_CRASH' }).Count
    $allEventTotal = $crashHistory.Count
    [void]$md.AppendLine("- **Hard Crashes Recovered:** $hardCrashTotal | **Total Stability Events Caught:** $allEventTotal | **Clean Soak Time:** $soakHrs hours")

    $slInfo = Get-Prop $State 'siliconLottery' $null
    if ($null -ne $slInfo) {
        $slIsEclkFlag = [bool](Get-Prop $slInfo 'isEclkOverclock' $false)
        $slBclkRaw = Get-Prop $slInfo 'bclkMhz' $null
        $slBclk = if ($null -ne $slBclkRaw -and [double]$slBclkRaw -gt 0) { [double]$slBclkRaw } else { $bclkMhz }
        $slIsEclk = $slIsEclkFlag -or ($slBclk -gt 100.5)
        $pubStatsUrl = [string](Get-Prop $Config.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
        if ($slIsEclk) {
            $slAvgRaw = Get-Prop $slInfo 'yourAvgCo' $null
            $slAvgNum = if ($null -ne $slAvgRaw) { [double]$slAvgRaw } else { 0.0 }
            $slAvgFmt = if ($slAvgNum -gt 0) { '+' + [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $slAvgNum) } else { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $slAvgNum) }
            $slPeakFmax = [int](Get-Prop $slInfo 'truePeakFmaxMhz' $truePeakFmaxMhz)
            $slBclkFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $slBclk)
            $slTierDisp = if ($slIsEclkFlag -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $slInfo 'tier' '')))) {
                [string](Get-Prop $slInfo 'tier' '')
            } else {
                "eCLK Overclock (${slBclkFmt} MHz)"
            }
            $slEquivRaw = Get-Prop $slInfo 'equiv100AvgCo' $null
            $slEquiv = if ($null -ne $slEquivRaw) {
                [double]$slEquivRaw
            } else {
                $above = [Math]::Max(0.0, $slBclk - 102.5)
                $vfBasis = (8.0 * ($slBclk - 100.0)) + (0.45 * [Math]::Pow($above, 2))
                [Math]::Max(-50.0, [Math]::Min(30.0, [Math]::Round($slAvgNum - $vfBasis, 2)))
            }
            $slEquivFmt = if ($slEquiv -gt 0) { '+' + [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $slEquiv) } else { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $slEquiv) }
            $slPeakTag = if ($slPeakFmax -gt 0) { " (~${slPeakFmax} MHz peak)" } else { '' }
            $slVfTier = [string](Get-Prop $slInfo 'vfTier' '')
            $slTop = Get-Prop $slInfo 'topPercent' $null
            $slPct = Get-Prop $slInfo 'percentile' $null
            $slCohort = [string](Get-Prop $slInfo 'cohortLabel' $cpuName)
            $slSummaryText = if ($slIsEclkFlag -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $slInfo 'summary' '')))) {
                [string](Get-Prop $slInfo 'summary' '')
            } else {
                "Positive CO (``$slAvgFmt``) provides required V/F voltage headroom for ``${slBclkFmt} MHz`` asynchronous eCLK overclocking$slPeakTag (est. 100 MHz V/F equivalent: ``$slEquivFmt`` CO) and is tracked separately from stock 100 MHz undervolt averages in *$slCohort*."
            }
            $hdrSuffix = if ($slIsEclkFlag -and $null -ne $slTop -and $null -ne $slPct) {
                $vfLbl = if (-not [string]::IsNullOrWhiteSpace($slVfTier)) { "$slVfTier | " } else { '' }
                " (${vfLbl}Top ${slTop}% / ${slPct}th V/F Percentile)"
            } else {
                $slPeakTag
            }
            [void]$md.AppendLine("")
            [void]$md.AppendLine("> [!TIP]")
            [void]$md.AppendLine("> **eCLK Overclock V/F Profile — $slTierDisp$hdrSuffix**")
            [void]$md.AppendLine("> $slSummaryText — [Live Public AM5 Stats & eCLK Showcase]($pubStatsUrl).")
        }
        else {
            $slTier = [string](Get-Prop $slInfo 'tier' 'Ranked')
            $slTop = Get-Prop $slInfo 'topPercent' '?'
            $slPct = Get-Prop $slInfo 'percentile' '?'
            $slAvg = Get-Prop $slInfo 'yourAvgCo' '?'
            $slMean = Get-Prop $slInfo 'cohortMeanCo' '?'
            $slTop10 = Get-Prop $slInfo 'cohortTop10Co' (Get-Prop $slInfo 'cohortP10Co' '?')
            $slCohort = [string](Get-Prop $slInfo 'cohortLabel' $cpuName)
            $slLive = Get-Prop $slInfo 'liveSampleCount' 0
            [void]$md.AppendLine("")
            [void]$md.AppendLine("> [!TIP]")
            [void]$md.AppendLine("> **Silicon Lottery Community Ranking — $slTier (Top ${slTop}% / ${slPct}th Percentile)**")
            [void]$md.AppendLine("> Your average verified Curve Optimizer is **``$slAvg``** vs cohort mean **``$slMean``** (Top 10% threshold: ``$slTop10``) in *$slCohort* (live community chips: ``$slLive``) — [Live Public AM5 Stats Leaderboard]($pubStatsUrl).")
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($upgFrom) -and (-not $isAborted)) {
        $driftNotes = [System.Collections.Generic.List[string]]::new()
        foreach ($r in $coreRows) {
            if ($null -eq $r.FinalCo) { continue }
            $csDrift = Get-Prop $coresMap "$($r.LogicalCore)" $null
            $prevCo = Get-Prop $csDrift 'previousProfileFinalCo' $null
            if ($null -ne $prevCo -and [int]$prevCo -ne [int]$r.FinalCo) {
                $driftNotes.Add("Core $($r.LogicalCore): $(Format-SignedCo $prevCo) -> $(Format-SignedCo $r.FinalCo)")
            }
        }
        $driftText = if ($driftNotes.Count -gt 0) { $driftNotes -join ', ' } else { 'All cores held identical final CO values!' }
        [void]$md.AppendLine("")
        [void]$md.AppendLine("> [!NOTE]")
        [void]$md.AppendLine("> **Progressive Profile Deepening (``$upgFrom`` -> ``$(Get-Prop $State 'profileName' '')``):** Phases 0-3 were preserved from your previous run. Per-core CO drift after deeper stress validation: $driftText")
    }

    $abortReason = [string](Get-Prop $State 'abortReason' '')
    if (-not [string]::IsNullOrWhiteSpace($abortReason)) {
        [void]$md.AppendLine("")
        [void]$md.AppendLine("> [!CAUTION]")
        if ($abortCategory -eq 'ECLK_FREQUENCY_CEILING' -or ($statusStr -eq 'ABORTED_BASELINE_UNSTABLE' -and $null -ne $base -and $bclkMhz -gt 100.5)) {
            $bclkFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $bclkMhz)
            $dropSug = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', ([Math]::Max(100.0, [Math]::Round($bclkMhz - 1.0, 1))))
            [void]$md.AppendLine("> **RUN ABORTED — eCLK / BCLK Frequency Ceiling (${bclkFmt} MHz -> ~${truePeakFmaxMhz} MHz):** $abortReason")
            [void]$md.AppendLine(">")
            [void]$md.AppendLine("> Phase 0 RAM/IMC gate PASSED — this is NOT a DDR5 EXPO failure. Your eCLK/BCLK (``${bclkFmt} MHz``) pushed peak boost beyond this core's silicon V/F limit even at ``CO = +$coMax``. Lower BIOS eCLK/BCLK2 (e.g. ``${bclkFmt}`` -> ``${dropSug} MHz``) or lower Boost Clock Override by 25-50 MHz, then restart with ``-Fresh``. Live silicon is safely held at stock ``CO = 0``.")
        }
        elseif ($abortCategory -eq 'CORE_FREQUENCY_CEILING' -or ($statusStr -eq 'ABORTED_BASELINE_UNSTABLE' -and $null -ne $base)) {
            [void]$md.AppendLine("> **RUN ABORTED — Single-Core Frequency / Boost Ceiling (CO = +$coMax):** $abortReason")
            [void]$md.AppendLine(">")
            [void]$md.AppendLine("> Phase 0 RAM/IMC gate PASSED at stock ``CO = 0``, but this core hit its frequency ceiling even at ``CO = +$coMax``. Lower Max CPU Boost Clock Override (+) in BIOS (or verify DDR5 IMC stability on 6000+ Dual-Rank), then restart with ``-Fresh``. Live silicon is safely held at stock ``CO = 0``.")
        }
        elseif ($statusStr -eq 'ABORTED_THERMAL_LIMIT' -or $abortCategory -eq 'THERMAL_LIMIT') {
            [void]$md.AppendLine("> **RUN ABORTED — Thermal Cap Reached (${effMaxTemp}°C):** $abortReason")
            [void]$md.AppendLine(">")
            [void]$md.AppendLine("> This is a cooling / PPT power-limit event, NOT a Curve Optimizer or DDR5 RAM error. Check cooler mount/fan curve or lower BIOS PBO PPT, then restart with ``-Fresh``.")
        }
        else {
            [void]$md.AppendLine("> **RUN ABORTED — Baseline / RAM / EXPO Instability:** $abortReason")
            [void]$md.AppendLine(">")
            [void]$md.AppendLine("> Errors at stock ``CO = 0`` or maximum positive offset ``CO = +$coMax`` cannot be fixed by Curve Optimizer. Stabilize DDR5 RAM in BIOS (e.g. drop ``DDR5-6000`` -> ``DDR5-5600``, or switch ``EXPO I`` -> ``EXPO II`` and verify ``VDDCR_SOC``) or reduce Boost Clock Override, then restart with **Menu Option 7 (Start Fresh)** or ``-Fresh``.")
        }
    }

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 1. Recommended Per-Core Curve Optimizer Profile")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("| Logical Core | CCD | Physical Slot | CPPC Rank | Rough Limit | Stretch Knee | Deep Isolated | Combined Raw | **Final CO (+$buf)** | BIOS Entry | 1T Gain | Crashes / Errors |")
    [void]$md.AppendLine("|---:|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|")
    foreach ($r in $coreRows) {
        $biosEntryCell = if ($null -eq $r.FinalCo) { '*Unverified*' } else { "$($r.BiosSign) **$($r.BiosMagnitude)**" }
        [void]$md.AppendLine("| Core $($r.LogicalCore) | $($r.CcdLabel) | Slot $($r.PhysicalSlot) | $($r.CppcRank) | $(Format-SignedCo $r.RoughLimit) | $(Format-SignedCo $r.PerfKnee) | $(Format-SignedCo $r.DeepIsolatedLimit) | $(Format-SignedCo $r.CombinedLimit) | **$(Format-SignedCo $r.FinalCo)** | $biosEntryCell | $($r.OpsDelta) | $($r.HardCrashes) / $($r.SoftErrors) |")
    }

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 2. Optimal PBO Power, Current & Boost Envelope")
    [void]$md.AppendLine("")
    if ($null -ne $pbo) {
        $pboPpt = Get-Prop $pbo 'ppt' $null
        $pboTdc = Get-Prop $pbo 'tdc' $null
        $pboEdc = Get-Prop $pbo 'edc' $null
        $pboFmax = Get-Prop $pbo 'fmaxMhz' $null
        $pboScalar = Get-Prop $pbo 'scalar' 1
        [void]$md.AppendLine("- **Selected Candidate:** ``$(Get-Prop $pbo 'selectedName' 'BIOS_Current')``")
        [void]$md.AppendLine("- **PPT Limit:** $(if ($null -ne $pboPpt -and [int]$pboPpt -gt 0) { "$pboPpt W" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **TDC Limit:** $(if ($null -ne $pboTdc -and [int]$pboTdc -gt 0) { "$pboTdc A" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **EDC Limit:** $(if ($null -ne $pboEdc -and [int]$pboEdc -gt 0) { "$pboEdc A" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **FMax Ceiling:** $(if ($null -ne $pboFmax) { "$pboFmax MHz" } else { 'BIOS Default' })")
        [void]$md.AppendLine("- **PBO Scalar:** ${pboScalar}x")
    }
    else {
        [void]$md.AppendLine("- *PBO Envelope sweep not yet completed.*")
    }
    if ($csTuned -and (-not [string]::IsNullOrWhiteSpace($csSpec))) {
        [void]$md.AppendLine("")
        [void]$md.AppendLine("### Zen 5 Curve Shaper (Automated Frequency-Band Polish)")
        [void]$md.AppendLine("")
        if ($csMedFinal -ne 0 -or $csMedRaw -ne 0) {
            [void]$md.AppendLine("- **Medium Frequency Band (Med / High Temp):** ``$(Format-SignedCo $csMedFinal)`` (raw verified ``$(Format-SignedCo $csMedRaw)``, Low Temp held at ``0``)")
        }
        [void]$md.AppendLine("- **High Frequency Band (Med / High Temp):** ``$(Format-SignedCo $csHighFinal)`` (raw verified ``$(Format-SignedCo $csHighRaw)``, Low Temp held at ``0``)")
        [void]$md.AppendLine("- **Max Frequency Band (Med / High Temp):** ``$(Format-SignedCo $csMaxFinal)`` (raw verified ``$(Format-SignedCo $csMaxRaw)``, Low Temp held at ``0``)")
        [void]$md.AppendLine("- **SmuCtl Spec:** ``$csSpec``")
    }

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 3. Baseline (CO=0) vs Final Overclock Performance")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("| Benchmark | Baseline (CO=0) | Final Optimized | Delta | Baseline Peak Temp | Final Peak Temp |")
    [void]$md.AppendLine("|---|---:|---:|---:|---:|---:|")

    if ($acBase -gt 0 -or $acFin -gt 0) {
        $acBaseFmt = if ($acBase -gt 0) { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $acBase) } else { '—' }
        $acFinFmt = if ($acFin -gt 0) { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $acFin) } else { '—' }
        [void]$md.AppendLine("| Built-in All-Core MicroBench (ops/s) | $acBaseFmt | $acFinFmt | **$(Format-PctDelta -Base $acBase -Final $acFin)** | $(& $fmtTemp $acBaseT) | $(& $fmtTemp $acFinT) |")
    }
    if ($cbMcBase -gt 0 -or $cbMcFin -gt 0) {
        $cbMcBaseCell = if ($cbMcBase -gt 0) { "$cbMcBase" } else { '—' }
        $cbMcFinCell = if ($cbMcFin -gt 0) { "$cbMcFin" } else { 'Deferred (Session 0)' }
        $cbMcDeltaCell = if ($cbMcBase -gt 0 -and $cbMcFin -gt 0) { "**$(Format-PctDelta -Base $cbMcBase -Final $cbMcFin)**" } else { "Run 'A/B Bench' on desktop" }
        [void]$md.AppendLine("| Cinebench 2024 Multi-Core (pts) | $cbMcBaseCell | $cbMcFinCell | $cbMcDeltaCell | $(& $fmtTemp $cbMcBaseT) | $(& $fmtTemp $cbMcFinT) |")
    }
    if ($cbScBase -gt 0 -or $cbScFin -gt 0) {
        $cbScBaseCell = if ($cbScBase -gt 0) { "$cbScBase" } else { '—' }
        $cbScFinCell = if ($cbScFin -gt 0) { "$cbScFin" } else { 'Deferred (Session 0)' }
        $cbScDeltaCell = if ($cbScBase -gt 0 -and $cbScFin -gt 0) { "**$(Format-PctDelta -Base $cbScBase -Final $cbScFin)**" } else { "Run 'A/B Bench' on desktop" }
        [void]$md.AppendLine("| Cinebench 2024 Single-Core (pts) | $cbScBaseCell | $cbScFinCell | $cbScDeltaCell | $(& $fmtTemp $cbScBaseT) | $(& $fmtTemp $cbScFinT) |")
    }
    $ycMcBaseStr = if ($ycMcBase -gt 0) { "${ycMcBase}s" } else { '—' }
    $ycMcFinStr = if ($ycMcFin -gt 0) { "${ycMcFin}s" } else { '—' }
    $ycScBaseStr = if ($ycScBase -gt 0) { "${ycScBase}s" } else { '—' }
    $ycScFinStr = if ($ycScFin -gt 0) { "${ycScFin}s" } else { '—' }
    [void]$md.AppendLine("| y-cruncher 250m Multi-Core (sec, lower=better) | $ycMcBaseStr | $ycMcFinStr | **$(Format-PctDelta -Base $ycMcBase -Final $ycMcFin -LowerIsBetter)** | $(& $fmtTemp $ycMcBaseT) | $(& $fmtTemp $ycMcFinT) |")
    [void]$md.AppendLine("| y-cruncher 50m Single-Core (sec, lower=better) | $ycScBaseStr | $ycScFinStr | **$(Format-PctDelta -Base $ycScBase -Final $ycScFin -LowerIsBetter)** | $(& $fmtTemp $ycScBaseT) | $(& $fmtTemp $ycScFinT) |")

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 4. Permanent BIOS Entry Instructions ($($biosGuide.Vendor) — $mbName)")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("Once satisfied with the results, enter these values directly in UEFI BIOS so no background software is required:")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("1. Press **$($biosGuide.EntryKey)** -> navigate to **$($biosGuide.PboPath)**.")
    [void]$md.AppendLine("   - *$($biosGuide.MenuNote)*")
    [void]$md.AppendLine("2. Set **Precision Boost Overdrive** = ``Advanced`` / ``Manual``.")
    $pboPptVal = Get-Prop $pbo 'ppt' $null
    $pboTdcVal = Get-Prop $pbo 'tdc' $null
    $pboEdcVal = Get-Prop $pbo 'edc' $null
    $pboSelNameBios = [string](Get-Prop $pbo 'selectedName' '')
    $pboTdcText = if ($null -ne $pboTdcVal -and [int]$pboTdcVal -gt 0) { "$pboTdcVal" } else { 'Auto (Motherboard)' }
    $pboEdcText = if ($null -ne $pboEdcVal -and [int]$pboEdcVal -gt 0) { "$pboEdcVal" } else { 'Auto (Motherboard)' }
    if ($null -ne $pboPptVal -and [int]$pboPptVal -gt 0) {
        [void]$md.AppendLine("3. Set **PBO Limits** = ``Manual`` -> PPT: ``$pboPptVal``, TDC: ``$pboTdcText``, EDC: ``$pboEdcText``.")
        if ($pboSelNameBios -like 'ThermalStepped_*') {
            [void]$md.AppendLine("   - *Note: This ${pboPptVal}W PPT cap came from Prime95 small-FFT thermal mitigation; you can leave PBO Limits on ``Auto / Motherboard`` in BIOS for full heavy all-core throughput if daily temps stay <90°C.*")
        }
    } else {
        [void]$md.AppendLine("3. Set **PBO Limits** = ``Motherboard``.")
    }
    $pboScalarVal = Get-Prop $pbo 'scalar' 1
    $pboFmaxVal = Get-Prop $pbo 'fmaxMhz' (Get-Prop $hw 'initialFmaxMhz' 'Auto')
    [void]$md.AppendLine("4. Set **Precision Boost Overdrive Scalar Ctrl** = ``Auto`` (or ``Manual -> ${pboScalarVal}X``).")
    $is7000X3d = $isX3d -and ($archGen -eq 'Zen4' -or $cpuName -match '7\d{3}X3D')
    if ($is7000X3d) {
        [void]$md.AppendLine("5. Set **CPU Boost Clock Override** = ``Auto`` *(locked on Ryzen 7000X3D V-Cache CPUs)*.")
    } else {
        [void]$md.AppendLine("5. Set **CPU Boost Clock Override** = ``Enabled (Positive)`` -> keep the same boost override used during this run (target FMax ``${pboFmaxVal} MHz``).")
    }
    [void]$md.AppendLine("6. Set **Platform Thermal Throttle Ctrl** = ``Manual`` -> ``$([int]$effMaxTemp)`` °C$(if ($isX3d) { ' *(X3D V-Cache safe cap)*' } else { ' (or Auto)' }).")
    [void]$md.AppendLine("7. Open **$($biosGuide.CurveOptimizerPath)** -> set **Curve Optimizer** = ``Per Core``:")
    $hasAnyVerifiedCo = @($coreRows | Where-Object { $null -ne $_.FinalCo }).Count -gt 0
    if ($isAborted -or (-not $hasAnyVerifiedCo)) {
        [void]$md.AppendLine("   - *Run did not complete verification (status: ``$statusStr``) — keep Curve Optimizer at ``0`` (Disabled/Stock) until a clean run completes.*")
    }
    else {
        foreach ($r in $coreRows) {
            if ($null -eq $r.FinalCo) {
                [void]$md.AppendLine("   - **Core $($r.LogicalCore)** ($($r.CcdLabel)): *Unverified — keep at ``0``*")
            }
            else {
                [void]$md.AppendLine("   - **Core $($r.LogicalCore)** ($($r.CcdLabel)): Sign = ``$($r.BiosSign)``, Magnitude = ``$($r.BiosMagnitude)``")
            }
        }
    }
    if ($csTuned -and (-not [string]::IsNullOrWhiteSpace($csSpec))) {
        $csBiosBands = [System.Collections.Generic.List[string]]::new()
        if ($csMedFinal -ne 0) {
            $csBiosBands.Add("Medium Frequency = ``Low: 0, Med: $(Format-SignedCo $csMedFinal), High: $(Format-SignedCo $csMedFinal)``")
        }
        $csBiosBands.Add("High Frequency = ``Low: 0, Med: $(Format-SignedCo $csHighFinal), High: $(Format-SignedCo $csHighFinal)``")
        $csBiosBands.Add("Max Frequency = ``Low: 0, Med: $(Format-SignedCo $csMaxFinal), High: $(Format-SignedCo $csMaxFinal)``")
        [void]$md.AppendLine("8. *(Zen 5 Curve Shaper)* Open **Curve Shaper** in the same PBO menu and apply: $($csBiosBands -join '; ') (CLI spec ``$csSpec``).")
        [void]$md.AppendLine("9. Press **$($biosGuide.SaveKey)** to Save & Reset, then run ``scripts/Restore-SystemSettings.ps1`` to clean up temporary tuning settings.")
    }
    else {
        [void]$md.AppendLine("8. Press **$($biosGuide.SaveKey)** to Save & Reset, then run ``scripts/Restore-SystemSettings.ps1`` to clean up temporary tuning settings.")
    }
    [void]$md.AppendLine("")
    [void]$md.AppendLine("> [!TIP]")
    [void]$md.AppendLine("> **Locked A620 / OEM Motherboards without BIOS Curve Optimizer:** You can auto-apply ``reports\Apply-FinalOverclock.ps1`` silently on every Windows boot (with a 3-minute anti-bootloop safety guard and CPU-swap silicon protection) by running ``pwsh .\scripts\Install-BootOverclock.ps1 -Install`` (or Menu Option ``B``).")

    $runHistoryList = @()
    if (-not [bool](Get-Prop $State 'simulated' $false) -and (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue)) {
        try { $runHistoryList = @(Sync-CompletedRunHistory -Config $Config -CurrentState $State) } catch {}
    }
    $nextMdSecNum = 5
    if ($runHistoryList.Count -gt 0) {
        [void]$md.AppendLine("")
        [void]$md.AppendLine("## $nextMdSecNum. Saved Local Tune History (``state\run_history.json``)")
        $nextMdSecNum++
        [void]$md.AppendLine("")
        [void]$md.AppendLine("| Completed (UTC) | CPU | Profile | Soak | Avg CO | Per-Core CO Map | Rank | All-Core (ops/s) | yC-250m | Crashes/Err |")
        [void]$md.AppendLine("|---|---|---|---:|---:|---|---|---:|---:|---:|")
        foreach ($h in $runHistoryList) {
            $hTs = ([string](Get-Prop $h 'completedUtc' '')).Replace('T', ' ')
            if ($hTs.Length -gt 19) { $hTs = $hTs.Substring(0, 19) }
            $hCpu = [string](Get-Prop $h 'cpuName' '—')
            if ([string]::IsNullOrWhiteSpace($hCpu)) { $hCpu = '—' }
            $hProf = [string](Get-Prop $h 'profileName' '')
            $hFrom = [string](Get-Prop $h 'upgradedFromProfile' '')
            $hProfDisp = if ($hFrom) { "$hProf *(from $hFrom)*" } else { $hProf }
            $hTier = [string](Get-Prop $h 'siliconTier' '')
            $hTopPct = Get-Prop $h 'siliconTopPercent' $null
            $hAvgCoNum = [double](Get-Prop $h 'avgFinalCo' 0)
            $hIsStaleEclkBronze = ($hAvgCoNum -gt 0.0) -and ($hTier -imatch 'Bronze Silicon' -or ($null -ne $hTopPct -and [int]$hTopPct -ge 95))
            $hIsEclkTier = ($hTier -imatch '^eCLK')
            $hRankStr = if ($hIsStaleEclkBronze) { 'eCLK Overclock' }
                        elseif ($hIsEclkTier) { if ($null -ne $hTopPct) { "$hTier (Top ${hTopPct}% V/F)" } else { $hTier } }
                        elseif ($null -ne $hTopPct -and $hTier) { "Top ${hTopPct}% ($hTier)" }
                        elseif ($null -ne $hTopPct) { "Top ${hTopPct}%" }
                        elseif ($hTier) { $hTier }
                        else { '—' }
            $hAc = Get-Prop $h 'allCoreOpsPerSec' $null
            $hYc = Get-Prop $h 'yc250mSec' $null
            $hAcStr = if ($null -ne $hAc) { ([Math]::Round([double]$hAc, 0)).ToString('N0', [System.Globalization.CultureInfo]::InvariantCulture) } else { '—' }
            $hYcStr = if ($null -ne $hYc) { "$([Math]::Round([double]$hYc, 3))s" } else { '—' }
            [void]$md.AppendLine("| $hTs | $hCpu | $hProfDisp | $(Get-Prop $h 'soakHours' 0)h | **$(Get-Prop $h 'avgFinalCo' 0)** | ``$(Get-Prop $h 'coMap' '')`` | $hRankStr | $hAcStr | $hYcStr | $(Get-Prop $h 'hardCrashes' 0) / $(Get-Prop $h 'softErrors' 0) |")
        }
    }

    # --- Silicon V/F Memory & BCLK2 Sweet-Spot Summary (when >= 1 completed run exists on this CPU) ---
    $vfReportObj = $null
    if ($coreCount -gt 0 -and (Get-Command Get-SiliconIntelligenceModel -ErrorAction SilentlyContinue)) {
        try {
            $vfId = [PSCustomObject]@{
                CpuName       = $cpuName
                Cpuid         = if ($cpuid -ne 'N/A') { $cpuid } else { '' }
                PhysicalCores = $coreCount
            }
            $coMinRep = [int](Get-Prop $hw 'coMin' ([int](Get-Prop $Config.Safety 'coMin' -40)))
            $vfMod = Get-SiliconIntelligenceModel -Config $Config -TargetIdentity $vfId `
                -TargetBclkMhz $bclkMhz -CoMin $coMinRep -CoMax $coMax `
                -InitialFmaxMhz $initFmaxHw -IncludeSimulated:([bool](Get-Prop $State 'simulated' $false))
            if ($null -ne $vfMod -and $vfMod.hasHistory -and $vfMod.runCount -ge 1) {
                $ssBclk = if ($null -ne $vfMod.sweetSpotZeroWeakestBclk) { [double]$vfMod.sweetSpotZeroWeakestBclk } else { 100.0 }
                $vfSweetPred = Get-SiliconCurvePrediction -Model $vfMod -TargetBclkMhz $ssBclk `
                    -CoMin $coMinRep -CoMax $coMax -InitialFmaxMhz $initFmaxHw
                $vfSeedState = Get-Prop $State 'siliconVfSeed' $null
                $vfSeedUsed = [bool](Get-Prop $vfSeedState 'enabled' $false)

                $vfReportObj = [ordered]@{
                    hasHistory               = $true
                    knotCount                = [int]$vfMod.knotCount
                    runCount                 = [int]$vfMod.runCount
                    sourceBclks              = @($vfMod.sourceBclks)
                    liveBclkMhz              = [double]$vfMod.liveBclkMhz
                    confidence               = [string]$vfMod.confidence
                    uncertaintyCo            = [int]$vfMod.uncertaintyCo
                    sweetSpotZeroWeakestBclk = $vfMod.sweetSpotZeroWeakestBclk
                    sweetSpotZeroMeanBclk    = $vfMod.sweetSpotZeroMeanBclk
                    ceilingLimitBclk         = $vfMod.ceilingLimitBclk
                    strongestCores           = @($vfMod.strongestCores)
                    bottleneckCores          = @($vfMod.bottleneckCores)
                    predictedAvgFinalCo      = [double]$vfMod.predictedAvgFinalCo
                    predictedPeakFmaxMhz     = [int]$vfMod.predictedPeakFmaxMhz
                    exceedsCeilingCores      = [int]$vfMod.exceedsCeilingCores
                    predictedCores           = @($vfMod.predictedCores)
                    sweetSpotPeakFmaxMhz     = [int]$vfSweetPred.predictedPeakFmaxMhz
                    sweetSpotAvgFinalCo      = [double]$vfSweetPred.predictedAvgFinalCo
                    sweetSpotCores           = @($vfSweetPred.predictedCores)
                    seedEnabled              = $vfSeedUsed
                }

                $srcBclkStr = (@($vfMod.sourceBclks | ForEach-Object { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} MHz', [double]$_) })) -join ', '
                $ssWeakFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1} MHz', $ssBclk)
                $ssMeanFmt = if ($null -ne $vfMod.sweetSpotZeroMeanBclk) { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1} MHz', [double]$vfMod.sweetSpotZeroMeanBclk) } else { 'N/A' }
                $ceilFmt = if ($null -ne $vfMod.ceilingLimitBclk) { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '~{0:F1} MHz', [double]$vfMod.ceilingLimitBclk) } else { '> 107.0 MHz' }
                $ssPeakTag = if ($null -ne $vfSweetPred -and [int](Get-Prop $vfSweetPred 'predictedPeakFmaxMhz' 0) -gt 0) { " (~$($vfSweetPred.predictedPeakFmaxMhz) MHz peak)" } else { '' }
                $vfStrongClean = @(Get-Prop $vfMod 'strongestCores' @() | Where-Object { $null -ne $_ })
                $vfBottleClean = @(Get-Prop $vfMod 'bottleneckCores' @() | Where-Object { $null -ne $_ })
                $vfPredCoresClean = @(Get-Prop $vfMod 'predictedCores' @() | Where-Object { $null -ne $_ })
                $vfSweetCoresClean = if ($null -ne $vfSweetPred) { @(Get-Prop $vfSweetPred 'predictedCores' @() | Where-Object { $null -ne $_ }) } else { @() }
                $strongStr = if ($vfStrongClean.Count -gt 0) { (@($vfStrongClean | ForEach-Object { "Core $_" }) -join ', ') } else { 'Uniform across cores' }
                $bottleStr = if ($vfBottleClean.Count -gt 0) { (@($vfBottleClean | ForEach-Object { "Core $_" }) -join ', ') } else { 'Uniform across cores' }
                $curBclkFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} MHz', $bclkMhz)

                [void]$md.AppendLine("")
                [void]$md.AppendLine("## $nextMdSecNum. Silicon V/F Memory & BCLK2 Sweet-Spot Summary")
                [void]$md.AppendLine("")
                [void]$md.AppendLine("- **Learned Silicon History:** **$($vfMod.runCount)** completed run(s) consolidated into **$($vfMod.knotCount)** BCLK knot(s): ``$srcBclkStr``")
                [void]$md.AppendLine("- **Zero-CO Sweet-Spot BCLK (Weakest Core <= 0 CO):** ``$ssWeakFmt``$ssPeakTag | **Mean Zero-CO BCLK:** ``$ssMeanFmt`` | **+15 CO Ceiling:** ``$ceilFmt``")
                [void]$md.AppendLine("- **Per-Core Silicon Strength:** Strongest: **$strongStr** | Bottleneck: **$bottleStr**")
                if ($vfSeedUsed) {
                    [void]$md.AppendLine("- **Smart V/F Seeding (This Run):** Active (``$($vfMod.confidence)`` confidence, ``+/-$($vfMod.uncertaintyCo)`` CO uncertainty)")
                }
                [void]$md.AppendLine("")
                [void]$md.AppendLine("| Logical Core | Relative Strength | Predicted CO @ Sweet Spot ($ssWeakFmt) | Predicted CO @ Current ($curBclkFmt) |")
                [void]$md.AppendLine("|---:|---:|---:|---:|")
                for ($vi = 0; $vi -lt $vfPredCoresClean.Count; $vi++) {
                    $curPc = $vfPredCoresClean[$vi]
                    $ssPc = if ($vi -lt $vfSweetCoresClean.Count) { $vfSweetCoresClean[$vi] } else { $curPc }
                    $rdNum = [double]$curPc.relDelta
                    $rdStr = if ($rdNum -gt 0) { '+' + [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $rdNum) } else { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $rdNum) }
                    [void]$md.AppendLine("| Core $($curPc.logicalCore) | ``$rdStr`` CO | **$(Format-SignedCo $ssPc.predFinal)** | $(Format-SignedCo $curPc.predFinal) |")
                }
            }
        }
        catch {
            $vfReportObj = $null
        }
    }

    Set-Content -Path $mdPath -Value $md.ToString() -Encoding utf8NoBOM

    # --- 2. One-click Software Apply Script (ONLY written on COMPLETED runs; never overwrites verified script mid-run; REMOVED on ABORTED runs!) ---
    $verifiedCoreRows = @($coreRows | Where-Object { $null -ne $_.FinalCo })
    $allCoresVerified = ($coreRows.Count -gt 0 -and $verifiedCoreRows.Count -eq $coreRows.Count)
    $mapStr = ($coreRows | ForEach-Object { "$($_.LogicalCore):$(if ($null -ne $_.FinalCo) { $_.FinalCo } else { 0 })" }) -join ','
    $pboArgs = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $pbo) {
        $pSelName = [string](Get-Prop $pbo 'selectedName' 'BIOS_Current')
        $pFmaxStepped = [bool](Get-Prop $pbo 'fmaxSteppedDown' $false)
        $pPpt = Get-Prop $pbo 'ppt' $null
        $pTdc = Get-Prop $pbo 'tdc' $null
        $pEdc = Get-Prop $pbo 'edc' $null
        $pFmax = Get-Prop $pbo 'fmaxMhz' $null
        if ($null -ne $pPpt) { $pboArgs.Add("--ppt $pPpt") }
        if ($null -ne $pTdc) { $pboArgs.Add("--tdc $pTdc") }
        if ($null -ne $pEdc) { $pboArgs.Add("--edc $pEdc") }
        # NEVER emit --fmax on ANY X3D CPU (Zen 4 or Zen 5 9950X3D), on BIOS_Current, or when FMax was not stepped down!
        if ((-not $isX3d) -and ($pSelName -ne 'BIOS_Current') -and $pFmaxStepped -and ($null -ne $pFmax)) {
            $pboArgs.Add("--fmax $pFmax")
        }
    }
    # Always enforce effective thermal cap (critical for X3D 87C/90C V-Cache protection!)
    $pboArgs.Add("--tctl $([int]$effMaxTemp)")
    $pboCmd = "& `$smuCtl set-pbo $($pboArgs -join ' ')"
    $csApplyBlock = ''
    if ($csTuned -and (-not [string]::IsNullOrWhiteSpace($csSpec))) {
        $csSpecEsc = $csSpec.Replace("'", "''")
        $csApplyBlock = @"

`$global:LASTEXITCODE = 0
& `$smuCtl set-cs --spec '$csSpecEsc'
`$csExit = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue
if (`$null -ne `$csExit -and [int]`$csExit -ne 0) { Write-Warning "set-cs returned exit code `$csExit (continuing with verified per-core CO active)." }
"@
    }

    $expCpuNameEsc = ($cpuName.Trim()).Replace("'", "''")
    $expCpuidEsc = (([string](Get-Prop $hw 'cpuid' '')).Trim()).Replace("'", "''")
    $expCoresNum = [int]$coreCount
    $expBclkLit = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F3}', $bclkMhz)
    $hasCppcRanks = @($coreRows | Where-Object { [int]$_.CppcRank -gt 0 }).Count -gt 0
    $expSiliconVec = if ($hasCppcRanks) {
        ($coreRows | ForEach-Object { "$($_.Ccd):$($_.PhysicalSlot):$($_.CppcRank)" }) -join ','
    } else { '' }
    $expSiliconVecEsc = $expSiliconVec.Replace("'", "''")
    # Gate physical slot map on real hardware topology metadata ($hasCppcRanks) just like $expSiliconVec
    # so compact UV1:/history profiles without wafer-harvesting slot maps never false-trip exit 42 on 6C/12C CPUs!
    $slotMapSpec = if ($hasCppcRanks) {
        ($coreRows | ForEach-Object { "$($_.Ccd):$($_.PhysicalSlot)=$(if ($null -ne $_.FinalCo) { $_.FinalCo } else { 0 })" }) -join ','
    } else { '' }
    $slotMapSpecEsc = $slotMapSpec.Replace("'", "''")

    $escapedFallbackSmu = ([string]$Config.Paths.SmuCtlExe).Replace("'", "''")
    $applyScriptWritten = $false
    if ($isAborted -and (Test-Path -Path $applyPath)) {
        Remove-Item -Path $applyPath -Force -ErrorAction SilentlyContinue
    }
    if ($isCompleted) {
        $applyScript = @"
#Requires -Version 7.0
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Applies the winning per-core Curve Optimizer & PBO profile discovered by Undervolty via SmuCtl.
    Includes a 5-Layer Silicon & BCLK Guard (CPU model, CPUID, physical core count / BIOS Game Mode
    slot remapping, factory-fused per-core ccd:slot:CPPC vector, and live eCLK/BCLK drift guard) so
    swapping CPUs or changing BIOS BCLK2 NEVER applies mismatched CO offsets!
    NOTE: SMU changes are volatile (cleared on reboot). For permanent settings, enter values in BIOS per FINAL_REPORT.md,
    or install silent boot auto-apply with anti-bootloop protection via scripts\Install-BootOverclock.ps1 -Install.
#>
param(
    [switch]`$ForceCpuMismatch,
    [switch]`$IgnoreSiliconVector,
    [switch]`$ForceBclkMismatch,
    [Nullable[double]]`$LiveBclkMhzOverride = `$null,
    [string]`$SmuCtlPathOverride = ''
)
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'

function Get-SafeProp {
    param(`$Obj, [string]`$Name, `$Default = `$null)
    if (`$null -eq `$Obj) { return `$Default }
    if (`$Obj -is [System.Collections.IDictionary]) {
        if (`$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }
        return `$Default
    }
    `$p = `$Obj.PSObject.Properties[`$Name]
    if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }
    return `$Default
}

`$expectedCpuName       = '$expCpuNameEsc'
`$expectedCpuid         = '$expCpuidEsc'
`$expectedPhysicalCores = $expCoresNum
`$expectedSiliconVector = '$expSiliconVecEsc'
`$tunedSlotMapSpec      = '$slotMapSpecEsc'
`$expectedBclkMhz       = [double]$expBclkLit

`$tunedSlotMap = @{}
foreach (`$entry in (`$tunedSlotMapSpec -split ',')) {
    if (`$entry -match '^(\d+:\d+)=(-?\d+)$') {
        `$tunedSlotMap[`$Matches[1]] = [int]`$Matches[2]
    }
}

`$relSmuCtl = Join-Path (Split-Path -Path `$PSScriptRoot -Parent) 'bin\SmuCtl\SmuCtl.exe'
`$pdSmuCtl = Join-Path `$PSScriptRoot 'SmuCtl\SmuCtl.exe'
`$fallbackSmuCtl = '$escapedFallbackSmu'
`$smuCtl = if (-not [string]::IsNullOrWhiteSpace(`$SmuCtlPathOverride)) {
    `$SmuCtlPathOverride
} elseif (Test-Path -Path `$pdSmuCtl) {
    `$pdSmuCtl
} elseif (Test-Path -Path `$relSmuCtl) {
    `$relSmuCtl
} else {
    `$fallbackSmuCtl
}
if (-not (Test-Path -Path `$smuCtl)) {
    throw "SmuCtl.exe not found at '`$pdSmuCtl', '`$relSmuCtl', or '`$fallbackSmuCtl'."
}

`$effectiveCoMap = "$mapStr"

# Hardware Silicon Identity Guard (prevents applying old CO map after a CPU upgrade or same-model RMA swap,
# while smartly remapping active physical slots when BIOS Game Mode / Downcore disables a CCD!)
if (-not `$ForceCpuMismatch) {
    `$global:LASTEXITCODE = 0
    `$infoRaw = (& `$smuCtl info 2>&1 | Out-String)
    `$infoExit = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue
    if (`$null -ne `$infoExit -and [int]`$infoExit -ne 0) {
        throw "Failed to query live CPU identity via SmuCtl info before applying CO (exit `$infoExit): `$infoRaw"
    }
    `$liveInfo = `$infoRaw | ConvertFrom-Json
    `$liveCpuObj  = Get-SafeProp `$liveInfo 'cpu' `$null
    `$liveTopoObj = Get-SafeProp `$liveInfo 'topology' `$null
    `$liveCpuName = ([string](Get-SafeProp `$liveCpuObj 'name' '')).Trim()
    `$liveCpuid   = ([string](Get-SafeProp `$liveCpuObj 'cpuid' '')).Trim()
    `$liveCores   = [int](Get-SafeProp `$liveTopoObj 'physicalCores' 0)
    `$rawCores    = Get-SafeProp `$liveInfo 'cores' `$null
    if (`$null -eq `$rawCores) { `$rawCores = Get-SafeProp `$liveTopoObj 'cores' `$null }
    `$liveCoresArr = @(if (`$null -ne `$rawCores) { `$rawCores })

    `$mismatches = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace(`$expectedCpuName) -and -not [string]::IsNullOrWhiteSpace(`$liveCpuName) -and `$liveCpuName -ne `$expectedCpuName) {
        `$mismatches.Add("CPU model changed (expected '`$expectedCpuName', found '`$liveCpuName')")
    }
    if (-not [string]::IsNullOrWhiteSpace(`$expectedCpuid) -and -not [string]::IsNullOrWhiteSpace(`$liveCpuid) -and `$liveCpuid -ne `$expectedCpuid) {
        `$mismatches.Add("CPUID changed (expected '`$expectedCpuid', found '`$liveCpuid')")
    }

    if (`$mismatches.Count -eq 0) {
        if (`$expectedPhysicalCores -gt 0 -and `$liveCores -gt `$expectedPhysicalCores) {
            `$mismatches.Add("Active physical core count increased (tuned for `$expectedPhysicalCores cores, found `$liveCores — untuned cores present; re-run Undervolty with all cores enabled)")
        }
        elseif (`$expectedPhysicalCores -gt 0 -and `$liveCores -gt 0 -and `$liveCores -lt `$expectedPhysicalCores) {
            # Same CPU model & CPUID with fewer active cores -> BIOS Game Mode / X3D Turbo Mode / Downcore Control!
            `$remapped = [System.Collections.Generic.List[string]]::new()
            `$unknownSlots = [System.Collections.Generic.List[string]]::new()
            foreach (`$lc in (`$liveCoresArr | Sort-Object { [int](Get-SafeProp `$_ 'logicalCore' 0) })) {
                `$lcIdx = [int](Get-SafeProp `$lc 'logicalCore' 0)
                `$lcKey = "`$([int](Get-SafeProp `$lc 'ccd' 0)):`$([int](Get-SafeProp `$lc 'physicalSlot' `$lcIdx))"
                if (`$tunedSlotMap.ContainsKey(`$lcKey)) {
                    `$remapped.Add("`${lcIdx}:`$(`$tunedSlotMap[`$lcKey])")
                } else {
                    `$unknownSlots.Add(`$lcKey)
                }
            }
            if (`$unknownSlots.Count -gt 0 -or `$remapped.Count -eq 0) {
                `$mismatches.Add("Fewer active cores (`$liveCores vs `$expectedPhysicalCores) and active slot(s) '`$(`$unknownSlots -join ',')' were not present on the tuned CPU die")
            } else {
                `$effectiveCoMap = `$remapped -join ','
                Write-Host "[INFO] BIOS Game Mode / Downcore detected (`$liveCores of `$expectedPhysicalCores cores active on `$liveCpuName) — remapped verified CO by physical slot: `$effectiveCoMap" -ForegroundColor Yellow
            }
        }
        else {
            # Exact core count match: verify physical die slot map + factory wafer-fused CPPC vector (catches same-model RMA swaps!)
            if (`$tunedSlotMap.Count -gt 0 -and `$liveCoresArr.Count -gt 0) {
                `$badSlots = [System.Collections.Generic.List[string]]::new()
                foreach (`$lc in `$liveCoresArr) {
                    `$lcIdx = [int](Get-SafeProp `$lc 'logicalCore' 0)
                    `$lcKey = "`$([int](Get-SafeProp `$lc 'ccd' 0)):`$([int](Get-SafeProp `$lc 'physicalSlot' `$lcIdx))"
                    if (-not `$tunedSlotMap.ContainsKey(`$lcKey)) { `$badSlots.Add(`$lcKey) }
                }
                if (`$badSlots.Count -gt 0) {
                    `$mismatches.Add("Physical die slot harvesting map changed (unexpected active slot(s): `$(`$badSlots -join ',')) — different physical CPU die detected")
                }
            }
            if (`$mismatches.Count -eq 0 -and (-not `$IgnoreSiliconVector) -and (-not [string]::IsNullOrWhiteSpace(`$expectedSiliconVector)) -and `$liveCoresArr.Count -gt 0) {
                `$liveHasCppc = @(`$liveCoresArr | Where-Object { [int](Get-SafeProp `$_ 'cppcPerfRank' 0) -gt 0 }).Count -gt 0
                if (`$liveHasCppc) {
                    `$liveVec = (`$liveCoresArr | Sort-Object { [int](Get-SafeProp `$_ 'logicalCore' 0) } | ForEach-Object {
                        "`$([int](Get-SafeProp `$_ 'ccd' 0)):`$([int](Get-SafeProp `$_ 'physicalSlot' 0)):`$([int](Get-SafeProp `$_ 'cppcPerfRank' 0))"
                    }) -join ','
                    if (`$liveVec -ne `$expectedSiliconVector) {
                        `$mismatches.Add("Per-core silicon slot/CPPC vector changed (expected '`$expectedSiliconVector', found '`$liveVec') — possible same-model RMA CPU swap")
                    }
                }
            }
        }
    }

    if (`$mismatches.Count -gt 0) {
        `$msg = "[CPU_SWAP_DETECTED] Refusing to apply Curve Optimizer profile tuned for '`$expectedCpuName' onto '`$liveCpuName': " + (`$mismatches -join '; ') + ". Re-run Undervolty on the new CPU (or pass -ForceCpuMismatch / -IgnoreSiliconVector to override)."
        Write-Error `$msg -ErrorAction Continue
        exit 42
    }
}

# Layer 5: Live eCLK / BCLK Drift Guard (refuses applying a BCLK 100 CO map onto BCLK2 105.5 MHz silicon or vice versa!)
if ((-not `$ForceCpuMismatch) -and (-not `$ForceBclkMismatch) -and `$expectedBclkMhz -ge 95.0 -and (`$null -ne `$LiveBclkMhzOverride -or [string]::IsNullOrWhiteSpace(`$SmuCtlPathOverride))) {
    `$liveBclkNow = `$null
    if (`$null -ne `$LiveBclkMhzOverride) {
        `$liveBclkNow = [double]`$LiveBclkMhzOverride
    }
    else {
        try {
            `$regCpu = Get-ItemProperty -Path 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -Name '~MHz' -ErrorAction SilentlyContinue
            `$wmiCpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
            `$rMhz = if (`$null -ne `$regCpu) { [double](Get-SafeProp `$regCpu '~MHz' 0) } else { 0.0 }
            `$mMhz = if (`$null -ne `$wmiCpu) { [double](Get-SafeProp `$wmiCpu 'MaxClockSpeed' 0) } else { 0.0 }
            if (`$rMhz -gt 0.0 -and `$mMhz -gt 0.0) {
                `$calcBclk = [Math]::Round(100.0 * (`$rMhz / `$mMhz), 3)
                if (`$calcBclk -ge 95.0 -and `$calcBclk -le 120.0) {
                    `$liveBclkNow = if ([Math]::Abs(`$calcBclk - 100.0) -lt 0.25) { 100.0 } else { `$calcBclk }
                }
            }
        } catch {}
    }
    if (`$null -ne `$liveBclkNow -and [Math]::Abs(`$liveBclkNow - `$expectedBclkMhz) -ge 0.5) {
        `$bMsg = ("[BCLK_DRIFT_DETECTED] Refusing to apply Curve Optimizer profile tuned at BCLK {0:F2} MHz onto live BCLK {1:F2} MHz (drift >= 0.5 MHz). Activate a matching Profile Vault entry or pass -ForceBclkMismatch to override." -f `$expectedBclkMhz, `$liveBclkNow)
        Write-Error `$bMsg -ErrorAction Continue
        exit 43
    }
}

Write-Host "Applying winning PBO (Thermal Cap $([int]$effMaxTemp)C) & Per-Core Curve Optimizer profile (`$effectiveCoMap)..." -ForegroundColor Cyan
`$global:LASTEXITCODE = 0
$pboCmd
`$pboExit = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue
if (`$null -ne `$pboExit -and [int]`$pboExit -ne 0) { Write-Warning "set-pbo returned exit code `$pboExit (continuing to apply CO map)." }

`$global:LASTEXITCODE = 0
& `$smuCtl set-co --map `$effectiveCoMap
`$coExit = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue
if (`$null -ne `$coExit -and [int]`$coExit -ne 0) { throw "Failed to apply Curve Optimizer map: `$effectiveCoMap (exit `$coExit)" }$csApplyBlock
Write-Host "Profile applied and verified on hardware!" -ForegroundColor Green
"@
        Set-Content -Path $applyPath -Value $applyScript -Encoding utf8NoBOM
        $applyScriptWritten = $true

        # Refresh boot_auto_apply.json metadata when a COMPLETED run updates coMap/profileName/userSafetyAddCo for the SAME CPU!
        $bootMetaPath = Join-Path $Config.Paths.StateDir 'boot_auto_apply.json'
        if (Test-Path -Path $bootMetaPath) {
            try {
                $bmHt = Read-JsonShared -Path $bootMetaPath -AsHashtable
                if ($null -ne $bmHt) {
                    $bmCpu = Convert-NormalizedCpuName ([string](Get-Prop $bmHt 'cpuName' ''))
                    $bmCpuid = Convert-NormalizedCpuid ([string](Get-Prop $bmHt 'cpuid' ''))
                    $curCpuNorm = Convert-NormalizedCpuName $cpuName
                    $curCpuidNorm = Convert-NormalizedCpuid ([string](Get-Prop $hw 'cpuid' ''))
                    $sameCpu = ((-not [string]::IsNullOrWhiteSpace($bmCpu)) -and ($bmCpu -ieq $curCpuNorm)) -and
                               ([string]::IsNullOrWhiteSpace($bmCpuid) -or [string]::IsNullOrWhiteSpace($curCpuidNorm) -or ($bmCpuid -ieq $curCpuidNorm))
                    if ($sameCpu) {
                        $bmHt['coMap'] = $mapStr
                        $bmHt['profileName'] = [string](Get-Prop $State 'profileName' $Config.ProfileName)
                        $bmHt['userSafetyAddCo'] = $userSafetyAdd
                        $bmHt['bclkMhz'] = $bclkMhz
                        if (-not [string]::IsNullOrWhiteSpace($expSiliconVec)) { $bmHt['siliconVector'] = $expSiliconVec }
                        $bmHt['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
                        Save-JsonAtomic -Path $bootMetaPath -Data $bmHt
                        if (Get-Command Sync-BootAutoApplyProgramDataMirror -ErrorAction SilentlyContinue) {
                            [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $bootMetaPath -Data $bmHt)
                        }
                        # Keep ACL-locked %ProgramData%\Undervolty\Apply-FinalOverclock.ps1 synced on same-CPU completion
                        try {
                            $isAdmSync = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                            $tmpRootSync = [System.IO.Path]::GetTempPath().TrimEnd('\', '/')
                            $isTempSync = (-not [string]::IsNullOrWhiteSpace($tmpRootSync)) -and $bootMetaPath.StartsWith($tmpRootSync, [System.StringComparison]::OrdinalIgnoreCase)
                            if ($isAdmSync -and (-not $isTempSync) -and (-not [string]::IsNullOrWhiteSpace($env:ProgramData))) {
                                $pdApplyPath = Join-Path $env:ProgramData 'Undervolty\Apply-FinalOverclock.ps1'
                                if (Test-Path -Path (Split-Path -Path $pdApplyPath -Parent)) {
                                    Copy-Item -Path $applyPath -Destination $pdApplyPath -Force -ErrorAction SilentlyContinue
                                }
                            }
                        } catch {}
                    }
                }
            } catch {}
        }
    }

    # --- 3. CoreCycler v0.11 compatible reference snippet (NEVER emits unverified roughLimit on ABORTED runs!) ---
    if ($allCoresVerified -and (-not $isAborted)) {
        $ccValues = ($coreRows | ForEach-Object { "$($_.FinalCo)" }) -join ', '
        $ccHeader = "; Final recommended per-core Curve Optimizer values (+$buf safety buffer):"
    }
    else {
        $ccValues = ((0..([Math]::Max(0, $coreCount - 1))) | ForEach-Object { '0' }) -join ', '
        $ccHeader = "; WARNING: Run status=$statusStr — no verified Curve Optimizer profile available; defaulted safely to stock CO=0:"
    }
    $ccSnippet = @"
; Exported by Undervolty on $([DateTime]::UtcNow.ToString('O'))
$ccHeader
; Logical cores 0..$([Math]::Max(0, $coreCount - 1)): $ccValues
[AutomaticTestMode]
startValues = $ccValues
"@
    Set-Content -Path $ccPath -Value $ccSnippet -Encoding utf8NoBOM

    # --- 4. Self-Contained Interactive HTML Dashboard ---
    $cheatText = ''
    $cheatQrUrl = ''
    $cheatQrSvg = ''
    if ($isCompleted -and $allCoresVerified -and (Get-Command Get-QrCodeSvg -ErrorAction SilentlyContinue)) {
        try {
            $coArr = [int[]]@($coreRows | ForEach-Object { [int]$_.FinalCo })
            $cheatText = Get-BiosCheatSheetQrPayload -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pbo 'ppt' $null) -ThermalCapC ([int]$effMaxTemp)
            $qrCsSpec = if ($csTuned -and (-not [string]::IsNullOrWhiteSpace($csSpec))) { $csSpec } else { '' }
            $qrProfName = [string](Get-Prop $State 'profileName' 'Custom')
            $qrAvgCoVal = if ($coArr.Count -gt 0) { ($coArr | Measure-Object -Average).Average } else { 0.0 }
            $qrAvgCoStr = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', [double]$qrAvgCoVal)
            $cheatQrUrl = if (Get-Command Get-BiosCheatSheetQrUrl -ErrorAction SilentlyContinue) {
                Get-BiosCheatSheetQrUrl -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pbo 'ppt' $null) -ThermalCapC ([int]$effMaxTemp) -CurveShaperSpec $qrCsSpec -CpuName $cpuName -BclkMhz $bclkMhz -ProfileLabel "$qrProfName (Avg CO $qrAvgCoStr)"
            } else { $cheatText }
            $cheatQrSvg = Get-QrCodeSvg -Text $cheatQrUrl -QuietZone 2
        } catch {}
    }

    $stateJsonEmbedded = ConvertTo-SafeEmbeddedJson -InputObject $State -Depth 12
    $rowsJsonEmbedded = ConvertTo-SafeEmbeddedJson -InputObject $coreRows.ToArray() -Depth 6
    $metaObj = [ordered]@{
        isX3d               = $isX3d
        archGeneration      = $archGen
        ccds                = $ccds
        bclkMhz             = $bclkMhz
        truePeakFmaxMhz     = $truePeakFmaxMhz
        abortCategory       = $abortCategory
        effectiveMaxTempC   = $effMaxTemp
        safetyBufferCo      = $buf
        userSafetyAddCo     = $userSafetyAdd
        biosCheatSheetText  = $cheatText
        biosCheatSheetQrUrl = $cheatQrUrl
        biosCheatSheetQrSvg = $cheatQrSvg
        runHistory          = @($runHistoryList)
        siliconIntelligence = $vfReportObj
        curveShaper         = if ($csTuned -and (-not [string]::IsNullOrWhiteSpace($csSpec))) {
            [ordered]@{
                tuned         = $true
                spec          = $csSpec
                medFreqFinal  = $csMedFinal
                highFreqFinal = $csHighFinal
                maxFreqFinal  = $csMaxFinal
                medFreqRaw    = $csMedRaw
                highFreqRaw   = $csHighRaw
                maxFreqRaw    = $csMaxRaw
            }
        } else { $null }
        progress          = [ordered]@{
            phaseIndex            = $progressInfo.PhaseIndex
            totalPhases           = $progressInfo.TotalPhases
            percentComplete       = $progressInfo.PercentComplete
            estimatedRemainingMin = $progressInfo.EstimatedRemainingMin
            etaText               = $progressInfo.EtaText
            activeStageLabel      = $progressInfo.ActiveStageLabel
        }
        biosGuide         = [ordered]@{
            vendor             = $biosGuide.Vendor
            entryKey           = $biosGuide.EntryKey
            pboPath            = $biosGuide.PboPath
            curveOptimizerPath = $biosGuide.CurveOptimizerPath
            menuNote           = $biosGuide.MenuNote
            saveKey            = $biosGuide.SaveKey
        }
    }
    $metaJsonEmbedded = ConvertTo-SafeEmbeddedJson -InputObject $metaObj -Depth 6

    $statusBadgeClass = if ($statusStr -eq 'COMPLETED') { 'ok' } elseif ($statusStr -like 'ABORTED*') { 'err' } else { 'run' }
    $updatedIso = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss')
    $thermalBadgeHtml = if ($isX3d) {
        "<span class=`"badge x3d`">X3D Auto Cap: $([int]$effMaxTemp)&deg;C</span>"
    } else {
        "<span class=`"badge`">Thermal Cap: $([int]$effMaxTemp)&deg;C</span>"
    }
    $upgBadgeHtml = if (-not [string]::IsNullOrWhiteSpace($upgFrom)) {
        "<span class=`"badge ok`">Deepened from $(ConvertTo-HtmlSafe $upgFrom)</span>"
    } else { '' }

    $htmlTemplate = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Undervolty Dashboard — __CPU_NAME__</title>
<style>
  :root {
    --bg: #0b0f17; --card: #131a27; --border: #233047; --text: #e6edf7;
    --muted: #8fa3bf; --accent: #38bdf8; --green: #34d399; --amber: #fbbf24;
    --red: #f87171; --purple: #a78bfa;
  }
  * { box-sizing: border-box; }
  html, body { max-width: 100%; overflow-x: hidden; }
  body { margin: 0; font-family: 'Segoe UI', system-ui, -apple-system, sans-serif; background: var(--bg); color: var(--text); line-height: 1.5; padding: 24px; }
  .wrap { max-width: 1320px; width: 100%; margin: 0 auto; }
  h1 { margin: 0 0 6px; font-size: 26px; letter-spacing: -0.02em; }
  .rep-head { display: flex; align-items: center; gap: 11px; margin-bottom: 10px; }
  .rep-logo { width: 38px; height: 38px; flex-shrink: 0; border-radius: 10px; display: grid; place-items: center; box-shadow: 0 0 18px rgba(56,189,248,.22); }
  .rep-logo svg { width: 100%; height: 100%; display: block; }
  .hw-spec-bar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px 16px; padding: 8px 12px; margin-bottom: 12px; border-radius: 11px; background: rgba(19,26,39,.88); border: 1px solid var(--border); min-width: 0; max-width: 100%; }
  .hw-item { display: flex; flex-wrap: wrap; align-items: center; gap: 5px 7px; min-width: 0; max-width: 100%; }
  .hw-item + .hw-item { padding-left: 16px; border-left: 1px solid var(--border); }
  .hw-k { display: inline-flex; align-items: center; font-size: 10px; font-weight: 800; letter-spacing: .07em; text-transform: uppercase; color: var(--accent); background: rgba(56,189,248,.10); border: 1px solid rgba(56,189,248,.28); border-radius: 5px; padding: 2px 6px; flex-shrink: 0; white-space: nowrap; }
  .hw-v { font-size: 13px; font-weight: 700; color: #f1f5f9; min-width: 0; overflow-wrap: break-word; word-break: normal; }
  .hw-meta { display: inline-flex; flex-wrap: wrap; align-items: center; gap: 4px; }
  .hw-tag { display: inline-flex; align-items: center; font-size: 11px; font-weight: 600; color: #cbd5e1; background: rgba(30,41,59,.85); border: 1px solid rgba(51,65,85,.85); border-radius: 6px; padding: 1px 6px; white-space: nowrap; font-variant-numeric: tabular-nums; }
  .hw-tag.eclk { color: #fde68a; background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.42); }
  @media (max-width: 640px) { .hw-spec-bar { flex-direction: column; align-items: stretch; gap: 6px; padding: 8px 10px; } .hw-item + .hw-item { padding-left: 0; border-left: none; padding-top: 6px; border-top: 1px solid rgba(35,48,71,.85); } }
  .sub { color: var(--muted); font-size: 14px; margin-bottom: 16px; display: flex; flex-wrap: wrap; align-items: center; gap: 8px; overflow-wrap: break-word; }
  .badge { display: inline-flex; align-items: center; padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; line-height: 1.25; background: #1e293b; border: 1px solid var(--border); max-width: 100%; overflow-wrap: break-word; word-break: normal; }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); }
  .badge.run { color: var(--accent); border-color: rgba(56,189,248,.4); }
  .badge.err { color: var(--red); border-color: rgba(248,113,113,.5); }
  .badge.x3d { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.45); }
  .badge.vcache { color: var(--purple); background: rgba(167,139,250,.14); border-color: rgba(167,139,250,.4); font-size: 11px; padding: 3px 8px; white-space: nowrap; }
  .badge.ccd-freq { color: #93c5fd; background: rgba(56,189,248,.11); border-color: rgba(56,189,248,.34); font-size: 11px; padding: 3px 8px; white-space: nowrap; }
  .progress-wrap { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 12px 16px; margin-bottom: 18px; }
  .progress-head { display: flex; flex-wrap: wrap; justify-content: space-between; gap: 6px; font-size: 13px; margin-bottom: 8px; color: var(--muted); }
  .progress-bar { height: 8px; background: #1e293b; border-radius: 999px; overflow: hidden; }
  .progress-fill { height: 100%; background: linear-gradient(90deg, var(--accent), var(--green)); border-radius: 999px; transition: width .3s ease; }
  .alert-err { background: rgba(248,113,113,.12); border: 1px solid rgba(248,113,113,.45); color: #fecaca; border-radius: 12px; padding: 14px 18px; margin-bottom: 20px; overflow-wrap: anywhere; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 210px), 1fr)); gap: 14px; margin-bottom: 22px; }
  .card { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 16px 18px; min-width: 0; max-width: 100%; }
  .kpi-label { font-size: 12px; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); }
  .kpi-val { font-size: 25px; font-weight: 700; margin-top: 4px; overflow-wrap: anywhere; }
  .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 2px; overflow-wrap: anywhere; }
  h2 { font-size: 17px; margin: 0 0 12px; color: #f8fafc; overflow-wrap: anywhere; }
  .two-col { display: grid; grid-template-columns: minmax(0, 1.25fr) minmax(0, 1fr); gap: 16px; margin-bottom: 22px; }
  @media (max-width: 920px) { .two-col { grid-template-columns: minmax(0, 1fr); } }
  .table-scroll { width: 100%; max-width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 9px 10px; text-align: left; border-bottom: 1px solid var(--border); vertical-align: middle; }
  th { color: var(--muted); font-weight: 600; font-size: 12px; text-transform: uppercase; letter-spacing: .04em; white-space: nowrap; }
  tr:hover td { background: rgba(56,189,248,.05); }
  table .badge, table .co-pill { white-space: nowrap; overflow-wrap: normal; word-break: normal; max-width: none; flex-shrink: 0; }
  #coreTable th, #coreTable td { white-space: nowrap; }
  #historyTable th, #historyTable td { white-space: nowrap; }
  #historyTable td.hist-comap { white-space: normal; min-width: 340px; max-width: 480px; line-height: 1.45; word-break: normal; overflow-wrap: normal; }
  #crashTable td:nth-child(1), #crashTable td:nth-child(3) { white-space: nowrap; }
  #crashTable td:nth-child(4) { min-width: 180px; }
  #benchTable td:first-child { min-width: 165px; }
  .num { text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }
  .co-pill { display: inline-block; padding: 2px 9px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.14); color: var(--green); white-space: nowrap; }
  .legend { display: flex; gap: 14px; flex-wrap: wrap; font-size: 12px; color: var(--muted); margin-bottom: 10px; }
  .dot { display: inline-block; width: 10px; height: 10px; border-radius: 3px; margin-right: 5px; vertical-align: middle; }
  select { background: #0f172a; color: var(--text); border: 1px solid var(--border); border-radius: 6px; padding: 5px 10px; font-size: 13px; max-width: 100%; }
  svg { width: 100%; height: auto; display: block; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
  .bios-box { background: #0f172a; border: 1px solid var(--border); border-radius: 10px; padding: 14px 16px; font-size: 13px; color: #cbd5e1; overflow-wrap: anywhere; word-break: break-word; }
  .bios-box ol { margin: 8px 0 0; padding-left: 20px; }
  .bios-box li { margin-bottom: 6px; }
  .sl-card { background: linear-gradient(135deg, rgba(56,189,248,.12), rgba(251,191,36,.12)); border: 1px solid rgba(251,191,36,.42); border-radius: 12px; padding: 16px 18px; margin-bottom: 20px; }
  .sl-top { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 10px; margin-bottom: 10px; }
  .sl-tier { font-size: 20px; font-weight: 800; color: #fde68a; }
  .sl-gauge { position: relative; height: 10px; border-radius: 999px; background: linear-gradient(90deg, #94a3b8 0%, #38bdf8 45%, #fbbf24 78%, #34d399 100%); margin: 10px 0 8px; }
  .sl-marker { position: absolute; top: -4px; width: 18px; height: 18px; border-radius: 50%; background: #fff; border: 3px solid #0b0f17; box-shadow: 0 0 12px rgba(255,255,255,.8); transform: translateX(-50%); }
  .sl-meta { display: flex; flex-wrap: wrap; gap: 18px; font-size: 13px; color: #cbd5e1; }
  .next-card { background: linear-gradient(135deg, rgba(52,211,153,.11), rgba(56,189,248,.10)); border: 1px solid rgba(52,211,153,.45); border-radius: 12px; padding: 16px 18px; margin-bottom: 20px; }
  .next-grid { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1.35fr); gap: 16px; margin-top: 10px; }
  @media (max-width: 920px) { .next-grid { grid-template-columns: minmax(0, 1fr); } }
  .path-box { background: #0f172a; border: 1px solid var(--border); border-radius: 10px; padding: 13px 15px; font-size: 13px; color: #cbd5e1; min-width: 0; max-width: 100%; overflow-wrap: anywhere; word-break: break-word; }
  .path-box h3 { margin: 0 0 6px; font-size: 14px; color: #f8fafc; }
  .path-box ol { margin: 8px 0 0; padding-left: 18px; }
  .path-box li { margin-bottom: 5px; }
  .bios-flex { display: flex; gap: 14px; align-items: flex-start; flex-wrap: wrap; }
  .qr-box { width: 128px; flex-shrink: 0; text-align: center; background: #090e18; border: 1px solid var(--border); border-radius: 8px; padding: 7px; }
  .qr-box svg { width: 110px; height: 110px; margin: 0 auto 5px; border-radius: 5px; }
  .qr-cap { font-size: 10.5px; color: var(--muted); line-height: 1.3; }
  .co-chips { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
  .co-chip { font-family: Consolas, monospace; font-size: 11.5px; padding: 2px 7px; border-radius: 5px; background: rgba(52,211,153,.14); border: 1px solid rgba(52,211,153,.35); color: #a7f3d0; }
  code { background: #1e293b; color: #7dd3fc; padding: 1px 6px; border-radius: 4px; font-family: Consolas, monospace; font-size: 12px; overflow-wrap: anywhere; word-break: break-word; }
  @media (max-width: 600px) { body { padding: 12px; } .card { padding: 13px 14px; } h1 { font-size: 20px; } }
</style>
</head>
<body>
<div class="wrap">
  <div class="rep-head">
    <div class="rep-logo" aria-label="Undervolty">
      <svg viewBox="0 0 64 64" width="38" height="38" aria-hidden="true" focusable="false">
        <defs>
          <linearGradient id="uvRepBg" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#141e30" /><stop offset="100%" stop-color="#0b0f17" /></linearGradient>
          <linearGradient id="uvRepBolt" x1="0" y1="0.14" x2="0" y2="0.86"><stop offset="0%" stop-color="#ffffff" /><stop offset="100%" stop-color="#38bdf8" /></linearGradient>
        </defs>
        <rect x="2" y="2" width="60" height="60" rx="15" fill="url(#uvRepBg)" stroke="#38bdf8" stroke-opacity="0.78" stroke-width="2.6" />
        <polygon points="36.5,9 17.3,34.6 31.4,34.6 26.9,55 47.4,28.2 33.3,28.2" fill="url(#uvRepBolt)" />
      </svg>
    </div>
    <h1 style="margin:0;">Undervolty &mdash; AMD Ryzen AM5 Per-Core Dashboard</h1>
  </div>
  <div class="hw-spec-bar">
    __HW_BAR_HTML__
  </div>
  <div class="sub">
    <span class="badge __BADGE_CLASS__">__STATUS__</span>
    <span class="badge">Phase: __PHASE__</span>
    <span class="badge">Profile: __PROFILE__</span>
    __UPG_BADGE__
    __THERMAL_BADGE__
    <span>Updated __UPDATED_UTC__Z</span>
  </div>

  <div class="progress-wrap">
    <div class="progress-head">
      <span><strong>Progress:</strong> <span id="progStage">__PHASE__</span></span>
      <span id="progMeta">__PCT__% &bull; ETA: __ETA__</span>
    </div>
    <div class="progress-bar"><div class="progress-fill" style="width:__PCT__%"></div></div>
  </div>

  <div id="abortBanner"></div>
  <div id="nextStepsBanner"></div>
  <div id="siliconLotteryBanner"></div>
  <div class="grid" id="kpis"></div>

  <div class="two-col">
    <div class="card">
      <h2>Per-Core Curve Optimizer Convergence</h2>
      <div class="legend">
        <span><i class="dot" style="background:#64748b"></i>Rough Frontier</span>
        <span><i class="dot" style="background:#fbbf24"></i>Clock-Stretch Knee</span>
        <span><i class="dot" style="background:#38bdf8"></i>Combined Verified</span>
        <span><i class="dot" style="background:#34d399"></i>Final Recommended (+__BUF__)</span>
      </div>
      <div id="coChart"></div>
    </div>
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
        <h2 style="margin:0;">Clock-Stretching &amp; Throughput Curve</h2>
        <select id="coreSelect"></select>
      </div>
      <div class="legend">
        <span><i class="dot" style="background:#38bdf8"></i>Throughput (ops/s)</span>
        <span><i class="dot" style="background:#a78bfa"></i>Effective/Reported Ratio</span>
      </div>
      <div id="stretchChart"></div>
    </div>
  </div>

  <div class="card" style="margin-bottom:22px;">
    <h2>Per-Core Summary &amp; __VENDOR__ BIOS Entry Table</h2>
    <div class="table-scroll">
      <table id="coreTable">
        <thead>
          <tr>
            <th>Core</th><th>CCD</th><th class="num">Slot</th><th class="num">CPPC</th>
            <th class="num">Rough</th><th class="num">Stretch Knee</th>
            <th class="num">Deep Isol.</th><th class="num">Combined</th>
            <th class="num">Final (+__BUF__)</th><th>BIOS Entry</th>
            <th class="num">1T Gain</th><th class="num">Crashes / Errors</th>
          </tr>
        </thead>
        <tbody></tbody>
      </table>
    </div>
  </div>

  <div class="two-col">
    <div class="card">
      <h2>Baseline vs Final Benchmarks</h2>
      <div class="table-scroll">
        <table id="benchTable">
          <thead><tr><th>Workload</th><th class="num">Baseline</th><th class="num">Final</th><th class="num">Delta</th></tr></thead>
          <tbody></tbody>
        </table>
      </div>
    </div>
    <div class="card">
      <h2>Crash &amp; WHEA Recovery Log</h2>
      <div class="table-scroll">
        <table id="crashTable">
          <thead><tr><th>Time</th><th>Phase</th><th>Core / CO</th><th>Cause</th></tr></thead>
          <tbody></tbody>
        </table>
      </div>
    </div>
  </div>

  <div class="card" id="curveShaperCard" style="margin-bottom:22px;display:none;">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:10px;">
      <h2 style="margin:0;">Zen 5 Curve Shaper (Automated Frequency-Band Polish)</h2>
      <span class="badge ok" id="csSpecBadge"></span>
    </div>
    <div class="grid" id="csKpis" style="margin-bottom:0;"></div>
  </div>

  <div class="card" id="siliconVfCard" style="margin-bottom:22px;display:none;">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:10px;">
      <h2 style="margin:0;">Silicon V/F Memory &amp; BCLK2 Sweet-Spot Summary</h2>
      <span class="badge ok" id="vfLearnedBadge"></span>
    </div>
    <div class="grid" id="vfKpis" style="margin-bottom:12px;"></div>
    <div id="vfStrengthNote" style="font-size:13px;color:var(--muted);margin-bottom:10px;overflow-wrap:anywhere;"></div>
    <div class="co-chips" id="vfSweetChips"></div>
  </div>

  <div class="card" id="historyCard" style="margin-bottom:22px;display:none;">
    <h2>Saved Local Tune History (<code>state\run_history.json</code>)</h2>
    <div class="table-scroll">
      <table id="historyTable">
        <thead>
          <tr>
            <th>Completed</th><th>CPU</th><th>Profile</th><th class="num">Soak</th>
            <th class="num">Avg CO</th><th>Per-Core CO Map</th><th>Rank</th>
            <th class="num">All-Core</th><th class="num">yC-250m</th><th class="num">Crashes / Err</th>
          </tr>
        </thead>
        <tbody></tbody>
      </table>
    </div>
  </div>

  <div class="card">
    <h2>Permanent BIOS Guide (__VENDOR__ &mdash; __MB_NAME__)</h2>
    <div class="bios-box" id="biosGuideBox"></div>
  </div>
</div>

<script>
const STATE = __STATE_JSON__;
const ROWS = __ROWS_JSON__;
const META = __META_JSON__;

const esc = s => String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
const fmtCo = v => (v === null || v === undefined) ? '—' : (v > 0 ? '+' + v : '' + v);
const pad2 = n => String(n).padStart(2, '0');
const fmtLocalDateTime = iso => {
  const s = String(iso || '');
  if (!s) return '';
  const d = new Date(s);
  if (isNaN(d.getTime())) return s.replace('T', ' ').slice(0, 19);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`;
};
const pct = (b, f, lower) => {
  if (!b || !f) return '—';
  const d = lower ? ((b - f) / b) * 100 : ((f - b) / b) * 100;
  return (d >= 0 ? '+' : '') + d.toFixed(2) + '%';
};

document.getElementById('progStage').textContent = META.progress?.activeStageLabel || STATE.currentPhase || '';

// 0. Abort banner with accurate eCLK / core ceiling / thermal / RAM-IMC diagnosis
if (STATE.abortReason) {
  const cat = META.abortCategory || STATE.abortCategory || '';
  const bclk = Number(META.bclkMhz || STATE.hardware?.bclkMhz || 100);
  const peakFmax = Number(META.truePeakFmaxMhz || STATE.hardware?.truePeakFmaxMhz || 0);
  let abortTitle = 'RUN ABORTED &mdash; Baseline / RAM Instability:';
  let abortHint = `Curve Optimizer cannot fix errors at CO = 0 or CO = +${STATE.hardware?.coMax ?? 5}. Stabilize DDR5 RAM in BIOS (e.g. DDR5-5600 or EXPO II) and restart with -Fresh. Live silicon is held safely at CO = 0.`;
  if (cat === 'ECLK_FREQUENCY_CEILING' || (STATE.baseline && bclk > 100.5 && STATE.status === 'ABORTED_BASELINE_UNSTABLE')) {
    abortTitle = `RUN ABORTED &mdash; eCLK / BCLK Frequency Ceiling (${bclk.toFixed(2)} MHz${peakFmax ? ' &rarr; ~' + peakFmax + ' MHz' : ''}):`;
    abortHint = `Phase 0 RAM/IMC gate PASSED &mdash; this is NOT a DDR5 EXPO failure. Lower BIOS eCLK/BCLK2 slightly (e.g. ${(Math.max(100, bclk - 1)).toFixed(1)} MHz) or reduce Boost Clock Override, then restart with -Fresh. Live silicon is held safely at CO = 0.`;
  } else if (cat === 'CORE_FREQUENCY_CEILING' || (STATE.baseline && STATE.status === 'ABORTED_BASELINE_UNSTABLE')) {
    abortTitle = `RUN ABORTED &mdash; Single-Core Boost Ceiling (CO = +${STATE.hardware?.coMax ?? 5}):`;
    abortHint = `Phase 0 RAM/IMC gate PASSED at CO = 0, but this core hit its frequency ceiling even at CO = +${STATE.hardware?.coMax ?? 5}. Lower BIOS Boost Clock Override (+) and restart with -Fresh. Live silicon is held safely at CO = 0.`;
  } else if (STATE.status === 'ABORTED_THERMAL_LIMIT' || cat === 'THERMAL_LIMIT') {
    abortTitle = 'RUN ABORTED &mdash; Thermal Limit Reached:';
    abortHint = 'This is a cooling / PPT power-limit event, NOT a DDR5 RAM or Curve Optimizer error. Check cooler mount or lower BIOS PPT and restart with -Fresh.';
  }
  document.getElementById('abortBanner').innerHTML =
    `<div class="alert-err"><strong>${abortTitle}</strong> ${esc(STATE.abortReason)}<br/><span style="color:#cbd5e1;font-size:13px;">${abortHint}</span></div>`;
}

// 0a. Run Complete — Next Steps Wizard Hero Card (Option A Boot Auto-Apply vs Option B BIOS + Phone QR)
if (STATE.status === 'COMPLETED' && ROWS.length > 0) {
  const bg0 = META.biosGuide || {};
  const pbo0 = STATE.pboEnvelope || {};
  const fmtLim0 = (v, u) => (v !== null && v !== undefined && Number(v) > 0) ? `${v}${u}` : 'Auto (Motherboard)';
  const isThermalStepped0 = typeof pbo0.selectedName === 'string' && pbo0.selectedName.startsWith('ThermalStepped_');
  const pboLine0 = (pbo0.ppt !== null && pbo0.ppt !== undefined && Number(pbo0.ppt) > 0)
    ? `Set <strong>PBO Limits</strong> = <code>Manual</code> (PPT <code>${pbo0.ppt}W</code>, TDC <code>${fmtLim0(pbo0.tdc, 'A')}</code>, EDC <code>${fmtLim0(pbo0.edc, 'A')}</code>)` + (isThermalStepped0 ? ` <em>(Prime95 small-FFT thermal cap &mdash; can leave on <code>Auto / Motherboard</code> in BIOS if daily temps stay &lt;90&deg;C)</em>` : '')
    : `Set <strong>PBO Limits</strong> = <code>Motherboard</code>`;
  const chips0 = ROWS.map(r => `<span class="co-chip">C${r.LogicalCore}: ${r.BiosSign === 'Negative' ? 'Neg' : 'Pos'} ${r.BiosMagnitude}</span>`).join('');
  const qrHtml0 = META.biosCheatSheetQrSvg
    ? `<div class="qr-box">${META.biosCheatSheetQrUrl && META.biosCheatSheetQrUrl.startsWith('http') ? `<a href="${esc(META.biosCheatSheetQrUrl)}" target="_blank" rel="noopener noreferrer" style="display:block;">${META.biosCheatSheetQrSvg}</a>` : META.biosCheatSheetQrSvg}<div class="qr-cap"><strong>Scan with Phone</strong><br/>Opens iOS/Android BIOS checklist!</div></div>`
    : '';
  document.getElementById('nextStepsBanner').innerHTML = `
    <div class="next-card">
      <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;">
        <h2 style="margin:0;">Run Complete &mdash; Choose How to Keep Your Verified Undervolt</h2>
        <span class="badge ok">Verified Profile (+${META.safetyBufferCo} buf)</span>
      </div>
      <div class="next-grid">
        <div class="path-box">
          <h3>Option A: Windows Boot Auto-Apply (Zero BIOS Entry)</h3>
          <p style="margin:4px 0 8px;color:var(--muted);font-size:12.5px;">Easiest path (and required on locked A620 / OEM boards). Silently applies your verified CO &amp; thermal cap at startup with a 3-minute anti-bootloop safety guard:</p>
          <p style="margin:0;">In <code>Run-Undervolty.bat</code> press <strong>B &rarr; 1</strong>, open the Live Web Dashboard (<code>http://localhost:8484</code>) and click <strong>Enable Auto-Apply</strong>, or run:</p>
          <p style="margin:6px 0 0;"><code>pwsh .\\scripts\\Install-BootOverclock.ps1 -Install</code></p>
        </div>
        <div class="path-box">
          <h3>Option B: Permanent ${esc(bg0.vendor || 'AM5')} UEFI BIOS Entry (Zero Background Tasks)</h3>
          <div class="bios-flex">
            <div style="flex:1;min-width:220px;">
              <ol>
                <li>Press <strong>${esc(bg0.entryKey || 'Del / F2')}</strong> &rarr; open <code>${esc(bg0.pboPath || 'Advanced -> AMD Overclocking -> PBO')}</code>.</li>
                <li>Set <strong>PBO</strong> = <code>Advanced / Manual</code>. ${pboLine0}.</li>
                <li>Set <strong>Thermal Throttle Limit</strong> = <code>${Math.round(META.effectiveMaxTempC)}&deg;C</code>${META.isX3d ? ' <em>(X3D safe cap)</em>' : ''}.</li>
                <li>Open <code>${esc(bg0.curveOptimizerPath || 'Curve Optimizer')}</code> &rarr; <strong>Per Core</strong>, enter values below, press <strong>${esc(bg0.saveKey || 'F10')}</strong> to Save &amp; Exit.</li>
              </ol>
              <div class="co-chips">${chips0}</div>
            </div>
            ${qrHtml0}
          </div>
        </div>
      </div>
    </div>`;
}

// 0b. Silicon Lottery Community Ranking / eCLK Overclock V/F banner (when user opted in)
if (STATE.siliconLottery && (STATE.siliconLottery.percentile !== undefined || STATE.siliconLottery.isEclkOverclock || Number(STATE.siliconLottery.bclkMhz || META.bclkMhz || STATE.hardware?.bclkMhz || 100) > 100.5)) {
  const sl = STATE.siliconLottery;
  const slBclk = Number(sl.bclkMhz || META.bclkMhz || STATE.hardware?.bclkMhz || 100);
  const isEclkSl = Boolean(sl.isEclkOverclock) || (slBclk > 100.5);
  const pctNum = Math.max(1, Math.min(99, Number(sl.percentile) || 50));
  const topPct = sl.topPercent ?? Math.max(1, 100 - pctNum);
  const top10Co = sl.cohortTop10Co ?? sl.cohortP10Co ?? '—';
  if (isEclkSl) {
    const peakFmax = Number(sl.truePeakFmaxMhz || META.truePeakFmaxMhz || STATE.hardware?.truePeakFmaxMhz || 0);
    const avgCoNum = Number(sl.yourAvgCo ?? 0);
    const avgCoFmt = (avgCoNum > 0 ? '+' : '') + avgCoNum.toFixed(2);
    const equiv100 = (sl.equiv100AvgCo !== undefined && sl.equiv100AvgCo !== null)
      ? Number(sl.equiv100AvgCo)
      : Math.max(-50, Math.min(30, Math.round((avgCoNum - ((8.0 * (slBclk - 100.0)) + (0.45 * Math.pow(Math.max(0.0, slBclk - 102.5), 2)))) * 100) / 100));
    const equivFmt = (equiv100 > 0 ? '+' : '') + equiv100.toFixed(1);
    const eclkTier = (sl.isEclkOverclock && sl.tier) ? sl.tier : (`eCLK Overclock (${slBclk.toFixed(1)} MHz)`);
    const vfTierTxt = sl.vfTier ? ` &mdash; ${esc(sl.vfTier)} (Top ${esc(topPct)}% V/F)` : (sl.isEclkOverclock && sl.percentile !== undefined ? ` &mdash; Top ${esc(topPct)}% V/F` : (peakFmax ? ` &mdash; ~${esc(peakFmax)} MHz Peak Boost` : ''));
    const gaugeHtml = (sl.isEclkOverclock && sl.percentile !== undefined)
      ? `<div class="sl-gauge"><div class="sl-marker" style="left:${pctNum}%"></div></div>`
      : '';
    const stockRefHtml = (sl.verifiedStock100AvgCo !== undefined && sl.verifiedStock100AvgCo !== null)
      ? `<span>Verified Stock 100 MHz CO: <strong class="mono">${esc(sl.verifiedStock100AvgCo)}</strong></span>`
      : '';
    const summaryTxt = (sl.isEclkOverclock && sl.summary)
      ? sl.summary
      : `Positive Curve Optimizer (${avgCoFmt}) provides required V/F voltage headroom for ${slBclk.toFixed(1)} MHz asynchronous eCLK overclocking${peakFmax ? ' (~' + peakFmax + ' MHz peak)' : ''} and is tracked separately from stock 100 MHz undervolt averages.`;
    document.getElementById('siliconLotteryBanner').innerHTML = `
      <div class="sl-card" style="background:linear-gradient(135deg, rgba(167,139,250,.14), rgba(56,189,248,.12));border-color:rgba(167,139,250,.48);">
        <div class="sl-top">
          <div>
            <div class="kpi-label" style="color:#c4b5fd;">eCLK / Asynchronous BCLK Overclock Profile</div>
            <div class="sl-tier" style="color:#e9d5ff;">${esc(eclkTier)}${vfTierTxt}</div>
          </div>
          <span class="badge ok">eCLK ${esc(slBclk.toFixed(2))} MHz${peakFmax ? ' &bull; ~' + esc(peakFmax) + ' MHz' : ''}</span>
        </div>
        ${gaugeHtml}
        <div class="sl-meta">
          <span>Verified Avg CO: <strong class="mono">${esc(avgCoFmt)}</strong></span>
          <span>100 MHz V/F Equiv: <strong class="mono">${esc(equivFmt)}</strong></span>
          ${stockRefHtml}
          <span>Stock Cohort Mean: <strong class="mono">${esc(sl.cohortMeanCo ?? '—')}</strong></span>
          <span>Live Stock Chips: <strong>${esc(sl.liveSampleCount ?? 0)}</strong></span>
        </div>
        <div style="font-size:12px;color:#94a3b8;margin-top:6px;">${esc(summaryTxt)} &bull; <a href="https://undervolty-api.undervolty.workers.dev/stats" target="_blank" rel="noopener noreferrer" style="color:#38bdf8;">View Live Public AM5 Stats &amp; eCLK Showcase &rarr;</a></div>
      </div>`;
  } else {
    document.getElementById('siliconLotteryBanner').innerHTML = `
      <div class="sl-card">
        <div class="sl-top">
          <div>
            <div class="kpi-label" style="color:#fde68a;">Silicon Lottery Community Ranking</div>
            <div class="sl-tier">${esc(sl.tier || 'Ranked')} &mdash; Top ${esc(topPct)}% (${esc(pctNum)}th Percentile)</div>
          </div>
          <span class="badge ok">Cohort: ${esc(sl.cohortLabel || STATE.hardware?.cpuName || 'AM5')}</span>
        </div>
        <div class="sl-gauge"><div class="sl-marker" style="left:${pctNum}%"></div></div>
        <div class="sl-meta">
          <span>Your Avg CO: <strong class="mono">${esc(sl.yourAvgCo)}</strong></span>
          <span>Cohort Mean: <strong class="mono">${esc(sl.cohortMeanCo)}</strong></span>
          <span>Top 10% Threshold: <strong class="mono">${esc(top10Co)}</strong></span>
          <span>Live Community Chips: <strong>${esc(sl.liveSampleCount ?? 0)}</strong></span>
        </div>
        <div style="font-size:12px;color:#94a3b8;margin-top:6px;">${esc(sl.summary || '')} &bull; <a href="https://undervolty-api.undervolty.workers.dev/stats" target="_blank" rel="noopener noreferrer" style="color:#38bdf8;">View Live Public AM5 Community Stats &rarr;</a></div>
      </div>`;
  }
}

// 1. KPIs (smartly displays All-Core MicroBench & y-cruncher when Cinebench is skipped!)
const verifiedRows = ROWS.filter(r => r.FinalCo !== null && r.FinalCo !== undefined);
const avgCo = verifiedRows.length > 0 ? (verifiedRows.reduce((a, r) => a + r.FinalCo, 0) / verifiedRows.length) : null;
const acBase = STATE.baseline?.allCoreBench?.totalScoreOpsPerSec || STATE.baseline?.allCoreBench?.scoreOpsPerSec || 0;
const acFin = STATE.finalBench?.allCoreBench?.totalScoreOpsPerSec || STATE.finalBench?.allCoreBench?.scoreOpsPerSec || 0;
const cbBase = STATE.baseline?.cinebenchMulti?.avgScore || 0;
const cbFin = STATE.finalBench?.cinebenchMulti?.avgScore || 0;
const cb1Base = STATE.baseline?.cinebenchSingle?.avgScore || 0;
const cb1Fin = STATE.finalBench?.cinebenchSingle?.avgScore || 0;
const ycBase = STATE.baseline?.ycruncherMulti?.computeTimeSec || 0;
const ycFin = STATE.finalBench?.ycruncherMulti?.computeTimeSec || 0;
const soakHrs = ((STATE.soak?.cleanSecondsElapsed || 0) / 3600).toFixed(2);
const crashes = (STATE.crashHistory || []).length;

const coRangeSub = verifiedRows.length > 0
  ? ('Range: ' + Math.min(...verifiedRows.map(r=>r.FinalCo)) + ' to ' + Math.max(...verifiedRows.map(r=>r.FinalCo)) + ' (+' + META.safetyBufferCo + ' buf)')
  : (String(STATE.status || '').startsWith('ABORTED') ? 'Run aborted — silicon at CO=0' : 'Pending verification');
const kpiData = [
  { label: 'Average Final CO', val: avgCo !== null ? avgCo.toFixed(1) : '—', sub: coRangeSub }
];

if (cbBase > 0 && cbFin > 0) {
  kpiData.push(
    { label: 'Cinebench 2024 Multi', val: cbFin.toFixed(0) + ' pts', sub: 'Delta vs CO=0: ' + pct(cbBase, cbFin, false) },
    { label: 'Cinebench 2024 Single', val: cb1Fin ? cb1Fin.toFixed(0) + ' pts' : (cb1Base ? cb1Base.toFixed(0) + ' (base)' : 'Deferred (Session 0)'), sub: (cb1Base > 0 && cb1Fin > 0) ? ('Delta vs CO=0: ' + pct(cb1Base, cb1Fin, false)) : "Run 'A/B Bench' on desktop" }
  );
} else {
  const abSum = STATE.abSummary || null;
  const scBase = STATE.baseline?.singleCoreBench?.totalScoreOpsPerSec || STATE.baseline?.singleCoreBench?.scoreOpsPerSec || 0;
  const scFin = STATE.finalBench?.singleCoreBench?.totalScoreOpsPerSec || STATE.finalBench?.singleCoreBench?.scoreOpsPerSec || 0;
  const peakScMhz = Number(abSum?.peakSingleCoreMhz || STATE.finalBench?.peakBoostBench?.peakEffectiveMhz || STATE.finalBench?.singleCoreBench?.peakEffectiveMhz || 0);
  const acSubExtra = (abSum && abSum.effMhzDelta)
    ? (` • ${abSum.effMhzDelta >= 0 ? '+' : ''}${Math.round(abSum.effMhzDelta)} MHz` + (abSum.tempDeltaC != null ? `, ${abSum.tempDeltaC > 0 ? '+' : ''}${Number(abSum.tempDeltaC).toFixed(1)}°C` : ''))
    : '';
  kpiData.push(
    { label: 'All-Core MicroBench', val: acFin ? Math.round(acFin).toLocaleString() : (acBase ? Math.round(acBase).toLocaleString() + ' (base)' : 'Pending'), sub: 'Delta vs CO=0: ' + pct(acBase, acFin, false) + acSubExtra }
  );
  if (ycBase > 0 || ycFin > 0) {
    kpiData.push(
      { label: 'y-cruncher 250m Multi', val: ycFin ? ycFin.toFixed(2) + 's' : (ycBase ? ycBase.toFixed(2) + 's (base)' : 'Pending'), sub: 'Speedup vs CO=0: ' + pct(ycBase, ycFin, true) }
    );
  } else if (peakScMhz > 0 || scFin > 0) {
    const pkCore = abSum?.peakSingleCoreIndex ?? STATE.finalBench?.peakBoostCore ?? STATE.finalBench?.topBoostCore ?? 0;
    const scSub = (scBase > 0 && scFin > 0)
      ? (`1T Gain: ${pct(scBase, scFin, false)}` + (abSum?.peakSingleCoreDeltaMhz ? ` • Peak ${abSum.peakSingleCoreDeltaMhz >= 0 ? '+' : ''}${Number(abSum.peakSingleCoreDeltaMhz).toFixed(0)} MHz (C${pkCore})` : ` (C${pkCore})`))
      : (`Core ${pkCore} Peak Boost`);
    kpiData.push(
      { label: peakScMhz > 0 ? 'Peak 1T Boost' : 'Single-Core MicroBench', val: peakScMhz > 0 ? (peakScMhz.toFixed(1) + ' MHz') : Math.round(scFin).toLocaleString(), sub: scSub }
    );
  } else {
    kpiData.push(
      { label: 'y-cruncher 250m Multi', val: 'Pending', sub: 'Speedup vs CO=0: —' }
    );
  }
}

kpiData.push(
  { label: 'PBO Envelope', val: (STATE.pboEnvelope?.ppt ? STATE.pboEnvelope.ppt + 'W' : 'BIOS') + ' / ' + (STATE.pboEnvelope?.fmaxMhz || 'Auto') + 'MHz', sub: STATE.pboEnvelope?.selectedName || 'Pending sweep' },
  { label: 'Clean Soak & Safety', val: soakHrs + 'h', sub: crashes + ' crash/WHEA events • Cap ' + META.effectiveMaxTempC + '°C' }
);

document.getElementById('kpis').innerHTML = kpiData.map(k =>
  `<div class="card"><div class="kpi-label">${esc(k.label)}</div><div class="kpi-val">${esc(k.val)}</div><div class="kpi-sub">${esc(k.sub)}</div></div>`
).join('');

// 2. Per-core CO convergence SVG bar chart
(function renderCoChart() {
  const W = 620, H = 260, padL = 48, padR = 16, padT = 16, padB = 34;
  const maxNeg = 50;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const groupW = plotW / Math.max(1, ROWS.length);
  const barW = Math.max(3, Math.min(18, (groupW - 10) / 4));
  const yOf = val => padT + (Math.max(0, Math.min(maxNeg, -val)) / maxNeg) * plotH;

  let svg = `<svg viewBox="0 0 ${W} ${H}">`;
  for (let v = 0; v <= 50; v += 10) {
    const y = padT + (v / maxNeg) * plotH;
    svg += `<line x1="${padL}" y1="${y}" x2="${W-padR}" y2="${y}" stroke="#233047" stroke-dasharray="3,3"/>`;
    svg += `<text x="${padL-8}" y="${y+4}" text-anchor="end" fill="#8fa3bf" font-size="11">-${v}</text>`;
  }
  const series = [
    { key: 'RoughLimit', color: '#64748b' },
    { key: 'PerfKnee', color: '#fbbf24' },
    { key: 'CombinedLimit', color: '#38bdf8' },
    { key: 'FinalCo', color: '#34d399' }
  ];
  ROWS.forEach((r, idx) => {
    const gx = padL + idx * groupW + (groupW - barW * 4 - 6) / 2;
    series.forEach((s, si) => {
      const val = r[s.key];
      if (val === null || val === undefined) return;
      const h = Math.max(2, yOf(val) - padT);
      const x = gx + si * (barW + 2);
      svg += `<rect x="${x}" y="${padT}" width="${barW}" height="${h}" rx="2" fill="${s.color}" opacity="0.92"><title>Core ${r.LogicalCore} (${r.CcdLabel}) ${s.key}: ${fmtCo(val)}</title></rect>`;
    });
    const cx = padL + idx * groupW + groupW / 2;
    const lbl = ROWS.length > 10 ? 'C' + r.LogicalCore : 'Core ' + r.LogicalCore;
    svg += `<text x="${cx}" y="${H-10}" text-anchor="middle" fill="#e6edf7" font-size="11" font-weight="600">${lbl}</text>`;
  });
  svg += `</svg>`;
  document.getElementById('coChart').innerHTML = svg;
})();

// 3. Clock stretch interactive chart per core
const sel = document.getElementById('coreSelect');
ROWS.forEach(r => {
  const opt = document.createElement('option');
  opt.value = r.LogicalCore;
  opt.textContent = 'Core ' + r.LogicalCore + ' [' + r.CcdLabel + '] (Final ' + fmtCo(r.FinalCo) + ')';
  sel.appendChild(opt);
});

function renderStretch(coreIdx) {
  const pts = (STATE.cores?.[String(coreIdx)]?.perfCurve || []).slice().sort((a,b) => b.co - a.co);
  const box = document.getElementById('stretchChart');
  if (!pts.length) {
    box.innerHTML = '<div style="color:#8fa3bf;padding:40px 0;text-align:center;">Clock-stretching sweep data not yet recorded for Core ' + esc(coreIdx) + '.</div>';
    return;
  }
  const W = 500, H = 260, padL = 52, padR = 46, padT = 18, padB = 34;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const ptScore = p => {
    const v = Number(p.scoreOpsPerSec ?? p.opsPerSec ?? 0);
    return Number.isFinite(v) ? v : 0;
  };
  const ptRatio = p => {
    const v = Number(p.stretchRatio ?? (p.stretchPpm != null ? (Number(p.stretchPpm) / 1000000) : 1));
    return Number.isFinite(v) ? v : 1;
  };
  const scores = pts.map(ptScore);
  const minS = Math.min(...scores) * 0.97, maxS = Math.max(...scores) * 1.02;
  const xAt = i => padL + (pts.length === 1 ? plotW/2 : (i / (pts.length - 1)) * plotW);
  const yScore = v => padT + plotH - ((v - minS) / Math.max(1, maxS - minS)) * plotH;
  const yRatio = v => padT + plotH - ((Math.max(0.85, Math.min(1.02, v)) - 0.85) / 0.17) * plotH;

  let svg = `<svg viewBox="0 0 ${W} ${H}">`;
  const yThresh = yRatio(0.965);
  svg += `<line x1="${padL}" y1="${yThresh}" x2="${W-padR}" y2="${yThresh}" stroke="#f87171" stroke-dasharray="4,4" opacity="0.6"/>`;
  svg += `<text x="${W-padR+4}" y="${yThresh+4}" fill="#f87171" font-size="10">0.965</text>`;

  const scorePath = pts.map((p, i) => `${i===0?'M':'L'}${xAt(i).toFixed(1)},${yScore(ptScore(p)).toFixed(1)}`).join(' ');
  const ratioPath = pts.map((p, i) => `${i===0?'M':'L'}${xAt(i).toFixed(1)},${yRatio(ptRatio(p)).toFixed(1)}`).join(' ');
  svg += `<path d="${scorePath}" fill="none" stroke="#38bdf8" stroke-width="2.5"/>`;
  svg += `<path d="${ratioPath}" fill="none" stroke="#a78bfa" stroke-width="2" stroke-dasharray="5,3"/>`;

  pts.forEach((p, i) => {
    const x = xAt(i);
    const sc = ptScore(p);
    const sr = ptRatio(p);
    svg += `<circle cx="${x}" cy="${yScore(sc)}" r="4" fill="#38bdf8"><title>CO ${fmtCo(p.co)}: ${Math.round(sc).toLocaleString()} ops/s</title></circle>`;
    svg += `<circle cx="${x}" cy="${yRatio(sr)}" r="3.5" fill="#a78bfa"><title>CO ${fmtCo(p.co)}: Stretch Ratio ${sr.toFixed(3)}</title></circle>`;
    svg += `<text x="${x}" y="${H-10}" text-anchor="middle" fill="#8fa3bf" font-size="11">${fmtCo(p.co)}</text>`;
  });
  svg += `<text x="${padL-6}" y="${padT+8}" text-anchor="end" fill="#38bdf8" font-size="10">${maxS.toFixed(0)}</text>`;
  svg += `<text x="${padL-6}" y="${padT+plotH}" text-anchor="end" fill="#38bdf8" font-size="10">${minS.toFixed(0)}</text>`;
  svg += `</svg>`;
  box.innerHTML = svg;
}
sel.addEventListener('change', e => renderStretch(e.target.value));
if (ROWS.length > 0) renderStretch(ROWS[0].LogicalCore);

// 4. Core Table
document.querySelector('#coreTable tbody').innerHTML = ROWS.map(r => {
  const ccdBadge = r.CcdLabel.includes('V-Cache')
    ? `<span class="badge vcache">${esc(r.CcdLabel)}</span>`
    : `<span class="badge ccd-freq">${esc(r.CcdLabel)}</span>`;
  return `<tr>
    <td><strong>Core ${r.LogicalCore}</strong></td>
    <td>${ccdBadge}</td>
    <td class="num">${r.PhysicalSlot}</td>
    <td class="num">${r.CppcRank}</td>
    <td class="num mono">${fmtCo(r.RoughLimit)}</td>
    <td class="num mono">${fmtCo(r.PerfKnee)}</td>
    <td class="num mono">${fmtCo(r.DeepIsolatedLimit)}</td>
    <td class="num mono">${fmtCo(r.CombinedLimit)}</td>
    <td class="num"><span class="co-pill mono">${fmtCo(r.FinalCo)}</span></td>
    <td class="mono">${r.FinalCo === null || r.FinalCo === undefined ? 'Unverified' : (esc(r.BiosSign) + ' ' + r.BiosMagnitude)}</td>
    <td class="num">${esc(r.OpsDelta)}</td>
    <td class="num">${r.HardCrashes} / ${r.SoftErrors}</td>
  </tr>`;
}).join('');

// 5. Benchmarks Table (omits Cinebench/y-cruncher when absent; surfaces USB Single-Core & Peak Boost!)
const bRows = [];
if (acBase > 0 || acFin > 0) {
  bRows.push(['Built-in All-Core MicroBench (ops/s)', acBase, acFin, false, true, false]);
}
const scBenchBase = STATE.baseline?.singleCoreBench?.totalScoreOpsPerSec || STATE.baseline?.singleCoreBench?.scoreOpsPerSec || 0;
const scBenchFin = STATE.finalBench?.singleCoreBench?.totalScoreOpsPerSec || STATE.finalBench?.singleCoreBench?.scoreOpsPerSec || 0;
if (scBenchBase > 0 || scBenchFin > 0) {
  bRows.push(['Built-in Single-Core MicroBench (ops/s)', scBenchBase, scBenchFin, false, true, false]);
}
const abPeakBase = Number(STATE.abSummary?.basePeakSingleCoreMhz || 0);
const abPeakFin = Number(STATE.abSummary?.peakSingleCoreMhz || 0);
if (abPeakBase > 0 || abPeakFin > 0) {
  bRows.push(['Peak Single-Core Boost (MHz)', abPeakBase, abPeakFin, false, false, false]);
}
const abEffBase = Number(STATE.abSummary?.baseEffMhz || STATE.baseline?.allCoreBench?.effectiveMhz || 0);
const abEffFin = Number(STATE.abSummary?.finalEffMhz || STATE.finalBench?.allCoreBench?.effectiveMhz || 0);
if (abEffBase > 0 && abEffFin > 0) {
  bRows.push(['All-Core Avg Effective Clock (MHz)', abEffBase, abEffFin, false, false, false]);
}
if (cbBase > 0 || cbFin > 0) {
  bRows.push(['Cinebench 2024 Multi-Core (pts)', cbBase, cbFin, false, false, true]);
}
if (cb1Base > 0 || cb1Fin > 0) {
  bRows.push(['Cinebench 2024 Single-Core (pts)', cb1Base, cb1Fin, false, false, true]);
}
const yc1Base = STATE.baseline?.ycruncherSingle?.computeTimeSec || 0;
const yc1Fin = STATE.finalBench?.ycruncherSingle?.computeTimeSec || 0;
if (ycBase > 0 || ycFin > 0) {
  bRows.push(['y-cruncher 250m Multi (s)', ycBase, ycFin, true, false, false]);
}
if (yc1Base > 0 || yc1Fin > 0) {
  bRows.push(['y-cruncher 50m Single (s)', yc1Base, yc1Fin, true, false, false]);
}
if (bRows.length === 0) {
  bRows.push(['y-cruncher 250m Multi (s)', 0, 0, true, false, false]);
}

document.querySelector('#benchTable tbody').innerHTML = bRows.map(([name, b, f, low, isInt, isCb]) => {
  const fmtVal = v => v > 0 ? (isInt ? Math.round(v).toLocaleString() : Number(v).toFixed(2)) : '—';
  const baseHtml = fmtVal(b);
  const finHtml = (isCb && b > 0 && !(f > 0))
    ? `<span style="color:var(--amber)">Deferred (Session 0)</span>`
    : fmtVal(f);
  const deltaHtml = (isCb && (!(b > 0) || !(f > 0)))
    ? `<span style="color:var(--muted);font-weight:500">Run &#39;A/B Bench&#39; on desktop</span>`
    : `<span style="color:var(--green);font-weight:600">${pct(b, f, low)}</span>`;
  return `<tr><td>${esc(name)}</td><td class="num mono">${baseHtml}</td><td class="num mono">${finHtml}</td><td class="num">${deltaHtml}</td></tr>`;
}).join('');

// 6. Crash Table
const cList = (STATE.crashHistory || []).slice(-12).reverse();
document.querySelector('#crashTable tbody').innerHTML = cList.length
  ? cList.map(c => `<tr><td class="mono">${esc(fmtLocalDateTime(c.timestampUtc))}</td><td>${esc(c.phase||'')}</td><td class="mono">Core ${esc(c.core ?? 'All')} / ${fmtCo(c.offset)}</td><td>${esc(c.reason||c.type||'')}</td></tr>`).join('')
  : '<tr><td colspan="4" style="color:var(--muted);text-align:center;padding:18px;">No crashes or WHEA errors recorded.</td></tr>';

// 6b. Saved Local Tune History Table
const histRows = Array.isArray(META.runHistory) ? META.runHistory : [];
if (histRows.length > 0) {
  const hc = document.getElementById('historyCard');
  if (hc) hc.style.display = 'block';
  document.querySelector('#historyTable tbody').innerHTML = histRows.map(h => {
    const dt = fmtLocalDateTime(h.completedUtc);
    const cpuDisp = h.cpuName
      ? String(h.cpuName).replace(/\s+\d+-Core\s+Processor\s*$/i, '').replace(/\s+Processor\s*$/i, '').trim()
      : '—';
    const profLbl = h.upgradedFromProfile ? `${esc(h.profileName)} <span style="color:var(--muted);font-size:11px;">(from ${esc(h.upgradedFromProfile)})</span>` : esc(h.profileName || '');
    const hTierStr = String(h.siliconTier || '');
    const hAvgNum = Number(h.avgFinalCo || 0);
    const hStaleEclk = (hAvgNum > 0) && (/bronze silicon/i.test(hTierStr) || (h.siliconTopPercent !== null && h.siliconTopPercent !== undefined && Number(h.siliconTopPercent) >= 95));
    const hIsEclkTier = /^eCLK/i.test(hTierStr);
    const rankLbl = hStaleEclk
      ? `<span class="badge">eCLK Overclock</span>`
      : (hIsEclkTier
          ? `<span class="badge ok">${esc(hTierStr)}${(h.siliconTopPercent !== null && h.siliconTopPercent !== undefined) ? (' (Top ' + esc(h.siliconTopPercent) + '% V/F)') : ''}</span>`
          : ((h.siliconTopPercent !== null && h.siliconTopPercent !== undefined && hTierStr)
              ? `<span class="badge ok">Top ${esc(h.siliconTopPercent)}% (${esc(hTierStr)})</span>`
              : (hTierStr ? `<span class="badge">${esc(hTierStr)}</span>` : '—')));
    const acVal = h.allCoreOpsPerSec ? Math.round(Number(h.allCoreOpsPerSec)).toLocaleString() : '—';
    const ycVal = h.yc250mSec ? Number(h.yc250mSec).toFixed(3) + 's' : '—';
    return `<tr>
      <td class="mono">${esc(dt)}</td>
      <td style="font-size:12px;">${esc(cpuDisp)}</td>
      <td><strong>${profLbl}</strong></td>
      <td class="num">${esc(h.soakHours ?? 0)}h</td>
      <td class="num"><span class="co-pill mono">${fmtCo(h.avgFinalCo)}</span></td>
      <td class="mono hist-comap" style="font-size:12px;">${esc(String(h.coMap || '').replace(/,\s*/g, ', '))}</td>
      <td>${rankLbl}</td>
      <td class="num mono">${acVal}</td>
      <td class="num mono">${ycVal}</td>
      <td class="num">${esc(h.hardCrashes ?? 0)} / ${esc(h.softErrors ?? 0)}</td>
    </tr>`;
  }).join('');
}

// 6b2. Zen 5 Curve Shaper Card (when tuned & non-empty spec)
const csData = META.curveShaper || (STATE.curveShaper && STATE.curveShaper.tuned && STATE.curveShaper.spec ? STATE.curveShaper : null);
if (csData && csData.tuned && csData.spec) {
  const csCard = document.getElementById('curveShaperCard');
  if (csCard) csCard.style.display = 'block';
  const csBadge = document.getElementById('csSpecBadge');
  if (csBadge) csBadge.textContent = csData.spec;
  const csKpisEl = document.getElementById('csKpis');
  if (csKpisEl) {
    const csCards = [];
    if ((csData.medFreqFinal ?? 0) !== 0 || (csData.medFreqRaw ?? 0) !== 0) {
      csCards.push({ label: 'Medium Frequency (Med / High Temp)', val: fmtCo(csData.medFreqFinal ?? 0), sub: `Raw verified: ${fmtCo(csData.medFreqRaw ?? 0)} • Low Temp: 0` });
    }
    if ((csData.highFreqFinal ?? 0) !== 0 || (csData.highFreqRaw ?? 0) !== 0 || (csData.medFreqFinal ?? 0) === 0) {
      csCards.push({ label: 'High Frequency (Med / High Temp)', val: fmtCo(csData.highFreqFinal ?? 0), sub: `Raw verified: ${fmtCo(csData.highFreqRaw ?? 0)} • Low Temp: 0` });
    }
    if ((csData.maxFreqFinal ?? 0) !== 0 || (csData.maxFreqRaw ?? 0) !== 0 || (csData.medFreqFinal ?? 0) === 0) {
      csCards.push({ label: 'Max Frequency (Med / High Temp)', val: fmtCo(csData.maxFreqFinal ?? 0), sub: `Raw verified: ${fmtCo(csData.maxFreqRaw ?? 0)} • Low Temp: 0` });
    }
    csCards.push({ label: 'CLI Apply Spec', val: csData.spec, sub: 'Auto-applied via Apply-FinalOverclock.ps1' });
    csKpisEl.innerHTML = csCards.map(k => `<div class="card" style="background:#0f172a;"><div class="kpi-label">${esc(k.label)}</div><div class="kpi-val" style="font-size:20px;">${esc(k.val)}</div><div class="kpi-sub">${esc(k.sub)}</div></div>`).join('');
  }
}

// 6c. Silicon V/F Memory & BCLK2 Sweet-Spot Card (when >= 1 run exists on this CPU)
const vf = META.siliconIntelligence;
if (vf && vf.hasHistory) {
  const vfCard = document.getElementById('siliconVfCard');
  if (vfCard) vfCard.style.display = 'block';
  const bclks = Array.isArray(vf.sourceBclks) ? vf.sourceBclks : [];
  const bRange = bclks.length > 1
    ? `${Number(bclks[0]).toFixed(1)}–${Number(bclks[bclks.length - 1]).toFixed(1)} MHz`
    : (bclks.length === 1 ? `${Number(bclks[0]).toFixed(1)} MHz` : '100.0 MHz');
  const badgeEl = document.getElementById('vfLearnedBadge');
  if (badgeEl) badgeEl.textContent = `${vf.knotCount} BCLK${vf.knotCount === 1 ? '' : 's'} Learned (${bRange}) • ${vf.runCount} Run${vf.runCount === 1 ? '' : 's'}`;
  const ssW = vf.sweetSpotZeroWeakestBclk != null ? `${Number(vf.sweetSpotZeroWeakestBclk).toFixed(1)} MHz` : '—';
  const ssM = vf.sweetSpotZeroMeanBclk != null ? `${Number(vf.sweetSpotZeroMeanBclk).toFixed(1)} MHz` : '—';
  const ceilB = vf.ceilingLimitBclk != null ? `~${Number(vf.ceilingLimitBclk).toFixed(1)} MHz` : '> 107.0 MHz';
  const ssPeakSub = vf.sweetSpotPeakFmaxMhz > 0 ? `Est. ~${vf.sweetSpotPeakFmaxMhz} MHz peak boost` : 'Weakest core <= 0 CO';
  document.getElementById('vfKpis').innerHTML = [
    { label: 'Zero-CO Sweet Spot', val: ssW, sub: ssPeakSub },
    { label: 'Mean Zero-CO BCLK', val: ssM, sub: 'Chip average CO ~ 0' },
    { label: '+15 CO Ceiling', val: ceilB, sub: vf.exceedsCeilingCores > 0 ? `${vf.exceedsCeilingCores} core(s) exceed ceiling at live BCLK` : 'Within +15 CO voltage ceiling' },
    { label: 'Model Confidence', val: vf.confidence || 'Medium', sub: `±${vf.uncertaintyCo ?? 2} CO${vf.seedEnabled ? ' • Smart Seed ON' : ''}` }
  ].map(k => `<div class="card" style="background:#0f172a;"><div class="kpi-label">${esc(k.label)}</div><div class="kpi-val" style="font-size:20px;">${esc(k.val)}</div><div class="kpi-sub">${esc(k.sub)}</div></div>`).join('');
  const sCores = Array.isArray(vf.strongestCores) && vf.strongestCores.length ? vf.strongestCores.map(c => 'Core ' + c).join(', ') : 'Uniform across cores';
  const bCores = Array.isArray(vf.bottleneckCores) && vf.bottleneckCores.length ? vf.bottleneckCores.map(c => 'Core ' + c).join(', ') : 'Uniform across cores';
  document.getElementById('vfStrengthNote').innerHTML = `<strong>Strongest Silicon:</strong> ${esc(sCores)} &bull; <strong>Bottleneck Core(s):</strong> ${esc(bCores)} &bull; <strong>Predicted CO @ Sweet Spot (${esc(ssW)}):</strong>`;
  const ssCores = Array.isArray(vf.sweetSpotCores) ? vf.sweetSpotCores : (Array.isArray(vf.predictedCores) ? vf.predictedCores : []);
  document.getElementById('vfSweetChips').innerHTML = ssCores.map(c => `<span class="co-chip">C${esc(c.logicalCore)}: ${esc(fmtCo(c.predFinal))}</span>`).join('');
}

// 7. Vendor BIOS Guide Box
const bg = META.biosGuide || {};
const pbo = STATE.pboEnvelope || {};
const fmtLim = (v, u) => (v !== null && v !== undefined && Number(v) > 0) ? `${v}${u}` : 'Auto (Motherboard)';
const isThermalStepped = typeof pbo.selectedName === 'string' && pbo.selectedName.startsWith('ThermalStepped_');
const pboLimitLine = (pbo.ppt !== null && pbo.ppt !== undefined && Number(pbo.ppt) > 0)
  ? `Set <strong>PBO Limits</strong> = <code>Manual</code> (PPT: <code>${pbo.ppt}W</code>, TDC: <code>${fmtLim(pbo.tdc, 'A')}</code>, EDC: <code>${fmtLim(pbo.edc, 'A')}</code>)` + (isThermalStepped ? ` <em>(Prime95 small-FFT thermal cap &mdash; can leave on <code>Auto / Motherboard</code> in BIOS if daily temps stay &lt;90&deg;C)</em>` : '')
  : `Set <strong>PBO Limits</strong> = <code>Motherboard</code>`;
const csBiosStep = (META.curveShaper && META.curveShaper.tuned && META.curveShaper.spec)
  ? `<li>Open <code>Curve Shaper</code> &rarr; apply <code>${esc(META.curveShaper.spec)}</code> <em>(Low Temp = 0)</em>.</li>`
  : '';
document.getElementById('biosGuideBox').innerHTML = `
  <div><strong>Detected Board Guide:</strong> <code>${esc(bg.vendor || 'Generic AM5')}</code> &mdash; ${esc(bg.menuNote || '')}</div>
  <ol>
    <li>Enter UEFI BIOS via <strong>${esc(bg.entryKey || 'Del / F2')}</strong> and open <code>${esc(bg.pboPath || 'Advanced -> AMD Overclocking -> Precision Boost Overdrive')}</code>.</li>
    <li>Set <strong>Precision Boost Overdrive</strong> = <code>Advanced / Manual</code>. ${pboLimitLine}.</li>
    <li>Set <strong>Platform Thermal Throttle Ctrl</strong> = <code>${Math.round(META.effectiveMaxTempC)}&deg;C</code>${META.isX3d ? ' <em>(X3D V-Cache protection)</em>' : ''}.</li>
    <li>Open <code>${esc(bg.curveOptimizerPath || 'Curve Optimizer')}</code> &rarr; set <strong>Per Core</strong> and enter each core's Sign &amp; Magnitude from the table above.</li>
    ${csBiosStep}
    <li>Press <strong>${esc(bg.saveKey || 'F10')}</strong> to Save &amp; Reset. <em>Locked A620/OEM board? Run <code>scripts\\Install-BootOverclock.ps1 -Install</code> for safe boot-time auto-apply.</em></li>
  </ol>`;
</script>
</body>
</html>
'@

    $cpuShort = (($cpuName -replace '\s+\d+-Core\s+Processor\s*$', '') -replace '\s+Processor\s*$', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cpuShort)) { $cpuShort = $cpuName }
    $ccdsHw = [int](Get-Prop $hw 'ccds' 0)
    $cpuTagsHtml = [System.Collections.Generic.List[string]]::new()
    $archTagTxt = if (-not [string]::IsNullOrWhiteSpace($archGen)) { $archGen } elseif (-not [string]::IsNullOrWhiteSpace($codeName) -and $codeName -ne 'AM5') { $codeName } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($archTagTxt)) { $cpuTagsHtml.Add("<span class=`"hw-tag`">$(ConvertTo-HtmlSafe $archTagTxt)</span>") }
    if ($coreCount -gt 0) {
        $thrCount = if ($logicalThreads -gt 0) { $logicalThreads } else { $coreCount * 2 }
        $cpuTagsHtml.Add("<span class=`"hw-tag`">${coreCount}C/${thrCount}T</span>")
    }
    if ($ccdsHw -gt 0) { $cpuTagsHtml.Add("<span class=`"hw-tag`">${ccdsHw} CCD</span>") }
    if ($bclkMhz -gt 100.5) { $cpuTagsHtml.Add("<span class=`"hw-tag eclk`">eCLK $($bclkMhz.ToString('F1', [System.Globalization.CultureInfo]::InvariantCulture)) MHz</span>") }
    $cpuMetaHtml = if ($cpuTagsHtml.Count -gt 0) { "<span class=`"hw-meta`">$($cpuTagsHtml -join '')</span>" } else { '' }
    $hwBarItems = [System.Collections.Generic.List[string]]::new()
    $hwBarItems.Add("<div class=`"hw-item`"><span class=`"hw-k`">CPU</span><span class=`"hw-v`">$(ConvertTo-HtmlSafe $cpuShort)</span>$cpuMetaHtml</div>")
    $mbClean = if ($null -ne $mbName) { $mbName.Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($mbClean)) {
        $biosClean = if ($null -ne $biosVersion) { $biosVersion.Trim() } else { '' }
        $biosTagHtml = if (-not [string]::IsNullOrWhiteSpace($biosClean) -and $biosClean -ine 'N/A') {
            "<span class=`"hw-meta`"><span class=`"hw-tag`">BIOS $(ConvertTo-HtmlSafe $biosClean)</span></span>"
        } else { '' }
        $hwBarItems.Add("<div class=`"hw-item`"><span class=`"hw-k`">BOARD</span><span class=`"hw-v`">$(ConvertTo-HtmlSafe $mbClean)</span>$biosTagHtml</div>")
    }
    $hwBarHtml = $hwBarItems -join "`n    "

    $html = $htmlTemplate
    $html = $html.Replace('__HW_BAR_HTML__', $hwBarHtml)
    $html = $html.Replace('__CPU_NAME__', (ConvertTo-HtmlSafe $cpuName))
    $html = $html.Replace('__MB_NAME__', (ConvertTo-HtmlSafe $mbName))
    $html = $html.Replace('__BIOS_VER__', (ConvertTo-HtmlSafe $biosVersion))
    $html = $html.Replace('__VENDOR__', (ConvertTo-HtmlSafe $biosGuide.Vendor))
    $html = $html.Replace('__BADGE_CLASS__', $statusBadgeClass)
    $html = $html.Replace('__STATUS__', (ConvertTo-HtmlSafe $statusStr))
    $html = $html.Replace('__PHASE__', (ConvertTo-HtmlSafe ([string](Get-Prop $State 'currentPhase' ''))))
    $html = $html.Replace('__PROFILE__', (ConvertTo-HtmlSafe ([string](Get-Prop $State 'profileName' $Config.ProfileName))))
    $html = $html.Replace('__UPG_BADGE__', $upgBadgeHtml)
    $html = $html.Replace('__THERMAL_BADGE__', $thermalBadgeHtml)
    $html = $html.Replace('__PCT__', ([string]$progressInfo.PercentComplete))
    $html = $html.Replace('__ETA__', (ConvertTo-HtmlSafe $progressInfo.EtaText))
    $html = $html.Replace('__UPDATED_UTC__', $updatedIso)
    $html = $html.Replace('__BUF__', [string]$buf)
    $html = $html.Replace('__STATE_JSON__', $stateJsonEmbedded)
    $html = $html.Replace('__ROWS_JSON__', $rowsJsonEmbedded)
    $html = $html.Replace('__META_JSON__', $metaJsonEmbedded)

    Set-Content -Path $htmlPath -Value $html -Encoding utf8NoBOM

    return [PSCustomObject]@{
        MarkdownReport = $mdPath
        HtmlDashboard  = $htmlPath
        ApplyScript    = if ($applyScriptWritten) { $applyPath } else { $null }
        CoreCyclerIni  = $ccPath
    }
}

#Requires -Version 7.0
Set-StrictMode -Version Latest

if (-not (Get-Command Get-Prop -ErrorAction SilentlyContinue)) {
    $cfgLib = Join-Path $PSScriptRoot 'Config.ps1'
    if (Test-Path -Path $cfgLib) { . $cfgLib }
}
if (-not (Get-Command Get-SavedProfiles -ErrorAction SilentlyContinue)) {
    $pvLib = Join-Path $PSScriptRoot 'ProfileVault.ps1'
    if (Test-Path -Path $pvLib) { . $pvLib }
}

function Get-VfDemandBasisCo {
    param(
        [Parameter(Mandatory)][double]$BclkMhz
    )
    $above = [Math]::Max(0.0, $BclkMhz - 102.5)
    return (8.0 * ($BclkMhz - 100.0)) + (0.45 * [Math]::Pow($above, 2))
}

function Resolve-SiliconDefaultSafetyBufferCo {
    param([string]$ProfileName = '')
    switch ($ProfileName) {
        'Overnight' { return 1 }
        'FullWeek'  { return 1 }
        'Quick'     { return 1 }
        'Express'   { return 2 }
        'Standard'  { return 2 }
        default     { return 2 }
    }
}

function Resolve-SiliconObservationBclk {
    param(
        $PrimaryBclk = $null,
        $StateObj = $null,
        [string]$TierText = ''
    )
    $tryParse = {
        param($val)
        if ($null -eq $val) { return $null }
        $s = ([string]$val).Trim()
        if ([string]::IsNullOrWhiteSpace($s)) { return $null }
        $d = 0.0
        if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            if ((-not [double]::IsNaN($d)) -and (-not [double]::IsInfinity($d)) -and $d -ge 95.0 -and $d -le 120.0) {
                return [Math]::Round($d, 3)
            }
        }
        return $null
    }

    $candidates = [System.Collections.Generic.List[double]]::new()
    $pVal = & $tryParse $PrimaryBclk
    if ($null -ne $pVal) {
        if ([Math]::Abs($pVal - 100.0) -ge 0.01) { return $pVal }
        $candidates.Add($pVal)
    }

    if ($null -ne $StateObj) {
        $hw = Get-Prop $StateObj 'hardware' $null
        foreach ($rawB in @(
            (Get-Prop $hw 'bclkMhz' $null),
            (Get-Prop $StateObj 'bclkMhz' $null),
            (Get-Prop (Get-Prop $StateObj 'siliconLottery' $null) 'bclkMhz' $null)
        )) {
            $v = & $tryParse $rawB
            if ($null -ne $v) {
                if ([Math]::Abs($v - 100.0) -ge 0.01) { return $v }
                $candidates.Add($v)
            }
        }
        if ([string]::IsNullOrWhiteSpace($TierText)) {
            $TierText = [string](Get-Prop (Get-Prop $StateObj 'siliconLottery' $null) 'tier' '')
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TierText)) {
        $m = [regex]::Match($TierText, 'eCLK Overclock \(([0-9]+(?:\.[0-9]+)?)\s*MHz\)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($m.Success) {
            $v = & $tryParse $m.Groups[1].Value
            if ($null -ne $v) { return $v }
        }
    }

    if ($candidates.Count -gt 0) { return [double]$candidates[0] }
    return 100.0
}

function ConvertFrom-CoMapString {
    param([string]$CoMap = '')
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($CoMap)) { return $map }
    foreach ($tok in ($CoMap -split ',')) {
        $t = $tok.Trim()
        if ($t -match '^(\d+):(-?\d+)$') {
            $map[[int]$Matches[1]] = [int]$Matches[2]
        }
    }
    return $map
}

function Test-SiliconIdentityMatchesTarget {
    param(
        [string]$ObsCpuName,
        [string]$ObsCpuid,
        [int]$ObsPhysicalCores,
        [string]$TargetCpuNameNorm,
        [string]$TargetCpuidNorm,
        [int]$TargetPhysicalCores
    )
    if ($TargetPhysicalCores -le 0 -or $ObsPhysicalCores -le 0) { return $false }
    if ($ObsPhysicalCores -ne $TargetPhysicalCores) { return $false }

    $obsCpuNorm = Convert-NormalizedCpuName $ObsCpuName
    if ([string]::IsNullOrWhiteSpace($TargetCpuNameNorm) -or [string]::IsNullOrWhiteSpace($obsCpuNorm)) {
        return $false
    }
    if ($obsCpuNorm -ine $TargetCpuNameNorm) { return $false }

    $obsCpuidNorm = Convert-NormalizedCpuid $ObsCpuid
    if ((-not [string]::IsNullOrWhiteSpace($TargetCpuidNorm)) -and (-not [string]::IsNullOrWhiteSpace($obsCpuidNorm))) {
        if ($obsCpuidNorm -ine $TargetCpuidNorm) { return $false }
    }
    return $true
}

function ConvertFrom-StateToSiliconObservation {
    param(
        [Parameter(Mandatory)]$StateObj,
        [Parameter(Mandatory)][string]$SourceKind,
        [string]$SourceId = '',
        $PrimaryBclk = $null,
        [string]$FallbackProfileName = '',
        [string]$FallbackTimestampUtc = '',
        [string]$FallbackTierText = '',
        [string]$TargetCpuNameNorm = '',
        [string]$TargetCpuidNorm = '',
        [int]$TargetPhysicalCores = 0,
        [switch]$IncludeSimulated
    )
    if ($null -eq $StateObj) { return $null }

    $stStatus = [string](Get-Prop $StateObj 'status' '')
    if ($stStatus -like 'ABORTED*' -or $stStatus -ne 'COMPLETED') { return $null }

    $isSim = [bool](Get-Prop $StateObj 'simulated' $false)
    if ($isSim -and (-not $IncludeSimulated)) { return $null }

    $hw = Get-Prop $StateObj 'hardware' $null
    $cpuName = [string](Get-Prop $hw 'cpuName' '')
    $cpuid = [string](Get-Prop $hw 'cpuid' '')
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $StateObj 'cores' $null
    if ($physCores -le 0 -or $null -eq $coresMap) { return $null }

    if (-not (Test-SiliconIdentityMatchesTarget -ObsCpuName $cpuName -ObsCpuid $cpuid -ObsPhysicalCores $physCores `
        -TargetCpuNameNorm $TargetCpuNameNorm -TargetCpuidNorm $TargetCpuidNorm -TargetPhysicalCores $TargetPhysicalCores)) {
        return $null
    }

    $profName = [string](Get-Prop $StateObj 'profileName' $FallbackProfileName)
    if ([string]::IsNullOrWhiteSpace($profName)) { $profName = 'Standard' }
    $profRank = if (Get-Command Get-UndervoltProfileRank -ErrorAction SilentlyContinue) {
        Get-UndervoltProfileRank -ProfileName $profName
    } else {
        switch ($profName) { 'FullWeek' { 4 }; 'Overnight' { 3 }; 'Standard' { 2 }; 'Quick' { 2 }; 'Express' { 1 }; default { 0 } }
    }

    $bufRaw = Get-Prop $StateObj 'safetyBufferCo' $null
    $bufCo = if ($null -ne $bufRaw) { [int]$bufRaw } else { Resolve-SiliconDefaultSafetyBufferCo -ProfileName $profName }

    $bclkMhz = Resolve-SiliconObservationBclk -PrimaryBclk $PrimaryBclk -StateObj $StateObj -TierText $FallbackTierText
    $tsRaw = Get-Prop $StateObj 'completedUtc' (Get-Prop $StateObj 'updatedUtc' $FallbackTimestampUtc)
    $tsIso = Convert-IsoUtcString $tsRaw
    $tsDt = ConvertFrom-UtcTimestamp -Value $tsIso
    $initFmax = [int](Get-Prop $hw 'initialFmaxMhz' (Get-Prop (Get-Prop $StateObj 'pboEnvelope' $null) 'fmaxMhz' 0))

    $finalArr = [int[]]::new($physCores)
    $combArr  = [int[]]::new($physCores)
    $deepArr  = [int[]]::new($physCores)
    $roughArr = [int[]]::new($physCores)
    $killArr  = [int[]]::new($physCores)
    $coPairs  = [System.Collections.Generic.List[string]]::new()
    $hasStageData = $false

    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { return $null }

        $discRaw  = Get-Prop $cs 'discoveredFinalCo' $null
        $finRaw   = Get-Prop $cs 'finalRecommendedCo' $null
        $combRaw  = Get-Prop $cs 'combinedLimit' $null
        $deepRaw  = Get-Prop $cs 'deepIsolatedLimit' $null
        $roughRaw = Get-Prop $cs 'roughLimit' $null
        $killRaw  = Get-Prop $cs 'lastFailedStageIdx' $null

        if ($null -ne $roughRaw -or $null -ne $deepRaw -or $null -ne $combRaw) {
            $hasStageData = $true
        }

        $finalVal = if ($null -ne $discRaw) { [int]$discRaw }
                    elseif ($null -ne $finRaw) { [int]$finRaw }
                    elseif ($null -ne $combRaw) { [int]$combRaw + $bufCo }
                    elseif ($null -ne $deepRaw) { [int]$deepRaw + $bufCo }
                    else { return $null }

        $combVal  = if ($null -ne $combRaw) { [int]$combRaw } else { $finalVal - $bufCo }
        $deepVal  = if ($null -ne $deepRaw) { [int]$deepRaw } else { $combVal }
        $roughVal = if ($null -ne $roughRaw) { [int]$roughRaw } else { [Math]::Min($deepVal, $combVal - 3) }
        $killVal  = if ($null -ne $killRaw -and [int]$killRaw -ge 0 -and [int]$killRaw -le 4) { [int]$killRaw } else { -1 }

        $finalArr[$i] = $finalVal
        $combArr[$i]  = $combVal
        $deepArr[$i]  = $deepVal
        $roughArr[$i] = $roughVal
        $killArr[$i]  = $killVal
        $coPairs.Add("${i}:${finalVal}")
    }

    $avgFinal = 0.0
    for ($i = 0; $i -lt $physCores; $i++) { $avgFinal += [double]$finalArr[$i] }
    $avgFinal /= [double]$physCores

    return [PSCustomObject]@{
        sourceKind        = $SourceKind
        sourceId          = $SourceId
        cpuName           = Convert-NormalizedCpuName $cpuName
        cpuid             = Convert-NormalizedCpuid $cpuid
        physicalCores     = $physCores
        bclkMhz           = $bclkMhz
        profileName       = $profName
        profileRank       = $profRank
        safetyBufferCo    = $bufCo
        hasStageData      = $hasStageData
        simulated         = $isSim
        completedUtc      = $tsIso
        completedUtcTicks = $tsDt.Ticks
        initialFmaxMhz    = $initFmax
        coMapSignature    = ($coPairs -join ',')
        avgFinalCo        = $avgFinal
        finalCo           = $finalArr
        combCo            = $combArr
        deepCo            = $deepArr
        roughCo           = $roughArr
        killerStageIdx    = $killArr
    }
}

function Get-SiliconHistoryObservations {
    param(
        [Parameter(Mandatory)]$Config,
        $TargetIdentity = $null,
        [switch]$IncludeSimulated
    )
    $target = if ($null -ne $TargetIdentity) {
        $TargetIdentity
    } else {
        try { Get-LiveProcessorIdentity } catch { $null }
    }
    if ($null -eq $target) { return @() }

    $targetCpuNorm = Convert-NormalizedCpuName ([string](Get-Prop $target 'CpuName' (Get-Prop $target 'cpuName' '')))
    $targetCpuidNorm = Convert-NormalizedCpuid ([string](Get-Prop $target 'Cpuid' (Get-Prop $target 'cpuid' '')))
    $targetCores = [int](Get-Prop $target 'PhysicalCores' (Get-Prop $target 'physicalCores' 0))
    if ([string]::IsNullOrWhiteSpace($targetCpuNorm) -or $targetCores -le 0) { return @() }

    $rawObs = [System.Collections.Generic.List[object]]::new()

    # (a) Read profiles\*.json via Get-SavedProfiles where .state.status == 'COMPLETED'
    if (Get-Command Get-SavedProfiles -ErrorAction SilentlyContinue) {
        try {
            $savedProfs = @(Get-SavedProfiles -Config $Config)
            foreach ($prof in $savedProfs) {
                $stObj = Get-Prop $prof 'state' $null
                if ($null -eq $stObj) { continue }
                $obs = ConvertFrom-StateToSiliconObservation `
                    -StateObj $stObj `
                    -SourceKind 'profile' `
                    -SourceId ([string](Get-Prop $prof 'id' '')) `
                    -PrimaryBclk (Get-Prop $prof 'bclkMhz' $null) `
                    -FallbackProfileName ([string](Get-Prop $prof 'tuningProfile' 'Standard')) `
                    -FallbackTimestampUtc ([string](Get-Prop $prof 'savedUtc' '')) `
                    -FallbackTierText ([string](Get-Prop $prof 'lotteryTier' '')) `
                    -TargetCpuNameNorm $targetCpuNorm `
                    -TargetCpuidNorm $targetCpuidNorm `
                    -TargetPhysicalCores $targetCores `
                    -IncludeSimulated:$IncludeSimulated
                if ($null -ne $obs) { $rawObs.Add($obs) }
            }
        } catch {}
    }

    # (b) Read state\run_history.json (strictly read-only — never invoke Sync-CompletedRunHistory)
    $histPath = Join-Path $Config.Paths.StateDir 'run_history.json'
    if (-not [string]::IsNullOrWhiteSpace($histPath) -and (Test-Path -Path $histPath)) {
        try {
            $histParsed = Read-JsonShared -Path $histPath
            foreach ($entry in @($histParsed)) {
                if ($null -eq $entry) { continue }
                $entryStatus = [string](Get-Prop $entry 'status' 'COMPLETED')
                if ($entryStatus -like 'ABORTED*' -or ($entryStatus -ne '' -and $entryStatus -ne 'COMPLETED')) { continue }
                $entrySim = [bool](Get-Prop $entry 'simulated' $false)
                if ($entrySim -and (-not $IncludeSimulated)) { continue }

                $eCpu = [string](Get-Prop $entry 'cpuName' '')
                $eCpuid = [string](Get-Prop $entry 'cpuid' '')
                $eCores = [int](Get-Prop $entry 'physicalCores' 0)
                if (-not (Test-SiliconIdentityMatchesTarget -ObsCpuName $eCpu -ObsCpuid $eCpuid -ObsPhysicalCores $eCores `
                    -TargetCpuNameNorm $targetCpuNorm -TargetCpuidNorm $targetCpuidNorm -TargetPhysicalCores $targetCores)) {
                    continue
                }

                $coMapStr = [string](Get-Prop $entry 'coMap' '')
                $parsedMap = ConvertFrom-CoMapString -CoMap $coMapStr
                if ($parsedMap.Count -lt $eCores) { continue }

                $profName = [string](Get-Prop $entry 'profileName' 'Standard')
                if ([string]::IsNullOrWhiteSpace($profName)) { $profName = 'Standard' }
                $profRank = if (Get-Command Get-UndervoltProfileRank -ErrorAction SilentlyContinue) {
                    Get-UndervoltProfileRank -ProfileName $profName
                } else {
                    switch ($profName) { 'FullWeek' { 4 }; 'Overnight' { 3 }; 'Standard' { 2 }; 'Quick' { 2 }; 'Express' { 1 }; default { 0 } }
                }
                $bufRaw = Get-Prop $entry 'safetyBufferCo' $null
                $bufCo = if ($null -ne $bufRaw) { [int]$bufRaw } else { Resolve-SiliconDefaultSafetyBufferCo -ProfileName $profName }

                $bclkMhz = Resolve-SiliconObservationBclk -PrimaryBclk (Get-Prop $entry 'bclkMhz' $null) -TierText ([string](Get-Prop $entry 'siliconTier' ''))
                $tsIso = Convert-IsoUtcString (Get-Prop $entry 'completedUtc' '')
                $tsDt = ConvertFrom-UtcTimestamp -Value $tsIso

                $finalArr = [int[]]::new($eCores)
                $combArr  = [int[]]::new($eCores)
                $deepArr  = [int[]]::new($eCores)
                $roughArr = [int[]]::new($eCores)
                $killArr  = [int[]]::new($eCores)
                $coPairs  = [System.Collections.Generic.List[string]]::new()
                $complete = $true
                for ($i = 0; $i -lt $eCores; $i++) {
                    if (-not $parsedMap.ContainsKey($i)) { $complete = $false; break }
                    $fv = [int]$parsedMap[$i]
                    $cv = $fv - $bufCo
                    $dv = $cv
                    $rv = [Math]::Min($dv, $cv - 3)
                    $finalArr[$i] = $fv
                    $combArr[$i]  = $cv
                    $deepArr[$i]  = $dv
                    $roughArr[$i] = $rv
                    $killArr[$i]  = -1
                    $coPairs.Add("${i}:${fv}")
                }
                if (-not $complete) { continue }

                $avgFinal = 0.0
                for ($i = 0; $i -lt $eCores; $i++) { $avgFinal += [double]$finalArr[$i] }
                $avgFinal /= [double]$eCores

                $initFmax = 0
                $tpf = Get-Prop $entry 'truePeakFmaxMhz' $null
                if ($null -ne $tpf -and [double]$tpf -gt 0.0 -and $bclkMhz -gt 0.0) {
                    $initFmax = [int][Math]::Round([double]$tpf / ($bclkMhz / 100.0), [System.MidpointRounding]::AwayFromZero)
                }

                $rawObs.Add([PSCustomObject]@{
                    sourceKind        = 'history'
                    sourceId          = [string](Get-Prop $entry 'id' '')
                    cpuName           = Convert-NormalizedCpuName $eCpu
                    cpuid             = Convert-NormalizedCpuid $eCpuid
                    physicalCores     = $eCores
                    bclkMhz           = $bclkMhz
                    profileName       = $profName
                    profileRank       = $profRank
                    safetyBufferCo    = $bufCo
                    hasStageData      = $false
                    simulated         = $entrySim
                    completedUtc      = $tsIso
                    completedUtcTicks = $tsDt.Ticks
                    initialFmaxMhz    = $initFmax
                    coMapSignature    = ($coPairs -join ',')
                    avgFinalCo        = $avgFinal
                    finalCo           = $finalArr
                    combCo            = $combArr
                    deepCo            = $deepArr
                    roughCo           = $roughArr
                    killerStageIdx    = $killArr
                })
            }
        } catch {}
    }

    # (c) Read current state\state.json if status == 'COMPLETED'
    $statePath = [string](Get-Prop $Config.Paths 'StateFile' '')
    if (-not [string]::IsNullOrWhiteSpace($statePath) -and (Test-Path -Path $statePath)) {
        try {
            $stObj = Read-JsonShared -Path $statePath
            if ($null -ne $stObj) {
                $obs = ConvertFrom-StateToSiliconObservation `
                    -StateObj $stObj `
                    -SourceKind 'state' `
                    -SourceId 'state.json' `
                    -TargetCpuNameNorm $targetCpuNorm `
                    -TargetCpuidNorm $targetCpuidNorm `
                    -TargetPhysicalCores $targetCores `
                    -IncludeSimulated:$IncludeSimulated
                if ($null -ne $obs) { $rawObs.Add($obs) }
            }
        } catch {}
    }

    if ($rawObs.Count -eq 0) { return @() }

    # Deduplicate identical runs appearing in multiple stores (state.json + run_history.json + profiles\*.json),
    # preferring full .state stage data, higher profile rank, and newer timestamp.
    $dedup = @{}
    foreach ($o in $rawObs) {
        $tsKey = if ($o.completedUtc.Length -ge 19) { $o.completedUtc.Substring(0, 19) } else { $o.completedUtc }
        $bKey = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', [double]$o.bclkMhz)
        $sig = "$bKey|$($o.profileName)|$tsKey|$($o.coMapSignature)"
        if (-not $dedup.ContainsKey($sig)) {
            $dedup[$sig] = $o
        }
        else {
            $cur = $dedup[$sig]
            $curStage = if ($cur.hasStageData) { 1 } else { 0 }
            $newStage = if ($o.hasStageData) { 1 } else { 0 }
            $replace = ($newStage -gt $curStage) -or
                       ($newStage -eq $curStage -and $o.profileRank -gt $cur.profileRank) -or
                       ($newStage -eq $curStage -and $o.profileRank -eq $cur.profileRank -and $o.completedUtcTicks -gt $cur.completedUtcTicks)
            if ($replace) { $dedup[$sig] = $o }
        }
    }

    return @($dedup.Values | Sort-Object -Property bclkMhz, completedUtcTicks)
}

function Test-SiliconObservationIsBetterKnot {
    param(
        [Parameter(Mandatory)]$Candidate,
        [Parameter(Mandatory)]$Current
    )
    $candStage = if ($Candidate.hasStageData) { 1 } else { 0 }
    $currStage = if ($Current.hasStageData) { 1 } else { 0 }
    if ($candStage -ne $currStage) { return ($candStage -gt $currStage) }
    if ($Candidate.profileRank -ne $Current.profileRank) { return ($Candidate.profileRank -gt $Current.profileRank) }
    if ($Candidate.completedUtcTicks -ne $Current.completedUtcTicks) { return ($Candidate.completedUtcTicks -gt $Current.completedUtcTicks) }
    return $false
}

function ConvertTo-ConsolidatedSiliconKnots {
    param([object[]]$Observations = @())
    if ($null -eq $Observations -or $Observations.Count -eq 0) { return @() }

    $sorted = @($Observations | Sort-Object -Property bclkMhz)
    $clusters = [System.Collections.Generic.List[object]]::new()

    foreach ($obs in $sorted) {
        $placed = $false
        if ($clusters.Count -gt 0) {
            $lastCluster = $clusters[$clusters.Count - 1]
            if ([Math]::Abs([double]$obs.bclkMhz - [double]$lastCluster.AnchorBclk) -le 0.12) {
                $lastCluster.Items.Add($obs)
                if (Test-SiliconObservationIsBetterKnot -Candidate $obs -Current $lastCluster.Best) {
                    $lastCluster.Best = $obs
                }
                $placed = $true
            }
        }
        if (-not $placed) {
            $list = [System.Collections.Generic.List[object]]::new()
            $list.Add($obs)
            $clusters.Add([PSCustomObject]@{
                AnchorBclk = [double]$obs.bclkMhz
                Best       = $obs
                Items      = $list
            })
        }
    }

    $knots = @($clusters | ForEach-Object { $_.Best } | Sort-Object -Property bclkMhz)
    return $knots
}

function Get-SiliconRawHorizonDoublesAtBclk {
    param(
        [Parameter(Mandatory)][object[]]$Knots,
        [Parameter(Mandatory)][int]$PhysicalCores,
        [Parameter(Mandatory)][double]$TargetBclkMhz,
        [Nullable[int]]$TargetSafetyBufferCo = $null
    )
    $mCount = $Knots.Count
    $roughDbl = [double[]]::new($PhysicalCores)
    $deepDbl  = [double[]]::new($PhysicalCores)
    $combDbl  = [double[]]::new($PhysicalCores)
    $finalDbl = [double[]]::new($PhysicalCores)

    $phiTarget = Get-VfDemandBasisCo -BclkMhz $TargetBclkMhz
    $confidence = 'None'
    $uncertainty = 0
    $method = 'None'
    $chipAlpha = 1.0
    $refBuf = 0.0

    if ($mCount -eq 1) {
        $k0 = $Knots[0]
        $b0 = [double]$k0.bclkMhz
        $dPhi = $phiTarget - (Get-VfDemandBasisCo -BclkMhz $b0)
        $dist = [Math]::Abs($TargetBclkMhz - $b0)
        $confidence = if ($dist -le 0.15) { 'High' } else { 'Medium' }
        $uncertainty = if ($dist -le 0.15) { 2 } else { 4 }
        $method = 'SingleKnotPhysics'
        $chipAlpha = 1.0
        $refBuf = [double]$k0.safetyBufferCo

        for ($i = 0; $i -lt $PhysicalCores; $i++) {
            $roughDbl[$i] = [double]$k0.roughCo[$i] + $dPhi
            $deepDbl[$i]  = [double]$k0.deepCo[$i]  + $dPhi
            $combDbl[$i]  = [double]$k0.combCo[$i]  + $dPhi
            $finalDbl[$i] = [double]$k0.finalCo[$i] + $dPhi
        }
    }
    else {
        $bFirst = [double]$Knots[0].bclkMhz
        $bLast  = [double]$Knots[$mCount - 1].bclkMhz

        if ($TargetBclkMhz -ge $bFirst -and $TargetBclkMhz -le $bLast) {
            # Bracketing interpolation: find k such that b_k <= target <= b_{k+1}
            $kIdx = 0
            for ($idx = 0; $idx -lt ($mCount - 1); $idx++) {
                if ($TargetBclkMhz -ge [double]$Knots[$idx].bclkMhz -and $TargetBclkMhz -le [double]$Knots[$idx + 1].bclkMhz) {
                    $kIdx = $idx
                    break
                }
            }
            $kLo = $Knots[$kIdx]
            $kHi = $Knots[$kIdx + 1]
            $phiLo = Get-VfDemandBasisCo -BclkMhz ([double]$kLo.bclkMhz)
            $phiHi = Get-VfDemandBasisCo -BclkMhz ([double]$kHi.bclkMhz)
            $t = ($phiTarget - $phiLo) / [Math]::Max(0.01, ($phiHi - $phiLo))
            $confidence = 'High'
            $uncertainty = 2
            $method = 'MultiKnotInterpolation'
            $chipAlpha = 1.0
            $refBuf = [double]$kLo.safetyBufferCo + ($t * ([double]$kHi.safetyBufferCo - [double]$kLo.safetyBufferCo))

            for ($i = 0; $i -lt $PhysicalCores; $i++) {
                $roughDbl[$i] = [double]$kLo.roughCo[$i] + ($t * ([double]$kHi.roughCo[$i] - [double]$kLo.roughCo[$i]))
                $deepDbl[$i]  = [double]$kLo.deepCo[$i]  + ($t * ([double]$kHi.deepCo[$i]  - [double]$kLo.deepCo[$i]))
                $combDbl[$i]  = [double]$kLo.combCo[$i]  + ($t * ([double]$kHi.combCo[$i]  - [double]$kLo.combCo[$i]))
                $finalDbl[$i] = [double]$kLo.finalCo[$i] + ($t * ([double]$kHi.finalCo[$i] - [double]$kLo.finalCo[$i]))
            }
        }
        else {
            # Extrapolation using chip-calibrated slope alpha clamped to [0.65, 1.45]
            $phiFirst = Get-VfDemandBasisCo -BclkMhz $bFirst
            $phiLast  = Get-VfDemandBasisCo -BclkMhz $bLast
            $rawAlpha = ([double]$Knots[$mCount - 1].avgFinalCo - [double]$Knots[0].avgFinalCo) / [Math]::Max(1.0, ($phiLast - $phiFirst))
            $chipAlpha = [Math]::Max(0.65, [Math]::Min(1.45, $rawAlpha))

            $edgeIdx = if ($TargetBclkMhz -lt $bFirst) { 0 } else { $mCount - 1 }
            $kEdge = $Knots[$edgeIdx]
            $bEdge = [double]$kEdge.bclkMhz
            $dPhi = $phiTarget - (Get-VfDemandBasisCo -BclkMhz $bEdge)
            $dist = [Math]::Abs($TargetBclkMhz - $bEdge)
            $confidence = if ($dist -le 1.5) { 'Medium-High' } else { 'Medium' }
            $uncertainty = if ($dist -le 1.5) { 3 } else { 4 }
            $method = 'MultiKnotExtrapolation'
            $refBuf = [double]$kEdge.safetyBufferCo

            for ($i = 0; $i -lt $PhysicalCores; $i++) {
                $roughDbl[$i] = [double]$kEdge.roughCo[$i] + ($chipAlpha * $dPhi)
                $deepDbl[$i]  = [double]$kEdge.deepCo[$i]  + ($chipAlpha * $dPhi)
                $combDbl[$i]  = [double]$kEdge.combCo[$i]  + ($chipAlpha * $dPhi)
                $finalDbl[$i] = [double]$kEdge.finalCo[$i] + ($chipAlpha * $dPhi)
            }
        }
    }

    if ($null -ne $TargetSafetyBufferCo) {
        $bufShift = [double]([int]$TargetSafetyBufferCo) - $refBuf
        if ([Math]::Abs($bufShift) -ge 0.001) {
            for ($i = 0; $i -lt $PhysicalCores; $i++) {
                $finalDbl[$i] += $bufShift
            }
        }
    }

    return [PSCustomObject]@{
        roughDbl    = $roughDbl
        deepDbl     = $deepDbl
        combDbl     = $combDbl
        finalDbl    = $finalDbl
        confidence  = $confidence
        uncertainty = $uncertainty
        method      = $method
        chipAlpha   = [Math]::Round($chipAlpha, 4, [System.MidpointRounding]::AwayFromZero)
    }
}

function Get-SiliconSweetSpotSolution {
    param(
        [Parameter(Mandatory)][object[]]$Knots,
        [Parameter(Mandatory)][int]$PhysicalCores
    )
    if ($null -eq $Knots -or $Knots.Count -eq 0 -or $PhysicalCores -le 0) {
        return [PSCustomObject]@{
            sweetSpotZeroWeakestBclk = $null
            sweetSpotZeroMeanBclk    = $null
            ceilingLimitBclk         = $null
        }
    }

    $bestWeakestRaw = $null
    $bestMeanRaw = 100.0
    $bestMeanAbs = [double]::PositiveInfinity
    $ceilingRaw = $null

    # Sweep b in 100.00..107.00 step 0.05 using continuous unrounded double finalCo values (parity contract #116)
    for ($step = 0; $step -le 140; $step++) {
        $b = [Math]::Round(100.0 + ($step * 0.05), 2)
        $eval = Get-SiliconRawHorizonDoublesAtBclk -Knots $Knots -PhysicalCores $PhysicalCores -TargetBclkMhz $b -TargetSafetyBufferCo $null
        $fDbl = $eval.finalDbl

        $maxVal = [double]::NegativeInfinity
        $sumVal = 0.0
        for ($i = 0; $i -lt $PhysicalCores; $i++) {
            $v = [double]$fDbl[$i]
            if ($v -gt $maxVal) { $maxVal = $v }
            $sumVal += $v
        }
        $avgVal = $sumVal / [double]$PhysicalCores
        $absAvg = [Math]::Abs($avgVal)

        if ($maxVal -le 0.0) {
            $bestWeakestRaw = $b
        }
        if ($absAvg -lt $bestMeanAbs) {
            $bestMeanAbs = $absAvg
            $bestMeanRaw = $b
        }
        if ($null -eq $ceilingRaw -and $maxVal -gt 15.0) {
            $ceilingRaw = $b
        }
    }

    $weakestBclk = if ($null -eq $bestWeakestRaw) {
        100.0
    } else {
        [Math]::Round([double]$bestWeakestRaw, 1, [System.MidpointRounding]::AwayFromZero)
    }
    $meanBclk = [Math]::Round([double]$bestMeanRaw, 1, [System.MidpointRounding]::AwayFromZero)
    $ceilBclk = if ($null -ne $ceilingRaw) {
        [Math]::Round([double]$ceilingRaw, 1, [System.MidpointRounding]::AwayFromZero)
    } else {
        $null
    }

    return [PSCustomObject]@{
        sweetSpotZeroWeakestBclk = $weakestBclk
        sweetSpotZeroMeanBclk    = $meanBclk
        ceilingLimitBclk         = $ceilBclk
    }
}

function Get-SiliconCurvePrediction {
    param(
        [Parameter(Mandatory)]$Model,
        [Parameter(Mandatory)][double]$TargetBclkMhz,
        [Nullable[int]]$TargetSafetyBufferCo = $null,
        [int]$CoMin = -40,
        [int]$CoMax = 5,
        [int]$InitialFmaxMhz = 0
    )
    $clampedBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, $TargetBclkMhz)), 3)
    $effCoMax = if ($clampedBclk -gt 100.5) { [Math]::Max($CoMax, 15) } else { $CoMax }
    $effInitFmax = if ($InitialFmaxMhz -gt 0) { $InitialFmaxMhz } else { [int](Get-Prop $Model 'initialFmaxMhz' 0) }
    $peakFmax = if ($effInitFmax -gt 0) {
        [int][Math]::Round($effInitFmax * ($clampedBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
    } else {
        0
    }

    $knots = @(Get-Prop $Model 'knots' @())
    $physCores = [int](Get-Prop $Model 'physicalCores' 0)
    $hasHist = [bool](Get-Prop $Model 'hasHistory' $false) -and ($knots.Count -gt 0) -and ($physCores -gt 0)

    if (-not $hasHist) {
        return [PSCustomObject]@{
            hasHistory               = $false
            targetBclkMhz            = $clampedBclk
            effectiveCoMax           = $effCoMax
            coMin                    = $CoMin
            coMax                    = $CoMax
            confidence               = 'None'
            uncertaintyCo            = 0
            method                   = 'None'
            chipAlpha                = 1.0
            exceedsCeilingCores      = 0
            predictedAvgFinalCo      = 0.0
            predictedPeakFmaxMhz     = $peakFmax
            predictedFinalCo         = @()
            predictedCores           = @()
            sweetSpotZeroWeakestBclk = $null
            sweetSpotZeroMeanBclk    = $null
            ceilingLimitBclk         = $null
        }
    }

    $rawEval = Get-SiliconRawHorizonDoublesAtBclk -Knots $knots -PhysicalCores $physCores `
        -TargetBclkMhz $clampedBclk -TargetSafetyBufferCo $TargetSafetyBufferCo

    $relDeltas = @(Get-Prop $Model 'coreRelDelta' @())
    $killers = @(Get-Prop $Model 'killerStageByCore' @())

    $predCores = [System.Collections.Generic.List[object]]::new()
    $predFinalArr = [int[]]::new($physCores)
    $exceedsCount = 0
    $finalSum = 0.0

    for ($i = 0; $i -lt $physCores; $i++) {
        $uRough = [int][Math]::Round([double]$rawEval.roughDbl[$i], [System.MidpointRounding]::AwayFromZero)
        $uDeep  = [int][Math]::Round([double]$rawEval.deepDbl[$i],  [System.MidpointRounding]::AwayFromZero)
        $uComb  = [int][Math]::Round([double]$rawEval.combDbl[$i],  [System.MidpointRounding]::AwayFromZero)
        $uFinal = [int][Math]::Round([double]$rawEval.finalDbl[$i], [System.MidpointRounding]::AwayFromZero)

        $cRough = [int][Math]::Max($CoMin, [Math]::Min($effCoMax, $uRough))
        $cDeep  = [int][Math]::Max($CoMin, [Math]::Min($effCoMax, $uDeep))
        $cComb  = [int][Math]::Max($CoMin, [Math]::Min($effCoMax, $uComb))
        $cFinal = [int][Math]::Max($CoMin, [Math]::Min($effCoMax, $uFinal))

        $exceeds = ($uFinal -gt $effCoMax)
        if ($exceeds) { $exceedsCount++ }

        $predFinalArr[$i] = $cFinal
        $finalSum += [double]$cFinal

        $rd = if ($i -lt $relDeltas.Count) { [double]$relDeltas[$i] } else { 0.0 }
        $ks = if ($i -lt $killers.Count) { [int]$killers[$i] } else { -1 }

        $predCores.Add([PSCustomObject]@{
            logicalCore    = $i
            predRough      = $cRough
            predDeep       = $cDeep
            predComb       = $cComb
            predFinal      = $cFinal
            unclampedRough = $uRough
            unclampedDeep  = $uDeep
            unclampedComb  = $uComb
            unclampedFinal = $uFinal
            relDelta       = [Math]::Round($rd, 2, [System.MidpointRounding]::AwayFromZero)
            killerStageIdx = $ks
            exceedsCeiling = $exceeds
        })
    }

    $avgPredFinal = [Math]::Round(($finalSum / [double]$physCores), 2, [System.MidpointRounding]::AwayFromZero)

    return [PSCustomObject]@{
        hasHistory               = $true
        targetBclkMhz            = $clampedBclk
        effectiveCoMax           = $effCoMax
        coMin                    = $CoMin
        coMax                    = $CoMax
        confidence               = [string]$rawEval.confidence
        uncertaintyCo            = [int]$rawEval.uncertainty
        method                   = [string]$rawEval.method
        chipAlpha                = [double]$rawEval.chipAlpha
        exceedsCeilingCores      = $exceedsCount
        predictedAvgFinalCo      = $avgPredFinal
        predictedPeakFmaxMhz     = $peakFmax
        predictedFinalCo         = $predFinalArr
        predictedCores           = $predCores.ToArray()
        sweetSpotZeroWeakestBclk = Get-Prop $Model 'sweetSpotZeroWeakestBclk' $null
        sweetSpotZeroMeanBclk    = Get-Prop $Model 'sweetSpotZeroMeanBclk' $null
        ceilingLimitBclk         = Get-Prop $Model 'ceilingLimitBclk' $null
    }
}

function Predict-SiliconCurveAtBclk {
    param(
        [Parameter(Mandatory)]$Model,
        [Parameter(Mandatory)][double]$TargetBclkMhz,
        [Nullable[int]]$TargetSafetyBufferCo = $null,
        [int]$CoMin = -40,
        [int]$CoMax = 5,
        [int]$InitialFmaxMhz = 0
    )
    return (Get-SiliconCurvePrediction @PSBoundParameters)
}

function Get-SiliconIntelligenceModel {
    param(
        [Parameter(Mandatory)]$Config,
        $TargetIdentity = $null,
        [double]$TargetBclkMhz = 100.0,
        [Nullable[int]]$TargetSafetyBufferCo = $null,
        [int]$CoMin = -40,
        [int]$CoMax = 5,
        [int]$InitialFmaxMhz = 0,
        [switch]$IncludeSimulated
    )
    $clampedTargetBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, $TargetBclkMhz)), 3)
    $effCoMax = if ($clampedTargetBclk -gt 100.5) { [Math]::Max($CoMax, 15) } else { $CoMax }

    $target = if ($null -ne $TargetIdentity) {
        $TargetIdentity
    } else {
        try { Get-LiveProcessorIdentity } catch { $null }
    }

    $tCpuName = if ($null -ne $target) { Convert-NormalizedCpuName ([string](Get-Prop $target 'CpuName' (Get-Prop $target 'cpuName' ''))) } else { '' }
    $tCpuid = if ($null -ne $target) { Convert-NormalizedCpuid ([string](Get-Prop $target 'Cpuid' (Get-Prop $target 'cpuid' ''))) } else { '' }
    $tCores = if ($null -ne $target) { [int](Get-Prop $target 'PhysicalCores' (Get-Prop $target 'physicalCores' 0)) } else { 0 }

    $observations = @(Get-SiliconHistoryObservations -Config $Config -TargetIdentity $target -IncludeSimulated:$IncludeSimulated)
    $knots = @(ConvertTo-ConsolidatedSiliconKnots -Observations $observations)

    if ($knots.Count -eq 0 -or $tCores -le 0) {
        $emptyPeak = if ($InitialFmaxMhz -gt 0) {
            [int][Math]::Round($InitialFmaxMhz * ($clampedTargetBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
        } else { 0 }
        $emptyPred = [PSCustomObject]@{
            hasHistory               = $false
            targetBclkMhz            = $clampedTargetBclk
            effectiveCoMax           = $effCoMax
            coMin                    = $CoMin
            coMax                    = $CoMax
            confidence               = 'None'
            uncertaintyCo            = 0
            method                   = 'None'
            chipAlpha                = 1.0
            exceedsCeilingCores      = 0
            predictedAvgFinalCo      = 0.0
            predictedPeakFmaxMhz     = $emptyPeak
            predictedFinalCo         = @()
            predictedCores           = @()
            sweetSpotZeroWeakestBclk = $null
            sweetSpotZeroMeanBclk    = $null
            ceilingLimitBclk         = $null
        }
        return [PSCustomObject]@{
            hasHistory               = $false
            cpuName                  = $tCpuName
            cpuid                    = $tCpuid
            physicalCores            = $tCores
            knotCount                = 0
            runCount                 = 0
            sourceBclks              = @()
            knots                    = @()
            liveBclkMhz              = $clampedTargetBclk
            targetBclkMhz            = $clampedTargetBclk
            initialFmaxMhz           = $InitialFmaxMhz
            confidence               = 'None'
            uncertaintyCo            = 0
            method                   = 'None'
            chipAlpha                = 1.0
            effectiveCoMax           = $effCoMax
            exceedsCeilingCores      = 0
            predictedAvgFinalCo      = 0.0
            predictedPeakFmaxMhz     = $emptyPeak
            predictedFinalCo         = @()
            predictedCores           = @()
            coreRelDelta             = @()
            strongestCores           = @()
            bottleneckCores          = @()
            killerStageByCore        = @()
            sweetSpotZeroWeakestBclk = $null
            sweetSpotZeroMeanBclk    = $null
            ceilingLimitBclk         = $null
            prediction               = $emptyPred
        }
    }

    # Resolve initialFmaxMhz from newest knot if caller did not supply it
    $effInitFmax = $InitialFmaxMhz
    if ($effInitFmax -le 0) {
        $newestWithFmax = @($knots | Where-Object { [int]$_.initialFmaxMhz -gt 0 } | Sort-Object -Property completedUtcTicks -Descending | Select-Object -First 1)
        if ($newestWithFmax.Count -gt 0) {
            $effInitFmax = [int]$newestWithFmax[0].initialFmaxMhz
        }
    }

    # Per-core relative strength ranking: coreRelDelta[i] = avg_m(finalCo[m,i] - avgFinal[m])
    $coreRelDelta = [double[]]::new($tCores)
    $killerStageByCore = [int[]]::new($tCores)
    for ($i = 0; $i -lt $tCores; $i++) {
        $relSum = 0.0
        $stageCounts = @(0, 0, 0, 0, 0)
        $stageLatestTicks = @([long]-1, [long]-1, [long]-1, [long]-1, [long]-1)
        foreach ($k in $knots) {
            $relSum += ([double]$k.finalCo[$i] - [double]$k.avgFinalCo)
            $ks = [int]$k.killerStageIdx[$i]
            if ($ks -ge 0 -and $ks -le 4) {
                $stageCounts[$ks]++
                if ($k.completedUtcTicks -gt $stageLatestTicks[$ks]) {
                    $stageLatestTicks[$ks] = $k.completedUtcTicks
                }
            }
        }
        $coreRelDelta[$i] = [Math]::Round(($relSum / [double]$knots.Count), 4, [System.MidpointRounding]::AwayFromZero)

        $bestStage = -1
        $bestCnt = 0
        $bestTicks = [long]-1
        for ($sIdx = 0; $sIdx -le 4; $sIdx++) {
            if ($stageCounts[$sIdx] -gt $bestCnt -or ($stageCounts[$sIdx] -gt 0 -and $stageCounts[$sIdx] -eq $bestCnt -and $stageLatestTicks[$sIdx] -gt $bestTicks)) {
                $bestCnt = $stageCounts[$sIdx]
                $bestTicks = $stageLatestTicks[$sIdx]
                $bestStage = $sIdx
            }
        }
        $killerStageByCore[$i] = $bestStage
    }

    # StrongestCores / BottleneckCores per parity contract (#116)
    $minRel = [double]::PositiveInfinity
    $maxRel = [double]::NegativeInfinity
    for ($i = 0; $i -lt $tCores; $i++) {
        if ($coreRelDelta[$i] -lt $minRel) { $minRel = $coreRelDelta[$i] }
        if ($coreRelDelta[$i] -gt $maxRel) { $maxRel = $coreRelDelta[$i] }
    }

    $strongestCores = @()
    $bottleneckCores = @()
    if (($maxRel - $minRel) -ge 0.5) {
        $cap = [Math]::Min(2, [Math]::Max(1, [int][Math]::Floor($tCores / 2)))
        $indexed = @(for ($i = 0; $i -lt $tCores; $i++) { [PSCustomObject]@{ Core = $i; Delta = $coreRelDelta[$i] } })
        $strongestCores = @($indexed |
            Where-Object { $_.Delta -le ($minRel + 0.35 + 1e-9) } |
            Sort-Object -Property @{ Expression = { $_.Delta }; Ascending = $true }, @{ Expression = { $_.Core }; Ascending = $true } |
            Select-Object -First $cap |
            ForEach-Object { [int]$_.Core })
        $bottleneckCores = @($indexed |
            Where-Object { $_.Delta -ge ($maxRel - 0.35 - 1e-9) } |
            Sort-Object -Property @{ Expression = { $_.Delta }; Ascending = $false }, @{ Expression = { $_.Core }; Ascending = $true } |
            Select-Object -First $cap |
            ForEach-Object { [int]$_.Core })
    }

    $sweetSpot = Get-SiliconSweetSpotSolution -Knots $knots -PhysicalCores $tCores
    $sourceBclks = @($knots | ForEach-Object { [double]$_.bclkMhz })

    $baseModel = [PSCustomObject]@{
        hasHistory               = $true
        cpuName                  = $tCpuName
        cpuid                    = $tCpuid
        physicalCores            = $tCores
        knotCount                = $knots.Count
        runCount                 = $observations.Count
        sourceBclks              = $sourceBclks
        knots                    = $knots
        initialFmaxMhz           = $effInitFmax
        coreRelDelta             = $coreRelDelta
        strongestCores           = $strongestCores
        bottleneckCores          = $bottleneckCores
        killerStageByCore        = $killerStageByCore
        sweetSpotZeroWeakestBclk = $sweetSpot.sweetSpotZeroWeakestBclk
        sweetSpotZeroMeanBclk    = $sweetSpot.sweetSpotZeroMeanBclk
        ceilingLimitBclk         = $sweetSpot.ceilingLimitBclk
    }

    $pred = Get-SiliconCurvePrediction -Model $baseModel -TargetBclkMhz $clampedTargetBclk `
        -TargetSafetyBufferCo $TargetSafetyBufferCo -CoMin $CoMin -CoMax $CoMax -InitialFmaxMhz $effInitFmax

    return [PSCustomObject]@{
        hasHistory               = $true
        cpuName                  = $tCpuName
        cpuid                    = $tCpuid
        physicalCores            = $tCores
        knotCount                = $knots.Count
        runCount                 = $observations.Count
        sourceBclks              = $sourceBclks
        knots                    = $knots
        liveBclkMhz              = $clampedTargetBclk
        targetBclkMhz            = $clampedTargetBclk
        initialFmaxMhz           = $effInitFmax
        confidence               = $pred.confidence
        uncertaintyCo            = $pred.uncertaintyCo
        method                   = $pred.method
        chipAlpha                = $pred.chipAlpha
        effectiveCoMax           = $pred.effectiveCoMax
        exceedsCeilingCores      = $pred.exceedsCeilingCores
        predictedAvgFinalCo      = $pred.predictedAvgFinalCo
        predictedPeakFmaxMhz     = $pred.predictedPeakFmaxMhz
        predictedFinalCo         = $pred.predictedFinalCo
        predictedCores           = $pred.predictedCores
        coreRelDelta             = $coreRelDelta
        strongestCores           = $strongestCores
        bottleneckCores          = $bottleneckCores
        killerStageByCore        = $killerStageByCore
        sweetSpotZeroWeakestBclk = $sweetSpot.sweetSpotZeroWeakestBclk
        sweetSpotZeroMeanBclk    = $sweetSpot.sweetSpotZeroMeanBclk
        ceilingLimitBclk         = $sweetSpot.ceilingLimitBclk
        prediction               = $pred
    }
}

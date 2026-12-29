#Requires -Version 7.0
Set-StrictMode -Version Latest

if (-not (Get-Command ConvertTo-ProfileSlug -ErrorAction SilentlyContinue)) {
    $telemLib = Join-Path $PSScriptRoot 'Telemetry.ps1'
    if (Test-Path -Path $telemLib) { . $telemLib }
}

function ConvertTo-SafeBclkMhz {
    param(
        $Value,
        [double]$Default = 100.0
    )
    if ($null -eq $Value) { return $Default }
    $parsed = 0.0
    $s = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $Default }
    if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        if ($parsed -ge 95.0 -and $parsed -le 120.0) { return [Math]::Round($parsed, 3) }
    }
    return $Default
}

function Get-ProfilesDirectory {
    param([Parameter(Mandatory)]$Config)
    $pDir = [string](Get-Prop $Config.Paths 'ProfilesDir' '')
    if ([string]::IsNullOrWhiteSpace($pDir)) {
        $dRoot = [string](Get-Prop $Config 'DataRoot' '')
        if ([string]::IsNullOrWhiteSpace($dRoot)) {
            $dRoot = Split-Path -Path $Config.Paths.StateDir -Parent
        }
        $pDir = Join-Path $dRoot 'profiles'
    }
    return $pDir
}

function Test-ValidProfileSlug {
    param([string]$ProfileId = '')
    if ([string]::IsNullOrWhiteSpace($ProfileId)) { return $false }
    return ($ProfileId -cmatch '^[a-z0-9][a-z0-9\-]{0,62}$')
}

function Resolve-SafeProfilePath {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$ProfileId
    )
    $trimmed = $ProfileId.Trim()
    if (-not (Test-ValidProfileSlug -ProfileId $trimmed)) {
        throw "Invalid profile ID '$ProfileId'. Profile IDs must match ^[a-z0-9][a-z0-9\-]{0,62}$."
    }
    $dir = [System.IO.Path]::GetFullPath((Get-ProfilesDirectory -Config $Config))
    $full = [System.IO.Path]::GetFullPath((Join-Path $dir "$trimmed.json"))
    $dirPrefix = $dir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($dirPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Profile path traversal blocked for ID '$ProfileId'."
    }
    return $full
}

function Get-ProfileMetricsFromState {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State
    )
    $stStatus = [string](Get-Prop $State 'status' '')
    $isAborted = ($stStatus -like 'ABORTED*')
    $hw = Get-Prop $State 'hardware' $null
    $cpuName = ([string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')).Trim()
    $cpuid = ([string](Get-Prop $hw 'cpuid' '')).Trim()
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $ccds = [int](Get-Prop $hw 'ccds' 0)
    $isX3d = [bool](Get-Prop $hw 'isX3d' ($cpuName -imatch 'X3D'))
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $Config.Safety 'coMax' 5))
    $buf = [int](Get-Prop $State 'safetyBufferCo' (Get-Prop $Config.Safety 'safetyBufferCo' 1))
    $coresMap = Get-Prop $State 'cores' $null

    if ($physCores -le 0 -and $null -ne $coresMap) {
        if ($coresMap -is [System.Collections.IDictionary]) {
            $physCores = $coresMap.Count
        } else {
            $physCores = @($coresMap.PSObject.Properties).Count
        }
    }

    $coNums = [System.Collections.Generic.List[int]]::new()
    $coPairs = [System.Collections.Generic.List[string]]::new()
    $vecParts = [System.Collections.Generic.List[string]]::new()
    $distinctCcds = [System.Collections.Generic.HashSet[int]]::new()
    $hasCppc = $false

    if ($null -ne $coresMap -and $physCores -gt 0) {
        for ($i = 0; $i -lt $physCores; $i++) {
            $cs = Get-Prop $coresMap "$i" $null
            if ($null -eq $cs) { continue }
            $ccd = [int](Get-Prop $cs 'ccd' 0)
            [void]$distinctCcds.Add($ccd)
            $slot = [int](Get-Prop $cs 'physicalSlot' $i)
            $cppc = [int](Get-Prop $cs 'cppcPerfRank' 0)
            if ($cppc -gt 0) { $hasCppc = $true }
            $vecParts.Add("${ccd}:${slot}:${cppc}")

            if ($isAborted) { continue }
            $finRec = Get-Prop $cs 'finalRecommendedCo' $null
            $comb = Get-Prop $cs 'combinedLimit' $null
            $deep = Get-Prop $cs 'deepIsolatedLimit' $null
            $finCo = if ($null -ne $finRec) { [int]$finRec }
                     elseif ($null -ne $comb) { [Math]::Min($coMax, [int]$comb + $buf) }
                     elseif ($null -ne $deep) { [Math]::Min($coMax, [int]$deep + $buf) }
                     else { $null }
            if ($null -eq $finCo) { continue }
            $coNums.Add($finCo)
            $coPairs.Add("${i}:${finCo}")
        }
    }

    if ($ccds -le 0) {
        $ccds = [Math]::Max(1, $distinctCcds.Count)
    }

    $avgCo = if ($coNums.Count -gt 0) { [Math]::Round(($coNums | Measure-Object -Average).Average, 1) } else { 0.0 }
    $minCo = if ($coNums.Count -gt 0) { [int]($coNums | Measure-Object -Minimum).Minimum } else { 0 }
    $maxCo = if ($coNums.Count -gt 0) { [int]($coNums | Measure-Object -Maximum).Maximum } else { 0 }
    $coSummary = $coPairs -join ','
    $siliconVector = if ($hasCppc) { $vecParts -join ',' } else { '' }

    $pbo = Get-Prop $State 'pboEnvelope' $null
    $pboMode = if ($null -ne $pbo) { [string](Get-Prop $pbo 'selectedName' 'BIOS_Current') } else { 'BIOS_Current' }
    $pboPpt = if ($null -ne $pbo) { Get-Prop $pbo 'ppt' $null } else { $null }
    $pboTdc = if ($null -ne $pbo) { Get-Prop $pbo 'tdc' $null } else { $null }
    $pboEdc = if ($null -ne $pbo) { Get-Prop $pbo 'edc' $null } else { $null }
    $fmaxMhz = if ($null -ne $pbo) { Get-Prop $pbo 'fmaxMhz' $null } else { $null }

    $finBench = Get-Prop $State 'finalBench' $null
    $acObj = Get-Prop $finBench 'allCoreBench' $null
    $ycObj = Get-Prop $finBench 'ycruncherMulti' $null
    $allCoreOps = Get-Prop $acObj 'totalScoreOpsPerSec' (Get-Prop $acObj 'scoreOpsPerSec' $null)
    if ($null -ne $allCoreOps) { $allCoreOps = [Math]::Round([double]$allCoreOps, 1) }
    $ycMultiSec = Get-Prop $ycObj 'computeTimeSec' $null
    if ($null -ne $ycMultiSec) { $ycMultiSec = [Math]::Round([double]$ycMultiSec, 3) }
    $peakTempC = Get-Prop $ycObj 'peakTempC' (Get-Prop $acObj 'peakTempC' $null)
    if ($null -ne $peakTempC) { $peakTempC = [Math]::Round([double]$peakTempC, 1) }

    $sl = Get-Prop $State 'siliconLottery' $null
    $lotteryTier = if ($null -ne $sl) { [string](Get-Prop $sl 'tier' '') } else { '' }
    $lotteryPct = if ($null -ne $sl) { Get-Prop $sl 'percentile' $null } else { $null }
    if ($null -ne $lotteryPct) { $lotteryPct = [int]$lotteryPct }

    $tuningProfile = [string](Get-Prop $State 'profileName' $Config.ProfileName)
    if ([string]::IsNullOrWhiteSpace($tuningProfile)) { $tuningProfile = 'Standard' }

    return [ordered]@{
        cpuName           = $cpuName
        cpuid             = $cpuid
        physicalCores     = $physCores
        ccds              = $ccds
        isX3d             = $isX3d
        siliconVector     = $siliconVector
        tuningProfile     = $tuningProfile
        avgCo             = $avgCo
        minCo             = $minCo
        maxCo             = $maxCo
        coSummary         = $coSummary
        pboMode           = $pboMode
        pboPpt            = if ($null -ne $pboPpt) { [int]$pboPpt } else { $null }
        pboTdc            = if ($null -ne $pboTdc) { [int]$pboTdc } else { $null }
        pboEdc            = if ($null -ne $pboEdc) { [int]$pboEdc } else { $null }
        fmaxMhz           = if ($null -ne $fmaxMhz) { [int]$fmaxMhz } else { $null }
        allCoreOpsPerSec  = $allCoreOps
        ycMultiSec        = $ycMultiSec
        peakTempC         = $peakTempC
        lotteryTier       = $lotteryTier
        lotteryPercentile = $lotteryPct
        coreCountFound    = $coNums.Count
    }
}

function Get-SavedProfiles {
    param([Parameter(Mandatory)]$Config)
    $dir = Get-ProfilesDirectory -Config $Config
    if ([string]::IsNullOrWhiteSpace($dir) -or (-not (Test-Path -Path $dir))) {
        return @()
    }
    $items = [System.Collections.Generic.List[object]]::new()
    try {
        $files = @(Get-ChildItem -Path $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            try {
                $obj = Read-JsonShared -Path $f.FullName
                if ($null -eq $obj) { continue }
                $id = [string](Get-Prop $obj 'id' '')
                $name = [string](Get-Prop $obj 'name' '')
                $stObj = Get-Prop $obj 'state' $null
                if ([string]::IsNullOrWhiteSpace($id) -or $null -eq $stObj) { continue }
                if (-not (Test-ValidProfileSlug -ProfileId $id)) { continue }
                $savedUtc = Convert-IsoUtcString (Get-Prop $obj 'savedUtc' $f.LastWriteTimeUtc.ToString('O'))
                $sortDt = ConvertFrom-UtcTimestamp -Value $savedUtc -Default $f.LastWriteTimeUtc
                $items.Add([PSCustomObject]@{
                    SortTicks = $sortDt.Ticks
                    Profile   = $obj
                })
            }
            catch {
                # Corrupt profile file must never break profile vault listing
            }
        }
    }
    catch {
        return @()
    }
    if ($items.Count -eq 0) { return @() }
    $sorted = @($items | Sort-Object -Property SortTicks -Descending | ForEach-Object { $_.Profile })
    return $sorted
}

function Get-Am5SiliconLotteryEstimate {
    param(
        [double]$AvgCo,
        [string]$ArchGeneration = 'Zen5',
        [bool]$IsX3d = $false
    )
    $isZen5 = ($ArchGeneration -imatch 'Zen5')
    if ($isZen5 -and $IsX3d) { $mean = -21.5; $sd = 6.0; $cohort = 'Zen 5 X3D Reference Cohort' }
    elseif ($isZen5)         { $mean = -23.5; $sd = 6.5; $cohort = 'Zen 5 AM5 Reference Cohort' }
    elseif ($IsX3d)          { $mean = -22.0; $sd = 6.0; $cohort = 'Zen 4 X3D Reference Cohort' }
    else                     { $mean = -24.5; $sd = 6.5; $cohort = 'Zen 4 AM5 Reference Cohort' }

    $z = ($mean - $AvgCo) / $sd
    # Abramowitz & Stegun 7.1.26 erf approximation (matches cloud/undervolty-telemetry/src/index.mjs)
    $x = $z / [Math]::Sqrt(2.0)
    $sign = if ($x -lt 0) { -1.0 } else { 1.0 }
    $ax = [Math]::Abs($x)
    $t = 1.0 / (1.0 + 0.3275911 * $ax)
    $erf = $sign * (1.0 - (((((1.061405429 * $t - 1.453152027) * $t) + 1.421413741) * $t - 0.284496736) * $t + 0.254829592) * $t * [Math]::Exp(-$ax * $ax))
    $cdf = 0.5 * (1.0 + $erf)
    $pct = [Math]::Max(1, [Math]::Min(99, [int][Math]::Round($cdf * 100.0)))
    $tier = if ($pct -ge 92) { 'Diamond Silicon' } elseif ($pct -ge 75) { 'Gold Silicon' } elseif ($pct -ge 45) { 'Silver Silicon' } else { 'Bronze Silicon' }
    return [ordered]@{
        source     = 'offline-am5-prior'
        cohort     = $cohort
        avgCo      = [Math]::Round($AvgCo, 1)
        percentile = $pct
        topPercent = [Math]::Max(1, 100 - $pct)
        tier       = $tier
    }
}

function Get-SavedProfileById {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$ProfileId,
        [switch]$AsHashtable
    )
    if (-not (Test-ValidProfileSlug -ProfileId $ProfileId.Trim())) { return $null }
    $path = Resolve-SafeProfilePath -Config $Config -ProfileId $ProfileId
    if (-not (Test-Path -Path $path)) { return $null }
    return (Read-JsonShared -Path $path -AsHashtable:$AsHashtable)
}

function Save-NamedProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$Name,
        [string]$Notes = '',
        [double]$BclkMhz = 100.0,
        [switch]$SyncCloud,
        [string]$SlugOverride = '',
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = '',
        [string]$CloudSyncedUtcOverride = ''
    )
    if ([string]::IsNullOrWhiteSpace($Name)) {
        throw 'Profile -Name cannot be empty.'
    }
    $cleanName = $Name.Trim()
    if ($cleanName.Length -gt 80) { $cleanName = $cleanName.Substring(0, 80).Trim() }
    $cleanNotes = if ($null -ne $Notes) { $Notes.Trim() } else { '' }
    if ($cleanNotes.Length -gt 500) { $cleanNotes = $cleanNotes.Substring(0, 500).Trim() }
    $clampedBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, [double]$BclkMhz)), 3)

    $slug = if (-not [string]::IsNullOrWhiteSpace($SlugOverride)) {
        ConvertTo-ProfileSlug -Name $SlugOverride
    } else {
        ConvertTo-ProfileSlug -Name $cleanName
    }
    $destPath = Resolve-SafeProfilePath -Config $Config -ProfileId $slug

    $stateCopy = ConvertTo-OrderedHashtableRecursive -InputObject $State
    if ($null -eq $stateCopy -or (-not ($stateCopy -is [System.Collections.IDictionary]))) {
        throw 'Invalid state object supplied to Save-NamedProfile.'
    }
    $saveStatus = [string](Get-Prop $stateCopy 'status' '')
    if ($saveStatus -like 'ABORTED*' -or ($saveStatus -and $saveStatus -ne 'COMPLETED')) {
        throw "Cannot save named profile: run status is '$saveStatus' (only COMPLETED runs with verified CO values can be saved)."
    }
    $metrics = Get-ProfileMetricsFromState -Config $Config -State $stateCopy
    if ($metrics.coreCountFound -le 0) {
        throw 'Cannot save named profile: state contains no verified per-core CO data.'
    }

    $existing = Get-SavedProfileById -Config $Config -ProfileId $slug
    $prevCloudSync = $null
    if ($null -ne $existing) {
        $prevBclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $existing 'bclkMhz' 100.0)
        $unchanged = ([string](Get-Prop $existing 'coSummary' '') -eq $metrics.coSummary) -and
                     ([string](Get-Prop $existing 'notes' '') -eq $cleanNotes) -and
                     ([string](Get-Prop $existing 'name' '') -eq $cleanName) -and
                     ([Math]::Abs($prevBclk - $clampedBclk) -lt 0.001)
        if ($unchanged) {
            $pcsRaw = Get-Prop $existing 'cloudSyncedUtc' $null
            if ($null -ne $pcsRaw -and (-not [string]::IsNullOrWhiteSpace([string]$pcsRaw))) {
                $prevCloudSync = Convert-IsoUtcString $pcsRaw
            }
        }
    }
    $cloudSyncedUtc = if (-not [string]::IsNullOrWhiteSpace($CloudSyncedUtcOverride)) {
        $CloudSyncedUtcOverride
    } else {
        $prevCloudSync
    }

    $lotTierOut = $metrics.lotteryTier
    $lotPctOut = $metrics.lotteryPercentile
    if ([string]::IsNullOrWhiteSpace([string]$lotTierOut) -and $null -ne $metrics.avgCo) {
        $hwSave = Get-Prop $stateCopy 'hardware' $null
        $archSave = [string](Get-Prop $hwSave 'archGeneration' '')
        if ([string]::IsNullOrWhiteSpace($archSave)) {
            $archSave = if ($metrics.cpuName -imatch '\b9\d{3}') { 'Zen5' } else { 'Zen4' }
        }
        $estLotSave = Get-Am5SiliconLotteryEstimate -AvgCo ([double]$metrics.avgCo) -ArchGeneration $archSave -IsX3d ([bool]$metrics.isX3d)
        $lotTierOut = $estLotSave['tier']
        $lotPctOut = $estLotSave['percentile']
        if ($null -eq (Get-Prop $stateCopy 'siliconLottery' $null)) {
            $stateCopy['siliconLottery'] = $estLotSave
        }
    }

    $nowIso = [DateTime]::UtcNow.ToString('O')
    $profileObj = [ordered]@{
        schemaVersion     = 1
        id                = $slug
        name              = $cleanName
        notes             = $cleanNotes
        bclkMhz           = $clampedBclk
        savedUtc          = $nowIso
        cloudSyncedUtc    = $cloudSyncedUtc
        cpuName           = $metrics.cpuName
        cpuid             = $metrics.cpuid
        physicalCores     = $metrics.physicalCores
        ccds              = $metrics.ccds
        isX3d             = $metrics.isX3d
        siliconVector     = $metrics.siliconVector
        tuningProfile     = $metrics.tuningProfile
        avgCo             = $metrics.avgCo
        minCo             = $metrics.minCo
        maxCo             = $metrics.maxCo
        coSummary         = $metrics.coSummary
        pboMode           = $metrics.pboMode
        pboPpt            = $metrics.pboPpt
        pboTdc            = $metrics.pboTdc
        pboEdc            = $metrics.pboEdc
        fmaxMhz           = $metrics.fmaxMhz
        allCoreOpsPerSec  = $metrics.allCoreOpsPerSec
        ycMultiSec        = $metrics.ycMultiSec
        peakTempC         = $metrics.peakTempC
        lotteryTier       = $lotTierOut
        lotteryPercentile = $lotPctOut
        state             = $stateCopy
    }

    Save-JsonAtomic -Path $destPath -Data $profileObj

    if ($SyncCloud) {
        try {
            $consent = Get-TelemetryConsent -Config $Config
            if ($consent.OptedIn -and (-not [bool](Get-Prop $stateCopy 'simulated' $false))) {
                $cRes = Save-CloudVaultProfile -Config $Config -State $stateCopy `
                    -ProfileSlug $slug -ProfileLabel $cleanName -Notes $cleanNotes -BclkMhz $clampedBclk `
                    -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride
                if ($null -ne $cRes -and $cRes.Ok -and $cRes.Saved) {
                    $profileObj['cloudSyncedUtc'] = if (-not [string]::IsNullOrWhiteSpace($cRes.UpdatedUtc)) {
                        $cRes.UpdatedUtc
                    } else {
                        [DateTime]::UtcNow.ToString('O')
                    }
                    Save-JsonAtomic -Path $destPath -Data $profileObj
                }
            }
        }
        catch {
            # Local save already succeeded; cloud sync failure is non-fatal
        }
    }

    return $profileObj
}

function Save-AutoProfileBeforeOverwrite {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State
    )
    if ($null -eq $State) { return $null }
    if ([string](Get-Prop $State 'status' '') -ne 'COMPLETED') { return $null }
    if ([bool](Get-Prop $State 'simulated' $false)) { return $null }

    $metrics = Get-ProfileMetricsFromState -Config $Config -State $State
    if ($metrics.coreCountFound -le 0) { return $null }

    # Deduplicate: skip if any existing saved profile for the same CPU already has identical coSummary + tuningProfile
    $existingList = @(Get-SavedProfiles -Config $Config)
    $normCpu = Convert-NormalizedCpuName $metrics.cpuName
    $normCpuid = Convert-NormalizedCpuid $metrics.cpuid
    foreach ($ep in $existingList) {
        $epCpu = Convert-NormalizedCpuName ([string](Get-Prop $ep 'cpuName' ''))
        $epCpuid = Convert-NormalizedCpuid ([string](Get-Prop $ep 'cpuid' ''))
        $sameCpu = ($epCpu -ieq $normCpu) -and (
            [string]::IsNullOrWhiteSpace($normCpuid) -or
            [string]::IsNullOrWhiteSpace($epCpuid) -or
            ($epCpuid -ieq $normCpuid)
        )
        if ($sameCpu -and
            ([string](Get-Prop $ep 'coSummary' '') -eq $metrics.coSummary) -and
            ([string](Get-Prop $ep 'tuningProfile' '') -ieq $metrics.tuningProfile)) {
            return $null
        }
    }

    $savedProf = $metrics.tuningProfile
    $avgStr = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', [double]$metrics.avgCo)
    $autoName = "Auto-Saved: $savedProf (Avg CO $avgStr)"
    $tsSlug = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $baseSlug = ConvertTo-ProfileSlug -Name "auto-saved-$($savedProf.ToLowerInvariant())-$tsSlug"
    $hwBclkRaw = Get-Prop (Get-Prop $State 'hardware' $null) 'bclkMhz' $null
    $bclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $State 'bclkMhz' $hwBclkRaw)
    $notes = [string](Get-Prop $State 'notes' 'Automatically saved before starting a fresh or switched tuning run.')

    return (Save-NamedProfile -Config $Config -State $State -Name $autoName -Notes $notes -BclkMhz $bclk -SlugOverride $baseSlug)
}

function Invoke-ActivateSavedProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$ProfileId,
        [ValidateRange(0, 10)][int]$AddSafetyMargin = 0,
        [switch]$ApplyNow,
        [switch]$ForceCpuMismatch,
        $LiveIdentity = $null,
        [string]$SmuCtlPathOverride = ''
    )
    $prof = Get-SavedProfileById -Config $Config -ProfileId $ProfileId -AsHashtable
    if ($null -eq $prof) {
        throw "Saved profile '$ProfileId' not found in '$(Get-ProfilesDirectory -Config $Config)'."
    }
    $rawState = Get-Prop $prof 'state' $null
    if ($null -eq $rawState) {
        throw "Saved profile '$ProfileId' does not contain a valid state snapshot."
    }

    $stateHt = ConvertTo-OrderedHashtableRecursive -InputObject $rawState
    $embStatus = [string](Get-Prop $stateHt 'status' '')
    if ($embStatus -like 'ABORTED*') {
        throw "Refusing to activate saved profile '$ProfileId': embedded state status is '$embStatus' (aborted / unverified)."
    }
    $embMetrics = Get-ProfileMetricsFromState -Config $Config -State $stateHt
    if ($embMetrics.coreCountFound -le 0) {
        throw "Refusing to activate saved profile '$ProfileId': embedded state contains no verified per-core Curve Optimizer offsets."
    }
    if (-not $ForceCpuMismatch) {
        $hwMatch = Test-StateMatchesHardware -State $stateHt -LiveIdentity $LiveIdentity
        if ($hwMatch.IsCpuMismatch) {
            throw "CPU mismatch activating profile '$ProfileId': $($hwMatch.Reason). Pass -ForceCpuMismatch to override."
        }
    }

    $stateHt['status'] = 'COMPLETED'
    $stateHt['activeProfileId'] = [string](Get-Prop $prof 'id' $ProfileId)
    $stateHt['activeProfileName'] = [string](Get-Prop $prof 'name' $ProfileId)
    $profNotes = [string](Get-Prop $prof 'notes' '')
    if (-not [string]::IsNullOrWhiteSpace($profNotes)) { $stateHt['notes'] = $profNotes }
    $profBclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $prof 'bclkMhz' 100.0)
    $stateHt['bclkMhz'] = $profBclk
    if ($stateHt.Contains('hardware') -and ($stateHt['hardware'] -is [System.Collections.IDictionary])) {
        $stateHt['hardware']['bclkMhz'] = $profBclk
    }

    $baseAdd = [int](Get-Prop $stateHt 'userSafetyAddCo' 0)
    $targetSafetyAdd = [Math]::Max(0, [Math]::Min(15, $baseAdd + $AddSafetyMargin))

    # Non-destructive Safety Margin Dial recomputation (preserves discoveredFinalCo, clamps negative cores at 0)
    $dialRes = Set-SafetyMarginDial -Config $Config -UserSafetyAddCo $targetSafetyAdd -StateOverride $stateHt -NoSave
    $finalState = $dialRes.State
    $finalState['updatedUtc'] = [DateTime]::UtcNow.ToString('O')

    Initialize-WorkingDirectories -Config $Config
    Save-JsonAtomic -Path $Config.Paths.StateFile -Data $finalState

    # Clear any POST_CRASH_HOLD / TRIPPED guard & acknowledge stale post_crash_alert.json when activating a profile cleanly
    $guardPath = Join-Path $Config.Paths.StateDir 'boot_apply_guard.json'
    if (Test-Path -Path $guardPath) {
        $gObj = Read-JsonShared -Path $guardPath
        $gSt = if ($null -ne $gObj) { [string](Get-Prop $gObj 'status' '') } else { '' }
        if ($gSt -in @('POST_CRASH_HOLD', 'TRIPPED')) {
            Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
        }
    }
    if (Get-Command Set-PostCrashAlertAcknowledged -ErrorAction SilentlyContinue) {
        [void](Set-PostCrashAlertAcknowledged -StateDirPath $Config.Paths.StateDir)
    }

    $artifacts = $null
    if (-not (Get-Command Export-FinalArtifacts -ErrorAction SilentlyContinue)) {
        $repLib = Join-Path $PSScriptRoot 'ReportGenerator.ps1'
        if (Test-Path -Path $repLib) { . $repLib }
    }
    if (Get-Command Export-FinalArtifacts -ErrorAction SilentlyContinue) {
        $artifacts = Export-FinalArtifacts -Config $Config -State $finalState
    }

    # Check whether Boot Auto-Apply metadata exists & was refreshed for this CPU
    $bootRefreshed = $false
    $metaPath = Join-Path $Config.Paths.StateDir 'boot_auto_apply.json'
    if (Test-Path -Path $metaPath) {
        try {
            $bm = Read-JsonShared -Path $metaPath
            if ($null -ne $bm -and [string](Get-Prop $bm 'coMap' '') -eq $dialRes.CoMap) {
                $bootRefreshed = $true
            }
        } catch {}
    }

    $appliedLive = $false
    if ($ApplyNow) {
        $applyScriptPath = if ($null -ne $artifacts -and (-not [string]::IsNullOrWhiteSpace([string]$artifacts.ApplyScript))) {
            [string]$artifacts.ApplyScript
        } else {
            Join-Path $Config.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
        }
        if (-not (Test-Path -Path $applyScriptPath)) {
            throw "Apply script not found at '$applyScriptPath'."
        }
        $applyParams = @{}
        if ($ForceCpuMismatch) { $applyParams['ForceCpuMismatch'] = $true }
        if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) { $applyParams['SmuCtlPathOverride'] = $SmuCtlPathOverride }
        $global:LASTEXITCODE = 0
        & $applyScriptPath @applyParams
        if ($LASTEXITCODE -ne 0) {
            throw "Apply-FinalOverclock.ps1 failed with exit code $LASTEXITCODE."
        }
        $appliedLive = $true
    }

    return [PSCustomObject]@{
        Ok              = $true
        ProfileId       = [string](Get-Prop $prof 'id' $ProfileId)
        ProfileName     = [string](Get-Prop $prof 'name' $ProfileId)
        UserSafetyAddCo = $targetSafetyAdd
        CoSummary       = $dialRes.CoMap
        AppliedLive     = $appliedLive
        BootRefreshed   = $bootRefreshed
        Artifacts       = $artifacts
        State           = $finalState
    }
}

function Export-SavedProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$ProfileId,
        [Parameter(Mandatory)][string]$DestinationPath
    )
    $prof = Get-SavedProfileById -Config $Config -ProfileId $ProfileId -AsHashtable
    if ($null -eq $prof) {
        throw "Saved profile '$ProfileId' not found."
    }
    $outPath = $DestinationPath.Trim()
    if ((Test-Path -Path $outPath -PathType Container)) {
        $outPath = Join-Path $outPath "$($prof['id']).uvprofile.json"
    }
    elseif (-not $outPath.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase)) {
        $outPath = "$outPath.uvprofile.json"
    }
    Save-JsonAtomic -Path $outPath -Data $prof
    return [PSCustomObject]@{
        Ok        = $true
        ProfileId = [string]$prof['id']
        Name      = [string]$prof['name']
        Path      = [System.IO.Path]::GetFullPath($outPath)
    }
}

function Import-SavedProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SourcePath,
        [string]$Name = '',
        [string]$Notes = '',
        [Nullable[double]]$BclkMhz = $null,
        [switch]$SyncCloud,
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($SourcePath) -and $SourcePath.Trim().StartsWith('UV1:', [System.StringComparison]::OrdinalIgnoreCase)) {
        return (Import-UndervoltyTransferCode -Config $Config -TransferCode $SourcePath -Name $Name -Notes $Notes `
            -BclkMhz $BclkMhz -SyncCloud:$SyncCloud -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride)
    }
    if ([string]::IsNullOrWhiteSpace($SourcePath) -or (-not (Test-Path -Path $SourcePath))) {
        throw "Import path not found: '$SourcePath'."
    }

    $resolvedSource = (Resolve-Path -Path $SourcePath).Path
    $jsonPath = $resolvedSource
    if (Test-Path -Path $resolvedSource -PathType Container) {
        $nestedState = Join-Path $resolvedSource 'state\state.json'
        $directState = Join-Path $resolvedSource 'state.json'
        if (Test-Path -Path $nestedState -PathType Leaf) {
            $jsonPath = $nestedState
        }
        elseif (Test-Path -Path $directState -PathType Leaf) {
            $jsonPath = $directState
        }
        else {
            throw "Folder '$resolvedSource' does not contain 'state\state.json' or 'state.json'."
        }
    }

    $parsed = Read-JsonShared -Path $jsonPath -AsHashtable
    if ($null -eq $parsed) {
        throw "Failed to parse JSON from '$jsonPath'."
    }

    $stateObj = $null
    $defaultName = ''
    $defaultNotes = ''
    $defaultBclk = 100.0
    $slugOverride = ''

    # Format 1: Exported .uvprofile.json wrapper (has nested 'state' object with hardware + cores)
    $nestedSt = Get-Prop $parsed 'state' $null
    if ($null -ne $nestedSt -and ($null -ne (Get-Prop $nestedSt 'cores' $null))) {
        $stateObj = $nestedSt
        $defaultName = [string](Get-Prop $parsed 'name' '')
        $defaultNotes = [string](Get-Prop $parsed 'notes' '')
        $bRaw = Get-Prop $parsed 'bclkMhz' $null
        if ($null -ne $bRaw) { $defaultBclk = ConvertTo-SafeBclkMhz -Value $bRaw }
        $rawId = [string](Get-Prop $parsed 'id' '')
        if ([string]::IsNullOrWhiteSpace($Name) -and (Test-ValidProfileSlug -ProfileId $rawId)) {
            $slugOverride = $rawId
        }
    }
    # Format 2: Raw state.json (direct hardware + cores)
    elseif ($null -ne (Get-Prop $parsed 'cores' $null) -and $null -ne (Get-Prop $parsed 'hardware' $null)) {
        $stateObj = $parsed
        $metrics = Get-ProfileMetricsFromState -Config $Config -State $stateObj
        $avgStr = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', [double]$metrics.avgCo)
        $srcLeaf = Split-Path -Path $resolvedSource -Leaf
        $defaultName = "Imported: $($metrics.tuningProfile) (Avg CO $avgStr)"
        $defaultNotes = "Imported from $srcLeaf"
        $bRaw = Get-Prop $parsed 'bclkMhz' $null
        if ($null -ne $bRaw) { $defaultBclk = ConvertTo-SafeBclkMhz -Value $bRaw }
    }
    else {
        throw "File '$jsonPath' is neither a valid Undervolty profile (.uvprofile.json) nor a state.json tuning snapshot."
    }

    $finalName = if (-not [string]::IsNullOrWhiteSpace($Name)) { $Name.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($defaultName)) { $defaultName } else { 'Imported Profile' }
    $finalNotes = if (-not [string]::IsNullOrWhiteSpace($Notes)) { $Notes.Trim() } else { $defaultNotes }
    $finalBclk = if ($null -ne $BclkMhz) { [double]$BclkMhz } else { $defaultBclk }

    return (Save-NamedProfile -Config $Config -State $stateObj -Name $finalName -Notes $finalNotes `
        -BclkMhz $finalBclk -SyncCloud:$SyncCloud -SlugOverride $slugOverride `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride)
}

function Remove-SavedProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$ProfileId
    )
    $path = Resolve-SafeProfilePath -Config $Config -ProfileId $ProfileId
    if (Test-Path -Path $path) {
        Remove-Item -Path $path -Force -ErrorAction Stop
        return [PSCustomObject]@{
            Ok        = $true
            Deleted   = $true
            ProfileId = $ProfileId.Trim()
        }
    }
    return [PSCustomObject]@{
        Ok        = $true
        Deleted   = $false
        ProfileId = $ProfileId.Trim()
    }
}

function Find-ImportablePortableTunes {
    param(
        [Parameter(Mandatory)]$Config,
        [string[]]$SearchRoots = $null,
        $LiveIdentity = $null
    )
    $results = [System.Collections.Generic.List[object]]::new()
    $seenDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $excludeDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ex in @($Config.DataRoot, $Config.RepoRoot)) {
        if (-not [string]::IsNullOrWhiteSpace($ex)) {
            try { [void]$excludeDirs.Add([System.IO.Path]::GetFullPath($ex).TrimEnd('\', '/')) } catch {}
        }
    }

    $candidates = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $SearchRoots -and $SearchRoots.Count -gt 0) {
        foreach ($sr in $SearchRoots) {
            if ([string]::IsNullOrWhiteSpace($sr) -or (-not (Test-Path -Path $sr))) { continue }
            $candidates.Add($sr)
            try {
                foreach ($sub in @(Get-ChildItem -Path $sr -Directory -ErrorAction SilentlyContinue)) {
                    $candidates.Add($sub.FullName)
                }
            } catch {}
        }
    }
    else {
        $userProfile = [string]$env:USERPROFILE
        if (-not [string]::IsNullOrWhiteSpace($userProfile)) {
            foreach ($parentRel in @('Downloads', 'Desktop', 'Documents')) {
                $pDir = Join-Path $userProfile $parentRel
                if (Test-Path -Path $pDir) {
                    try {
                        foreach ($d in @(Get-ChildItem -Path $pDir -Directory -Filter 'Undervolty*' -ErrorAction SilentlyContinue)) {
                            $candidates.Add($d.FullName)
                        }
                        foreach ($d in @(Get-ChildItem -Path $pDir -Directory -Filter 'undervolt-finder*' -ErrorAction SilentlyContinue)) {
                            $candidates.Add($d.FullName)
                        }
                    } catch {}
                }
            }
            foreach ($directRel in @('Documents\Code\undervolt-finder', 'Documents\undervolt-finder')) {
                $directPath = Join-Path $userProfile $directRel
                if (Test-Path -Path $directPath) { $candidates.Add($directPath) }
            }
        }
    }

    # Also auto-discover mounted Undervolty USB (UVDATA:\undervolty) drives so Windows Vault sees USB runs automatically!
    try {
        foreach ($drv in @([System.IO.DriveInfo]::GetDrives())) {
            if (-not $drv.IsReady) { continue }
            if ($drv.DriveType -notin @([System.IO.DriveType]::Removable, [System.IO.DriveType]::Fixed)) { continue }
            $uvSub = Join-Path $drv.RootDirectory.FullName 'undervolty'
            if ((Test-Path -Path (Join-Path $uvSub 'state\state.json') -PathType Leaf)) {
                $candidates.Add($uvSub)
            }
        }
    } catch {}

    $live = $LiveIdentity
    if ($null -eq $live) {
        try { $live = Get-LiveProcessorIdentity } catch { $live = $null }
    }

    foreach ($cand in $candidates) {
        try {
            $fullDir = [System.IO.Path]::GetFullPath($cand).TrimEnd('\', '/')
            if ($excludeDirs.Contains($fullDir)) { continue }
            if (-not $seenDirs.Add($fullDir)) { continue }

            $stPath = Join-Path $fullDir 'state\state.json'
            if (-not (Test-Path -Path $stPath -PathType Leaf)) { continue }
            $stObj = Read-JsonShared -Path $stPath
            if ($null -eq $stObj) { continue }
            if ($null -eq (Get-Prop $stObj 'cores' $null) -or $null -eq (Get-Prop $stObj 'hardware' $null)) { continue }

            $metrics = Get-ProfileMetricsFromState -Config $Config -State $stObj
            if ($metrics.coreCountFound -le 0) { continue }
            $hwCmp = Test-StateMatchesHardware -State $stObj -LiveIdentity $live

            $results.Add([PSCustomObject]@{
                FolderPath     = $fullDir
                StateFilePath  = $stPath
                CpuName        = $metrics.cpuName
                Cpuid          = $metrics.cpuid
                PhysicalCores  = $metrics.physicalCores
                TuningProfile  = $metrics.tuningProfile
                Status         = [string](Get-Prop $stObj 'status' '')
                AvgCo          = $metrics.avgCo
                CoSummary      = $metrics.coSummary
                UpdatedUtc     = Convert-IsoUtcString (Get-Prop $stObj 'updatedUtc' (Get-Prop $stObj 'completedUtc' ''))
                MatchesLiveCpu = [bool]$hwCmp.Matches
            })
        }
        catch {
            # Best-effort scan; never throw
        }
    }

    if ($results.Count -eq 0) { return @() }
    return @($results | Sort-Object -Property UpdatedUtc -Descending)
}

function ConvertTo-SanitizedTransferString {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text = '',
        [int]$MaxLength = 240
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    if (Get-Command ConvertTo-SafeCloudString -ErrorAction SilentlyContinue) {
        return (ConvertTo-SafeCloudString -Text $Text -MaxLength $MaxLength)
    }
    $clean = $Text.Trim()
    $clean = $clean -replace '\\\\[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '[A-Za-z]:(?:\\|/)[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '/(?:Users|home)/[^\s"''<>|]+', '[path]'
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength) }
    return $clean.Trim()
}

function ConvertTo-NormalizedCurveShaperSpec {
    param([AllowNull()][AllowEmptyString()][string]$Spec = '')
    if ([string]::IsNullOrWhiteSpace($Spec)) { return '' }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($seg in ($Spec.Trim() -split ';')) {
        $s = $seg.Trim()
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($s -imatch '^(min|low|med|high|max)\s*:\s*(-?\d+)\s*,\s*(-?\d+)\s*,\s*(-?\d+)$') {
            $tier = $Matches[1].ToLowerInvariant()
            $lo = [Math]::Max(-30, [Math]::Min(30, [int]$Matches[2]))
            $md = [Math]::Max(-30, [Math]::Min(30, [int]$Matches[3]))
            $hi = [Math]::Max(-30, [Math]::Min(30, [int]$Matches[4]))
            if ($lo -ne 0 -or $md -ne 0 -or $hi -ne 0) {
                $parts.Add("${tier}:${lo},${md},${hi}")
            }
        }
    }
    return ($parts -join ';')
}

function ConvertTo-UndervoltyTransferCode {
    param(
        $Profile = $null,
        $State = $null,
        $Config = $null,
        [string]$ProfileId = '',
        [string]$Name = '',
        [string]$Notes = '',
        [Nullable[double]]$BclkMhz = $null
    )
    $profObj = $Profile
    if ($null -eq $profObj -and (-not [string]::IsNullOrWhiteSpace($ProfileId))) {
        if ($null -eq $Config) {
            throw 'Specify -Config when passing -ProfileId to ConvertTo-UndervoltyTransferCode.'
        }
        $profObj = Get-SavedProfileById -Config $Config -ProfileId $ProfileId -AsHashtable
        if ($null -eq $profObj) {
            throw "Saved profile '$ProfileId' not found."
        }
    }

    $stateObj = $State
    $metaName = $Name
    $metaNotes = $Notes
    $metaBclk = $BclkMhz

    if ($null -ne $profObj) {
        $nestedSt = Get-Prop $profObj 'state' (Get-Prop $profObj 'RawState' $null)
        if ($null -ne $nestedSt) {
            $stateObj = $nestedSt
        }
        elseif ($null -eq $stateObj -and ($null -ne (Get-Prop $profObj 'cores' $null) -or $null -ne (Get-Prop $profObj 'hardware' $null))) {
            $stateObj = $profObj
        }
        if ([string]::IsNullOrWhiteSpace($metaName)) {
            $metaName = [string](Get-Prop $profObj 'name' (Get-Prop $profObj 'Name' ''))
        }
        if ([string]::IsNullOrWhiteSpace($metaNotes)) {
            $metaNotes = [string](Get-Prop $profObj 'notes' (Get-Prop $profObj 'Notes' ''))
        }
        if ($null -eq $metaBclk) {
            $bCand = Get-Prop $profObj 'bclkMhz' (Get-Prop $profObj 'BclkMhz' $null)
            if ($null -ne $bCand) { $metaBclk = ConvertTo-SafeBclkMhz -Value $bCand }
        }
    }

    if ($null -eq $stateObj -and $null -eq $profObj) {
        throw 'Provide -Profile, -State, or (-Config and -ProfileId) to ConvertTo-UndervoltyTransferCode.'
    }

    $stStatus = if ($null -ne $stateObj) { [string](Get-Prop $stateObj 'status' '') } else { 'COMPLETED' }
    if ($stStatus -like 'ABORTED*') {
        throw "Refusing to encode transfer code for aborted state (status='$stStatus')."
    }

    $hw = if ($null -ne $stateObj) { Get-Prop $stateObj 'hardware' $null } else { $null }
    $pbo = if ($null -ne $stateObj) { Get-Prop $stateObj 'pboEnvelope' $null } else { $null }
    $csObj = if ($null -ne $stateObj) { Get-Prop $stateObj 'curveShaper' $null } else { $null }
    $coresMap = if ($null -ne $stateObj) { Get-Prop $stateObj 'cores' $null } else { $null }

    $cpuNameRaw = if ($null -ne $hw) { [string](Get-Prop $hw 'cpuName' '') } else { '' }
    if ([string]::IsNullOrWhiteSpace($cpuNameRaw) -and $null -ne $profObj) {
        $cpuNameRaw = [string](Get-Prop $profObj 'cpuName' (Get-Prop $profObj 'CpuName' ''))
    }
    if ([string]::IsNullOrWhiteSpace($cpuNameRaw)) { $cpuNameRaw = 'AMD Ryzen AM5' }
    $cleanCpu = ConvertTo-SanitizedTransferString -Text (Convert-NormalizedCpuName $cpuNameRaw) -MaxLength 96

    $cpuidRaw = if ($null -ne $hw) { [string](Get-Prop $hw 'cpuid' '') } else { '' }
    if ([string]::IsNullOrWhiteSpace($cpuidRaw) -and $null -ne $profObj) {
        $cpuidRaw = [string](Get-Prop $profObj 'cpuid' (Get-Prop $profObj 'Cpuid' ''))
    }
    $cleanCpuid = if (-not [string]::IsNullOrWhiteSpace($cpuidRaw)) { Convert-NormalizedCpuid $cpuidRaw } else { '' }

    $safetyBuf = if ($null -ne $stateObj) { [int](Get-Prop $stateObj 'safetyBufferCo' 2) } else { 2 }
    $safetyBuf = [Math]::Max(0, [Math]::Min(15, $safetyBuf))
    $coMax = if ($null -ne $hw) { [int](Get-Prop $hw 'coMax' 5) } else { 5 }

    $coList = [System.Collections.Generic.List[int]]::new()
    $physCores = if ($null -ne $hw) { [int](Get-Prop $hw 'physicalCores' 0) } else { 0 }
    if ($physCores -le 0 -and $null -ne $profObj) {
        $physCores = [int](Get-Prop $profObj 'physicalCores' (Get-Prop $profObj 'PhysicalCores' 0))
    }

    if ($null -ne $coresMap) {
        if ($physCores -le 0) {
            $physCores = if ($coresMap -is [System.Collections.IDictionary]) { $coresMap.Count } else { @($coresMap.PSObject.Properties).Count }
        }
        for ($i = 0; $i -lt $physCores; $i++) {
            $cEntry = Get-Prop $coresMap "$i" $null
            if ($null -eq $cEntry) {
                throw "Missing per-core Curve Optimizer entry for logical core $i."
            }
            $finRec = Get-Prop $cEntry 'finalRecommendedCo' $null
            $comb = Get-Prop $cEntry 'combinedLimit' $null
            $deep = Get-Prop $cEntry 'deepIsolatedLimit' $null
            $disc = Get-Prop $cEntry 'discoveredFinalCo' $null
            $finVal = if ($null -ne $finRec) { [int]$finRec }
                      elseif ($null -ne $disc) { [int]$disc }
                      elseif ($null -ne $comb) { [Math]::Min($coMax, [int]$comb + $safetyBuf) }
                      elseif ($null -ne $deep) { [Math]::Min($coMax, [int]$deep + $safetyBuf) }
                      else { $null }
            if ($null -eq $finVal) {
                throw "Core $i has no verified Curve Optimizer offset."
            }
            $coList.Add([Math]::Max(-50, [Math]::Min(30, $finVal)))
        }
    }
    elseif ($null -ne $profObj) {
        $coSumRaw = [string](Get-Prop $profObj 'coSummary' (Get-Prop $profObj 'CoSummary' ''))
        $byIdx = @{}
        foreach ($tok in ($coSumRaw -split ',')) {
            if ($tok.Trim() -match '^(\d+):(-?\d+)$') {
                $byIdx[[int]$Matches[1]] = [Math]::Max(-50, [Math]::Min(30, [int]$Matches[2]))
            }
        }
        if ($physCores -le 0) { $physCores = $byIdx.Count }
        for ($i = 0; $i -lt $physCores; $i++) {
            if (-not $byIdx.ContainsKey($i)) {
                throw "coSummary is missing logical core $i."
            }
            $coList.Add([int]$byIdx[$i])
        }
    }

    if ($coList.Count -lt 1 -or $coList.Count -gt 64) {
        throw "Invalid core count ($($coList.Count)) for Undervolty transfer code."
    }
    $physCores = $coList.Count

    $bclkResolved = if ($null -ne $metaBclk) {
        ConvertTo-SafeBclkMhz -Value $metaBclk
    } elseif ($null -ne $stateObj) {
        $hwB = if ($null -ne $hw) { Get-Prop $hw 'bclkMhz' $null } else { $null }
        ConvertTo-SafeBclkMhz -Value (Get-Prop $stateObj 'bclkMhz' $hwB)
    } else {
        100.0
    }

    $tpRaw = if ($null -ne $profObj) { [string](Get-Prop $profObj 'tuningProfile' (Get-Prop $profObj 'TuningProfile' '')) } else { '' }
    if ([string]::IsNullOrWhiteSpace($tpRaw) -and $null -ne $stateObj) {
        $tpRaw = [string](Get-Prop $stateObj 'profileName' '')
    }
    if ([string]::IsNullOrWhiteSpace($tpRaw)) { $tpRaw = 'Standard' }
    $cleanTp = ConvertTo-SanitizedTransferString -Text $tpRaw -MaxLength 32

    if ([string]::IsNullOrWhiteSpace($metaName)) {
        $avgNow = [Math]::Round((($coList | Measure-Object -Average).Average), 1)
        $avgFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $avgNow)
        $metaName = "$cleanTp (Avg CO $avgFmt)"
    }
    $cleanName = ConvertTo-SanitizedTransferString -Text $metaName -MaxLength 80
    if ([string]::IsNullOrWhiteSpace($cleanName)) { $cleanName = 'Transferred Tune' }

    if ([string]::IsNullOrWhiteSpace($metaNotes) -and $null -ne $stateObj) {
        $metaNotes = [string](Get-Prop $stateObj 'notes' '')
    }
    $cleanNotes = ConvertTo-SanitizedTransferString -Text $metaNotes -MaxLength 240

    $pmRaw = if ($null -ne $pbo) { [string](Get-Prop $pbo 'selectedName' '') } else { '' }
    if ([string]::IsNullOrWhiteSpace($pmRaw) -and $null -ne $profObj) {
        $pmRaw = [string](Get-Prop $profObj 'pboMode' (Get-Prop $profObj 'PboMode' ''))
    }
    if ([string]::IsNullOrWhiteSpace($pmRaw)) { $pmRaw = 'BIOS_Current' }
    $cleanPm = ConvertTo-SanitizedTransferString -Text $pmRaw -MaxLength 40

    $pptVal = if ($null -ne $pbo) { Get-Prop $pbo 'ppt' $null } else { $null }
    if ($null -eq $pptVal -and $null -ne $profObj) { $pptVal = Get-Prop $profObj 'pboPpt' (Get-Prop $profObj 'PboPpt' $null) }
    $cleanPpt = if ($null -ne $pptVal -and [int]$pptVal -gt 0) { [Math]::Max(20, [Math]::Min(1000, [int]$pptVal)) } else { $null }

    $fmVal = if ($null -ne $pbo) { Get-Prop $pbo 'fmaxMhz' $null } else { $null }
    if ($null -eq $fmVal -and $null -ne $hw) { $fmVal = Get-Prop $hw 'initialFmaxMhz' $null }
    if ($null -eq $fmVal -and $null -ne $profObj) { $fmVal = Get-Prop $profObj 'fmaxMhz' (Get-Prop $profObj 'FmaxMhz' $null) }
    $cleanFm = if ($null -ne $fmVal -and [int]$fmVal -gt 0) { [Math]::Max(1000, [Math]::Min(10000, [int]$fmVal)) } else { $null }

    $csRaw = ''
    if ($null -ne $csObj) {
        $csTuned = [bool](Get-Prop $csObj 'tuned' $false)
        $csSpecCand = [string](Get-Prop $csObj 'spec' '')
        if ($csTuned -or (-not [string]::IsNullOrWhiteSpace($csSpecCand))) {
            $csRaw = $csSpecCand
        }
    }
    if ([string]::IsNullOrWhiteSpace($csRaw) -and $null -ne $profObj) {
        $csRaw = [string](Get-Prop $profObj 'curveShaperSpec' (Get-Prop $profObj 'CurveShaperSpec' ''))
    }
    $cleanCs = ConvertTo-NormalizedCurveShaperSpec -Spec $csRaw

    $hwEnc = Get-Prop $State 'hardware' $null
    $tcEncRaw = Get-Prop $hwEnc 'effectiveMaxTempC' $null
    $payload = [ordered]@{
        v   = 1
        n   = $cleanName
        cpu = $cleanCpu
        id  = $cleanCpuid
        pc  = [int]$physCores
        b   = $bclkResolved
        tp  = $cleanTp
        sb  = [int]$safetyBuf
        pm  = $cleanPm
        ppt = $cleanPpt
        fm  = $cleanFm
        nt  = $cleanNotes
        cs  = $cleanCs
        co  = [int[]]$coList.ToArray()
    }
    if ($null -ne $tcEncRaw -and [double]$tcEncRaw -ge 60.0 -and [double]$tcEncRaw -le 105.0) {
        $payload['tc'] = [int][Math]::Round([double]$tcEncRaw)
    }

    $compactJson = ConvertTo-Json -InputObject $payload -Depth 4 -Compress
    if (Get-Command Assert-TelemetryPayloadHasNoPii -ErrorAction SilentlyContinue) {
        Assert-TelemetryPayloadHasNoPii -JsonText $compactJson
    }

    $utf8Bytes = [System.Text.Encoding]::UTF8.GetBytes($compactJson)
    $ms = [System.IO.MemoryStream]::new()
    try {
        $deflate = [System.IO.Compression.DeflateStream]::new($ms, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        try {
            $deflate.Write($utf8Bytes, 0, $utf8Bytes.Length)
        }
        finally {
            $deflate.Dispose()
        }
        $compressedBytes = $ms.ToArray()
    }
    finally {
        $ms.Dispose()
    }

    $b64Url = [Convert]::ToBase64String($compressedBytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "UV1:$b64Url"
}

function ConvertFrom-UndervoltyTransferCode {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$TransferCode
    )
    if ([string]::IsNullOrWhiteSpace($TransferCode)) {
        throw 'Transfer code cannot be empty.'
    }
    $trimmed = $TransferCode.Trim().Trim('"', "'")
    $compactCode = ($trimmed -replace '\s+', '')
    if ($compactCode.Length -gt 16384) {
        throw 'Transfer code exceeds maximum allowed length.'
    }
    if (-not $compactCode.StartsWith('UV1:', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsupported or invalid offline transfer code prefix (expected 'UV1:...')."
    }

    $b64Url = $compactCode.Substring(4)
    if ([string]::IsNullOrWhiteSpace($b64Url) -or ($b64Url -notmatch '^[A-Za-z0-9\-_]+$')) {
        throw 'Transfer code payload is not valid URL-safe Base64.'
    }

    $b64 = $b64Url.Replace('-', '+').Replace('_', '/')
    $mod = $b64.Length % 4
    if ($mod -eq 2) { $b64 += '==' }
    elseif ($mod -eq 3) { $b64 += '=' }
    elseif ($mod -eq 1) { throw 'Transfer code Base64 payload has invalid length.' }

    $compressedBytes = try {
        [Convert]::FromBase64String($b64)
    }
    catch {
        throw "Failed to decode Base64 transfer code: $($_.Exception.Message)"
    }
    if ($null -eq $compressedBytes -or $compressedBytes.Length -eq 0) {
        throw 'Transfer code compressed payload is empty.'
    }

    $maxExpandedBytes = 65536
    $inMs = [System.IO.MemoryStream]::new($compressedBytes)
    $outMs = [System.IO.MemoryStream]::new()
    try {
        $deflate = [System.IO.Compression.DeflateStream]::new($inMs, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $buf = [byte[]]::new(4096)
            $totalRead = 0
            while ($true) {
                $nRead = $deflate.Read($buf, 0, $buf.Length)
                if ($nRead -le 0) { break }
                $totalRead += $nRead
                if ($totalRead -gt $maxExpandedBytes) {
                    throw 'Transfer code decompressed payload exceeds 64 KB safety cap.'
                }
                $outMs.Write($buf, 0, $nRead)
            }
        }
        finally {
            $deflate.Dispose()
        }
        $jsonText = [System.Text.Encoding]::UTF8.GetString($outMs.ToArray())
    }
    catch {
        if ($_.Exception.Message -like 'Transfer code*') { throw }
        throw "Failed to decompress UV1 transfer code: $($_.Exception.Message)"
    }
    finally {
        $outMs.Dispose()
        $inMs.Dispose()
    }

    $doc = try {
        $jsonText | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Transfer code did not contain valid JSON: $($_.Exception.Message)"
    }
    if ($null -eq $doc -or (-not ($doc -is [System.Collections.IDictionary]))) {
        throw 'Transfer code JSON root must be an object.'
    }

    $ver = [int](Get-Prop $doc 'v' 0)
    if ($ver -ne 1) {
        throw "Unsupported UV1 schema version '$ver' (expected v=1)."
    }

    $rawCo = Get-Prop $doc 'co' $null
    if ($null -eq $rawCo -or ($rawCo -is [string]) -or (-not ($rawCo -is [System.Collections.IEnumerable]))) {
        throw "Transfer code is missing per-core 'co' array."
    }
    $coVals = [System.Collections.Generic.List[int]]::new()
    foreach ($item in $rawCo) {
        if ($null -eq $item) { throw "Transfer code 'co' array contains a null element." }
        $parsedCo = 0
        if (-not [int]::TryParse(([string]$item).Trim(), [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedCo)) {
            throw "Transfer code 'co' array contains non-integer value '$item'."
        }
        $coVals.Add([Math]::Max(-50, [Math]::Min(30, $parsedCo)))
    }
    if ($coVals.Count -lt 1 -or $coVals.Count -gt 64) {
        throw "Transfer code 'co' count ($($coVals.Count)) must be between 1 and 64."
    }

    $declaredPc = [int](Get-Prop $doc 'pc' $coVals.Count)
    if ($declaredPc -gt 0 -and $declaredPc -ne $coVals.Count) {
        throw "Transfer code core count mismatch (pc=$declaredPc vs co.Length=$($coVals.Count))."
    }
    $physCores = $coVals.Count

    $cleanName = ConvertTo-SanitizedTransferString -Text ([string](Get-Prop $doc 'n' '')) -MaxLength 80
    $cleanCpu = ConvertTo-SanitizedTransferString -Text (Convert-NormalizedCpuName ([string](Get-Prop $doc 'cpu' 'AMD Ryzen AM5'))) -MaxLength 96
    if ([string]::IsNullOrWhiteSpace($cleanCpu)) { $cleanCpu = 'AMD Ryzen AM5' }
    $rawId = ([string](Get-Prop $doc 'id' '')).Trim()
    $cleanCpuid = if (-not [string]::IsNullOrWhiteSpace($rawId) -and $rawId -match '^(?:0[xX])?[0-9A-Fa-f]{4,16}$') {
        Convert-NormalizedCpuid $rawId
    } else { '' }
    $cleanBclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $doc 'b' 100.0)
    $cleanTp = ConvertTo-SanitizedTransferString -Text ([string](Get-Prop $doc 'tp' 'Standard')) -MaxLength 32
    if ([string]::IsNullOrWhiteSpace($cleanTp)) { $cleanTp = 'Standard' }
    $cleanSb = [Math]::Max(0, [Math]::Min(15, [int](Get-Prop $doc 'sb' 2)))
    $cleanPm = ConvertTo-SanitizedTransferString -Text ([string](Get-Prop $doc 'pm' 'BIOS_Current')) -MaxLength 40
    if ([string]::IsNullOrWhiteSpace($cleanPm)) { $cleanPm = 'BIOS_Current' }

    $rawPpt = Get-Prop $doc 'ppt' $null
    $cleanPpt = if ($null -ne $rawPpt -and [int]$rawPpt -gt 0) { [Math]::Max(20, [Math]::Min(1000, [int]$rawPpt)) } else { $null }
    $rawFm = Get-Prop $doc 'fm' $null
    $cleanFm = if ($null -ne $rawFm -and [int]$rawFm -gt 0) { [Math]::Max(1000, [Math]::Min(10000, [int]$rawFm)) } else { $null }
    $cleanNotes = ConvertTo-SanitizedTransferString -Text ([string](Get-Prop $doc 'nt' '')) -MaxLength 240
    $cleanCs = ConvertTo-NormalizedCurveShaperSpec -Spec ([string](Get-Prop $doc 'cs' ''))

    if ([string]::IsNullOrWhiteSpace($cleanName)) {
        $avgDec = [Math]::Round((($coVals | Measure-Object -Average).Average), 1)
        $avgDecFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $avgDec)
        $cleanName = "Transferred: $cleanTp (Avg CO $avgDecFmt)"
    }

    $isX3d = ($cleanCpu -imatch 'X3D')
    $isZen5 = (-not [string]::IsNullOrWhiteSpace($cleanCs)) -or ($cleanCpuid -imatch '^0x00B[0-9A-F]') -or ($cleanCpu -imatch '\b9\d{3}')
    $archGen = if ($isZen5) { 'Zen5' } else { 'Zen4' }
    $ccds = if ($physCores -gt 8) { 2 } else { 1 }
    $coresPerCcd = if ($ccds -gt 1) { [int][Math]::Ceiling($physCores / 2.0) } else { $physCores }
    $isUsbOrigin = ($cleanNotes -imatch 'Undervolty USB') -or ($cleanName -imatch '\bUSB\b')
    $rawTc = Get-Prop $doc 'tc' $null
    $effMaxTemp = if ($null -ne $rawTc -and [double]$rawTc -ge 60.0 -and [double]$rawTc -le 105.0) {
        [double][int][Math]::Round([double]$rawTc)
    } elseif ($isUsbOrigin) {
        if ($isX3d -and $archGen -ne 'Zen5') { 89.0 } else { 95.0 }
    } elseif ($isX3d) {
        if ($archGen -eq 'Zen5') { 90.0 } else { 87.0 }
    } else {
        92.0
    }

    $maxCoSeen = [int](($coVals | Measure-Object -Maximum).Maximum)
    $coMaxState = if ($cleanBclk -gt 100.5 -or $maxCoSeen -gt 5) { [Math]::Min(30, [Math]::Max(15, $maxCoSeen)) } else { 5 }

    $coresDict = [ordered]@{}
    for ($i = 0; $i -lt $physCores; $i++) {
        $ccdIdx = if ($ccds -gt 1 -and $i -ge $coresPerCcd) { 1 } else { 0 }
        $slotInCcd = if ($ccdIdx -eq 0) { $i } else { $i - $coresPerCcd }
        # Physical core slot is per-CCD (0..7 on CCD 0 and 0..7 on CCD 1), matching SmuCtl.exe & undervolty_smu.ko!
        $physSlot = $slotInCcd
        $finCoVal = [int]$coVals[$i]
        $combVal = [Math]::Max(-50, $finCoVal - $cleanSb)
        $coresDict["$i"] = [ordered]@{
            logicalCore        = $i
            physicalSlot       = $physSlot
            ccd                = $ccdIdx
            ccx                = $ccdIdx
            cppcPerfRank       = 0
            roughLimit         = $combVal
            perfKnee           = $combVal
            deepIsolatedLimit  = $combVal
            combinedLimit      = $combVal
            discoveredFinalCo  = $finCoVal
            userAdjustCo       = 0
            finalRecommendedCo = $finCoVal
            hardCrashes        = 0
            softErrors         = 0
            perfCurve          = @()
            failedOffsets      = @()
        }
    }

    $csMedVal = 0
    $csHighVal = 0
    $csMaxVal = 0
    $hwTiers = [System.Collections.Generic.List[object]]::new()
    if (-not [string]::IsNullOrWhiteSpace($cleanCs)) {
        foreach ($seg in ($cleanCs -split ';')) {
            if ($seg -imatch '^(min|low|med|high|max):(-?\d+),(-?\d+),(-?\d+)$') {
                $tName = $Matches[1].Substring(0, 1).ToUpperInvariant() + $Matches[1].Substring(1).ToLowerInvariant()
                $tLo = [int]$Matches[2]; $tMd = [int]$Matches[3]; $tHi = [int]$Matches[4]
                if ($tName -eq 'Med') { $csMedVal = $tHi }
                elseif ($tName -eq 'High') { $csHighVal = $tHi }
                elseif ($tName -eq 'Max') { $csMaxVal = $tHi }
                $hwTiers.Add([ordered]@{ tier = $tName; low = $tLo; med = $tMd; high = $tHi })
            }
        }
    }
    $hasCs = (-not [string]::IsNullOrWhiteSpace($cleanCs))
    $truePeakFmax = if ($null -ne $cleanFm -and $cleanFm -gt 0) {
        [int][Math]::Round($cleanFm * ($cleanBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
    } else { 0 }

    $nowIso = [DateTime]::UtcNow.ToString('O')
    $stateHt = [ordered]@{
        schemaVersion            = 2
        status                   = 'COMPLETED'
        simulated                = $false
        currentPhase             = 'Phase7_FinalBenchmarkAndReport'
        profileName              = $cleanTp
        safetyBufferCo           = $cleanSb
        userSafetyAddCo          = 0
        bclkMhz                  = $cleanBclk
        notes                    = $cleanNotes
        startedUtc               = $nowIso
        completedUtc             = $nowIso
        updatedUtc               = $nowIso
        importedFromTransferCode = $true
        hardware                 = [ordered]@{
            cpuName             = $cleanCpu
            cpuid               = $cleanCpuid
            physicalCores       = $physCores
            logicalThreads      = $physCores * 2
            threadsPerCore      = 2
            ccds                = $ccds
            isX3d               = $isX3d
            archGeneration      = $archGen
            bclkMhz             = $cleanBclk
            initialFmaxMhz      = if ($null -ne $cleanFm) { [int]$cleanFm } else { 0 }
            truePeakFmaxMhz     = $truePeakFmax
            recommendedMaxTempC = $effMaxTemp
            effectiveMaxTempC   = $effMaxTemp
            coMin               = -50
            coMax               = $coMaxState
            curveShaper         = [ordered]@{
                supported  = ($archGen -eq 'Zen5')
                hasNonZero = $hasCs
                tiers      = $hwTiers.ToArray()
            }
        }
        pboEnvelope              = [ordered]@{
            selectedName = $cleanPm
            ppt          = $cleanPpt
            tdc          = $null
            edc          = $null
            fmaxMhz      = $cleanFm
            scalar       = 1
        }
        curveShaper              = [ordered]@{
            supported     = ($archGen -eq 'Zen5')
            probeVerified = $hasCs
            done          = $true
            tuned         = $hasCs
            skippedReason = if ($hasCs) { '' } elseif ($archGen -ne 'Zen5') { "Not Zen 5 ($archGen)" } else { '' }
            spec          = $cleanCs
            medFreqRaw    = $csMedVal
            medFreqFinal  = $csMedVal
            highFreqRaw   = $csHighVal
            highFreqFinal = $csHighVal
            maxFreqRaw    = $csMaxVal
            maxFreqFinal  = $csMaxVal
            medBandDone   = $true
            highBandDone  = $true
            maxBandDone   = $true
        }
        cores                    = $coresDict
        baseline                 = $null
        finalBench               = $null
        soak                     = [ordered]@{
            cleanSecondsElapsed = 0.0
            adjustments         = 0
            done                = $true
        }
        progress                 = [ordered]@{
            phaseIndex            = 8
            totalPhases           = 8
            percentComplete       = 100.0
            estimatedRemainingMin = 0.0
            activeStageLabel      = 'Imported from Offline Transfer Code'
        }
        crashHistory             = @()
    }

    return [PSCustomObject]@{
        Version          = 1
        Name             = $cleanName
        CpuName          = $cleanCpu
        Cpuid            = $cleanCpuid
        PhysicalCores    = $physCores
        BclkMhz          = $cleanBclk
        TuningProfile    = $cleanTp
        SafetyBufferCo   = $cleanSb
        PboMode          = $cleanPm
        PboPpt           = $cleanPpt
        FmaxMhz          = $cleanFm
        Notes            = $cleanNotes
        CurveShaperSpec  = $cleanCs
        CoOffsets        = [int[]]$coVals.ToArray()
        State            = $stateHt
    }
}

function Import-UndervoltyTransferCode {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyString()][string]$TransferCode,
        [string]$Name = '',
        [string]$Notes = '',
        [Nullable[double]]$BclkMhz = $null,
        [switch]$SyncCloud,
        [string]$SlugOverride = '',
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = ''
    )
    $decoded = ConvertFrom-UndervoltyTransferCode -TransferCode $TransferCode
    $finalName = if (-not [string]::IsNullOrWhiteSpace($Name)) {
        ConvertTo-SanitizedTransferString -Text $Name -MaxLength 80
    } else {
        $decoded.Name
    }
    $finalNotes = if (-not [string]::IsNullOrWhiteSpace($Notes)) {
        ConvertTo-SanitizedTransferString -Text $Notes -MaxLength 500
    } else {
        $decoded.Notes
    }
    $finalBclk = if ($null -ne $BclkMhz) {
        ConvertTo-SafeBclkMhz -Value $BclkMhz
    } else {
        $decoded.BclkMhz
    }

    return (Save-NamedProfile -Config $Config -State $decoded.State -Name $finalName -Notes $finalNotes `
        -BclkMhz $finalBclk -SyncCloud:$SyncCloud -SlugOverride $SlugOverride `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride)
}

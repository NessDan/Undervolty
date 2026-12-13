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
        lotteryTier       = $metrics.lotteryTier
        lotteryPercentile = $metrics.lotteryPercentile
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

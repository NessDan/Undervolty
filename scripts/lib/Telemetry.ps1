#Requires -Version 7.0
Set-StrictMode -Version Latest

function ConvertTo-OrderedHashtableRecursive {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $ht = [ordered]@{}
        foreach ($k in $InputObject.Keys) {
            $ht["$k"] = ConvertTo-OrderedHashtableRecursive -InputObject $InputObject[$k]
        }
        return $ht
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $ht = [ordered]@{}
        foreach ($p in $InputObject.PSObject.Properties) {
            $ht[$p.Name] = ConvertTo-OrderedHashtableRecursive -InputObject $p.Value
        }
        return $ht
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $InputObject) {
            $list.Add((ConvertTo-OrderedHashtableRecursive -InputObject $item))
        }
        return ,$list.ToArray()
    }
    return $InputObject
}

function Get-TelemetryConsent {
    param([Parameter(Mandatory)]$Config)
    $path = $Config.Paths.TelemetryConsentFile
    if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -Path $path)) {
        try {
            $raw = Get-Content -Path $path -Raw -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                return [PSCustomObject]@{
                    HasDecision = $true
                    OptedIn     = [bool](Get-Prop $obj 'optedIn' $false)
                    DecidedUtc  = [string](Get-Prop $obj 'decidedUtc' '')
                    Source      = [string](Get-Prop $obj 'source' '')
                }
            }
        } catch {}
    }
    return [PSCustomObject]@{
        HasDecision = $false
        OptedIn     = $false
        DecidedUtc  = ''
        Source      = ''
    }
}

function Set-TelemetryConsent {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][bool]$OptedIn,
        [string]$Source = 'CLI'
    )
    $path = $Config.Paths.TelemetryConsentFile
    $data = [ordered]@{
        optedIn    = $OptedIn
        decidedUtc = [DateTime]::UtcNow.ToString('O')
        source     = $Source
    }
    Save-JsonAtomic -Path $path -Data $data
    return [PSCustomObject]@{
        HasDecision = $true
        OptedIn     = $OptedIn
        DecidedUtc  = $data.decidedUtc
        Source      = $Source
    }
}

function Get-LocalMachineGuidRaw {
    try {
        $val = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -ErrorAction Stop).MachineGuid
        if (-not [string]::IsNullOrWhiteSpace([string]$val)) {
            return ([string]$val).Trim()
        }
    } catch {}
    return ''
}

function Get-AnonymousChipHash {
    param([Parameter(Mandatory)]$State)
    $hw = Get-Prop $State 'hardware' $null
    $cpuid = [string](Get-Prop $hw 'cpuid' 'UNKNOWN_CPUID')
    $cpuName = [string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')
    $isSim = [bool](Get-Prop $State 'simulated' $false)
    $guid = if ($isSim) { 'SIMULATED-MACHINE-GUID' } else { Get-LocalMachineGuidRaw }
    if ([string]::IsNullOrWhiteSpace($guid)) { $guid = 'AM5-LOCAL-FALLBACK' }

    $material = "Undervolty-SiliconLottery-v1|$guid|$cpuid|$cpuName"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($material)
        $digest = $sha.ComputeHash($bytes)
        $hex = ([System.BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
        return $hex.Substring(0, 32)
    }
    finally {
        $sha.Dispose()
    }
}

function Get-AnonymousRamSummary {
    param([bool]$IsSimulated = $false)
    if ($IsSimulated) {
        return [ordered]@{ ramGb = $null; ramDimms = $null; ramMts = $null }
    }
    try {
        $dimms = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction Stop)
        if ($dimms.Count -eq 0) {
            return [ordered]@{ ramGb = $null; ramDimms = $null; ramMts = $null }
        }
        $totalBytes = 0L
        $speeds = [System.Collections.Generic.List[int]]::new()
        foreach ($d in $dimms) {
            $cap = [long](Get-Prop $d 'Capacity' 0)
            if ($cap -gt 0) { $totalBytes += $cap }
            $spd = [int](Get-Prop $d 'ConfiguredClockSpeed' (Get-Prop $d 'Speed' 0))
            if ($spd -gt 0) { $speeds.Add($spd) }
        }
        $gb = if ($totalBytes -gt 0) { [int][Math]::Round($totalBytes / 1GB) } else { $null }
        $mts = if ($speeds.Count -gt 0) { [int]($speeds | Measure-Object -Maximum).Maximum } else { $null }
        return [ordered]@{
            ramGb    = $gb
            ramDimms = $dimms.Count
            ramMts   = $mts
        }
    }
    catch {
        return [ordered]@{ ramGb = $null; ramDimms = $null; ramMts = $null }
    }
}

function Get-PhaseTemperatureSummary {
    param(
        [Parameter(Mandatory)]$Config,
        $State = $null,
        [string]$SinceUtc = ''
    )
    $csvPath = $Config.Paths.TelemetryCsv
    $result = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($csvPath) -or (-not (Test-Path -Path $csvPath))) {
        return $result
    }
    $cutoffUtc = [DateTime]::MinValue
    $sinceVal = if (-not [string]::IsNullOrWhiteSpace($SinceUtc)) {
        $SinceUtc
    } elseif ($null -ne $State) {
        Get-Prop $State 'attemptStartedUtc' (Get-Prop $State 'startedUtc' $null)
    } else { $null }
    if ($null -ne $sinceVal) {
        $cutoffUtc = ConvertFrom-UtcTimestamp -Value $sinceVal
    }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($csvPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $rawText = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        if ([string]::IsNullOrWhiteSpace($rawText)) { return $result }

        $rows = @($rawText | ConvertFrom-Csv)
        $acc = @{}
        foreach ($r in $rows) {
            if ($cutoffUtc -gt [DateTime]::MinValue) {
                $rowTsVal = Get-Prop $r 'TimestampUtc' $null
                if ($null -ne $rowTsVal) {
                    $rowDt = ConvertFrom-UtcTimestamp -Value $rowTsVal
                    if ($rowDt -gt [DateTime]::MinValue -and $rowDt -lt $cutoffUtc) { continue }
                }
            }
            $ph = [string](Get-Prop $r 'Phase' '')
            if ([string]::IsNullOrWhiteSpace($ph)) { continue }
            $t = 0.0
            if (-not [double]::TryParse([string](Get-Prop $r 'TctlC' ''), [System.Globalization.CultureInfo]::InvariantCulture, [ref]$t)) { continue }
            if ($t -le 0.0 -or $t -gt 130.0) { continue }
            $eff = 0.0
            [void][double]::TryParse([string](Get-Prop $r 'EffectiveMhz' ''), [System.Globalization.CultureInfo]::InvariantCulture, [ref]$eff)

            if (-not $acc.ContainsKey($ph)) {
                $acc[$ph] = @{ sumT = 0.0; peakT = 0.0; sumEff = 0.0; effCnt = 0; cnt = 0 }
            }
            $b = $acc[$ph]
            $b.sumT += $t
            if ($t -gt $b.peakT) { $b.peakT = $t }
            if ($eff -gt 0.0) { $b.sumEff += $eff; $b.effCnt++ }
            $b.cnt++
        }

        $orderedPhases = @(
            'Phase0_Baseline', 'Phase1_PboEnvelope', 'Phase2_BinarySearch', 'Phase3_ClockStretchMap',
            'Phase4_DeepIsolated', 'Phase5_CombinedValidation', 'Phase6_LongSoak', 'Phase7_FinalBenchmarkAndReport'
        )
        foreach ($ph in $orderedPhases) {
            if ($acc.ContainsKey($ph) -and $acc[$ph].cnt -gt 0) {
                $b = $acc[$ph]
                $result[$ph] = [ordered]@{
                    avgTempC  = [Math]::Round($b.sumT / $b.cnt, 1)
                    peakTempC = [Math]::Round($b.peakT, 1)
                    avgEffMhz = if ($b.effCnt -gt 0) { [Math]::Round($b.sumEff / $b.effCnt, 0) } else { $null }
                    samples   = [int]$b.cnt
                }
            }
        }
    } catch {}
    return $result
}

function Resolve-WorkloadCategory {
    param([string]$Reason = '', [string]$Phase = '')
    $r = if ($null -ne $Reason) { $Reason } else { '' }
    if ($r -imatch 'Kagari') { return 'yCruncher_Kagari' }
    if ($r -imatch 'Kizuna|y-cruncher|yCruncher') { return 'yCruncher_Kizuna' }
    if ($r -imatch 'SSE_Huge|Prime95-SSE|SSE') { return 'Prime95_SSE' }
    if ($r -imatch 'AVX2_Small|Prime95-AVX2') { return 'Prime95_AVX2' }
    if ($r -imatch 'Blend|Prime95') { return 'Prime95_Blend' }
    if ($r -imatch 'Pulse|C-State|CState') { return 'CState_Pulse' }
    if ($r -imatch 'cool-down|idle') { return 'Soak_Idle' }
    if ($r -imatch 'stretch') { return 'ClockStretch' }
    if ($Phase -eq 'Phase0_Baseline' -or $r -imatch 'RAM|EXPO|Baseline') { return 'Baseline_RAM' }
    return 'Other'
}

function Assert-TelemetryPayloadHasNoPii {
    param([Parameter(Mandatory)][string]$JsonText)

    $forbidden = [System.Collections.Generic.List[string]]::new()
    foreach ($val in @($env:USERNAME, $env:COMPUTERNAME, $env:USERPROFILE)) {
        if (-not [string]::IsNullOrWhiteSpace($val) -and $val.Length -ge 3) {
            $forbidden.Add($val)
        }
    }
    $rawGuid = Get-LocalMachineGuidRaw
    if (-not [string]::IsNullOrWhiteSpace($rawGuid) -and $rawGuid.Length -ge 8) {
        $forbidden.Add($rawGuid)
    }

    foreach ($needle in $forbidden) {
        if ($JsonText.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            throw "Telemetry PII safety guard blocked payload because it contained a local machine/user identifier."
        }
    }
    if ($JsonText -imatch '[A-Z]:\\\\Users\\\\|/Users/|/home/') {
        throw "Telemetry PII safety guard blocked payload because it contained a local filesystem path."
    }
}

function Build-AnonymousTelemetryPayload {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State
    )

    $hw = Get-Prop $State 'hardware' $null
    $isSim = [bool](Get-Prop $State 'simulated' $false)
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $Config.Safety 'coMax' 5))
    $buf = [int](Get-Prop $State 'safetyBufferCo' (Get-Prop $Config.Safety 'safetyBufferCo' 1))
    $coresMap = Get-Prop $State 'cores' $null

    $coreList = [System.Collections.Generic.List[object]]::new()
    $finalVals = [System.Collections.Generic.List[int]]::new()
    $ccd0Vals = [System.Collections.Generic.List[int]]::new()
    $ccd1Vals = [System.Collections.Generic.List[int]]::new()
    $bestCppcRank = -1
    $bestCppcCo = $null
    $worstCppcRank = [int]::MaxValue
    $worstCppcCo = $null
    $stretchCapped = 0
    $maxStretchGap = 0
    $hardCrashTotal = 0
    $softErrorTotal = 0

    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { continue }
        $ccd = [int](Get-Prop $cs 'ccd' 0)
        $cppc = [int](Get-Prop $cs 'cppcPerfRank' 0)
        $rough = Get-Prop $cs 'roughLimit' $null
        $knee = Get-Prop $cs 'perfKnee' $null
        $deep = Get-Prop $cs 'deepIsolatedLimit' $null
        $comb = Get-Prop $cs 'combinedLimit' $null
        $finRec = Get-Prop $cs 'finalRecommendedCo' $null
        $prevFin = Get-Prop $cs 'previousProfileFinalCo' $null
        $hc = [int](Get-Prop $cs 'hardCrashes' 0)
        $se = [int](Get-Prop $cs 'softErrors' 0)
        $hardCrashTotal += $hc
        $softErrorTotal += $se

        $finCo = if ($null -ne $finRec) { [int]$finRec }
                 elseif ($null -ne $comb) { [Math]::Min($coMax, [int]$comb + $buf) }
                 elseif ($null -ne $deep) { [Math]::Min($coMax, [int]$deep + $buf) }
                 elseif ($null -ne $knee) { [int]$knee }
                 elseif ($null -ne $rough) { [int]$rough }
                 else { 0 }

        $finalVals.Add($finCo)
        if ($ccd -eq 0) { $ccd0Vals.Add($finCo) }
        elseif ($ccd -eq 1) { $ccd1Vals.Add($finCo) }

        if ($cppc -gt 0) {
            if ($cppc -gt $bestCppcRank) { $bestCppcRank = $cppc; $bestCppcCo = $finCo }
            if ($cppc -lt $worstCppcRank) { $worstCppcRank = $cppc; $worstCppcCo = $finCo }
        }

        if ($null -ne $rough -and $null -ne $knee -and ([int]$knee -gt [int]$rough)) {
            $stretchCapped++
            $gap = [int]$knee - [int]$rough
            if ($gap -gt $maxStretchGap) { $maxStretchGap = $gap }
        }

        $coreList.Add([ordered]@{
            logicalCore       = $i
            ccd               = $ccd
            cppcPerfRank      = $cppc
            roughLimit        = if ($null -ne $rough) { [int]$rough } else { $null }
            perfKnee          = if ($null -ne $knee) { [int]$knee } else { $null }
            deepIsolatedLimit = if ($null -ne $deep) { [int]$deep } else { $null }
            combinedLimit     = if ($null -ne $comb) { [int]$comb } else { $null }
            finalCo           = $finCo
            prevFinalCo       = if ($null -ne $prevFin) { [int]$prevFin } else { $null }
            hardCrashes       = $hc
            softErrors        = $se
        })
    }

    $avgFinalCo = if ($finalVals.Count -gt 0) { [Math]::Round(($finalVals | Measure-Object -Average).Average, 2) } else { 0.0 }
    $minFinalCo = if ($finalVals.Count -gt 0) { [int]($finalVals | Measure-Object -Minimum).Minimum } else { $null }
    $maxFinalCo = if ($finalVals.Count -gt 0) { [int]($finalVals | Measure-Object -Maximum).Maximum } else { $null }
    $coSpread   = if ($null -ne $minFinalCo -and $null -ne $maxFinalCo) { [int]($maxFinalCo - $minFinalCo) } else { $null }
    $ccd0AvgCo  = if ($ccd0Vals.Count -gt 0) { [Math]::Round(($ccd0Vals | Measure-Object -Average).Average, 2) } else { $null }
    $ccd1AvgCo  = if ($ccd1Vals.Count -gt 0) { [Math]::Round(($ccd1Vals | Measure-Object -Average).Average, 2) } else { $null }

    # Benchmarks & thermal delta
    $getNestedNum = {
        param($obj, [string]$k1, [string]$k2)
        $a = Get-Prop $obj $k1 $null
        if ($null -eq $a) { return $null }
        $b = Get-Prop $a $k2 $null
        if ($null -eq $b) { return $null }
        $d = [double]$b
        if ($d -le 0) { return $null }
        return [Math]::Round($d, 3)
    }

    $base = Get-Prop $State 'baseline' $null
    $fin  = Get-Prop $State 'finalBench' $null
    $baseAc = & $getNestedNum $base 'allCoreBench' 'totalScoreOpsPerSec'
    $finAc  = & $getNestedNum $fin  'allCoreBench' 'totalScoreOpsPerSec'
    $acGain = if ($null -ne $baseAc -and $null -ne $finAc -and $baseAc -gt 0) { [Math]::Round((($finAc - $baseAc) / $baseAc) * 100.0, 2) } else { $null }

    $baseYc = & $getNestedNum $base 'ycruncherMulti' 'computeTimeSec'
    $finYc  = & $getNestedNum $fin  'ycruncherMulti' 'computeTimeSec'
    $ycGain = if ($null -ne $baseYc -and $null -ne $finYc -and $baseYc -gt 0) { [Math]::Round((($baseYc - $finYc) / $baseYc) * 100.0, 2) } else { $null }

    $baseCb = & $getNestedNum $base 'cinebenchMulti' 'avgScore'
    $finCb  = & $getNestedNum $fin  'cinebenchMulti' 'avgScore'
    $cbGain = if ($null -ne $baseCb -and $null -ne $finCb -and $baseCb -gt 0) { [Math]::Round((($finCb - $baseCb) / $baseCb) * 100.0, 2) } else { $null }

    $baseTemp = & $getNestedNum $base 'ycruncherMulti' 'peakTempC'
    if ($null -eq $baseTemp) { $baseTemp = & $getNestedNum $base 'allCoreBench' 'peakTempC' }
    $finTemp  = & $getNestedNum $fin 'ycruncherMulti' 'peakTempC'
    if ($null -eq $finTemp) { $finTemp = & $getNestedNum $fin 'allCoreBench' 'peakTempC' }
    $tempDelta = if ($null -ne $baseTemp -and $null -ne $finTemp) { [Math]::Round($finTemp - $baseTemp, 2) } else { $null }

    # Run duration
    $runDurationMin = $null
    $startVal = Get-Prop $State 'startedUtc' $null
    $endVal = Get-Prop $State 'completedUtc' (Get-Prop $State 'updatedUtc' $null)
    $dtStart = ConvertFrom-UtcTimestamp -Value $startVal
    $dtEnd = ConvertFrom-UtcTimestamp -Value $endVal
    if ($dtStart -gt [DateTime]::MinValue -and $dtEnd -gt [DateTime]::MinValue) {
        $mins = ($dtEnd - $dtStart).TotalMinutes
        if ($mins -ge 0 -and $mins -le 50000) { $runDurationMin = [Math]::Round($mins, 1) }
    }

    # Categorize failures cleanly (zero raw message strings!)
    $failCounts = @{}
    foreach ($c in @(Get-Prop $State 'crashHistory' @())) {
        $ph = [string](Get-Prop $c 'phase' 'Unknown')
        $tp = [string](Get-Prop $c 'type' 'OTHER')
        $rs = [string](Get-Prop $c 'reason' '')
        $cat = Resolve-WorkloadCategory -Reason $rs -Phase $ph
        $key = "$ph|$cat|$tp"
        if (-not $failCounts.ContainsKey($key)) {
            $failCounts[$key] = [ordered]@{
                phase            = $ph
                workloadCategory = $cat
                errorType        = $tp
                count            = 0
            }
        }
        $failCounts[$key]['count'] = [int]$failCounts[$key]['count'] + 1
    }
    $failureBreakdown = @($failCounts.Values)

    $ram = Get-AnonymousRamSummary -IsSimulated $isSim
    $pbo = Get-Prop $State 'pboEnvelope' $null
    $soakObj = Get-Prop $State 'soak' $null
    $soakHrs = [Math]::Round(([double](Get-Prop $soakObj 'cleanSecondsElapsed' 0.0)) / 3600.0, 2)
    $statusStr = [string](Get-Prop $State 'status' 'COMPLETED')
    $ramGatePassed = ($statusStr -ne 'ABORTED_BASELINE_UNSTABLE')

    $payload = [ordered]@{
        chipHash            = Get-AnonymousChipHash -State $State
        profileName         = [string](Get-Prop $State 'profileName' $Config.ProfileName)
        upgradedFrom        = Get-Prop $State 'upgradedFromProfile' $null
        appVersion          = '2.1.0'
        status              = $statusStr
        simulated           = $isSim
        cpuName             = ([string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')).Trim()
        archGen             = [string](Get-Prop $hw 'archGeneration' '')
        codeName            = [string](Get-Prop $hw 'codeName' '')
        cpuid               = [string](Get-Prop $hw 'cpuid' '')
        smuVersion          = [string](Get-Prop $hw 'smuVersion' '')
        isX3d               = [bool](Get-Prop $hw 'isX3d' $false)
        physicalCores       = $physCores
        logicalThreads      = [int](Get-Prop $hw 'logicalThreads' ($physCores * 2))
        ccds                = [int](Get-Prop $hw 'ccds' 1)
        mbVendor            = ([string](Get-Prop $hw 'mbVendor' '')).Trim()
        mbName              = ([string](Get-Prop $hw 'mbName' '')).Trim()
        biosVersion         = ([string](Get-Prop $hw 'biosVersion' '')).Trim()
        agesaVersion        = ([string](Get-Prop $hw 'agesaVersion' '')).Trim()
        ramGb               = $ram.ramGb
        ramDimms            = $ram.ramDimms
        ramMts              = $ram.ramMts
        phase0RamGatePassed = $ramGatePassed
        pboSelectedName     = if ($null -ne $pbo) { [string](Get-Prop $pbo 'selectedName' '') } else { $null }
        pboPpt              = if ($null -ne $pbo) { Get-Prop $pbo 'ppt' $null } else { $null }
        pboTdc              = if ($null -ne $pbo) { Get-Prop $pbo 'tdc' $null } else { $null }
        pboEdc              = if ($null -ne $pbo) { Get-Prop $pbo 'edc' $null } else { $null }
        pboFmaxMhz          = if ($null -ne $pbo) { Get-Prop $pbo 'fmaxMhz' $null } else { $null }
        safetyBufferCo      = $buf
        avgFinalCo          = $avgFinalCo
        minFinalCo          = $minFinalCo
        maxFinalCo          = $maxFinalCo
        coSpread            = $coSpread
        ccd0AvgCo           = $ccd0AvgCo
        ccd1AvgCo           = $ccd1AvgCo
        bestCppcCoreCo      = $bestCppcCo
        worstCppcCoreCo     = $worstCppcCo
        stretchKneesCapped  = $stretchCapped
        maxStretchGap       = $maxStretchGap
        hardCrashes         = $hardCrashTotal
        softErrors          = $softErrorTotal
        soakHours           = $soakHrs
        runDurationMin      = $runDurationMin
        baseAllCoreOps      = $baseAc
        finalAllCoreOps     = $finAc
        allCoreGainPct      = $acGain
        baseYcMultiSec      = $baseYc
        finalYcMultiSec     = $finYc
        ycGainPct           = $ycGain
        baseCbMulti         = $baseCb
        finalCbMulti        = $finCb
        cbGainPct           = $cbGain
        basePeakTempC       = $baseTemp
        finalPeakTempC      = $finTemp
        tempDeltaC          = $tempDelta
        phaseTemps          = Get-PhaseTemperatureSummary -Config $Config -State $State
        cores               = $coreList.ToArray()
        failureBreakdown    = $failureBreakdown
    }

    $jsonAudit = $payload | ConvertTo-Json -Depth 8 -Compress
    Assert-TelemetryPayloadHasNoPii -JsonText $jsonAudit
    return $payload
}

function Invoke-TelemetryHttpPost {
    param(
        [Parameter(Mandatory)][string]$EndpointUrl,
        [Parameter(Mandatory)][string]$JsonBody,
        [int]$TimeoutSec = 10
    )
    try {
        return Invoke-RestMethod -Uri $EndpointUrl -Method Post -ContentType 'application/json; charset=utf-8' -Body $JsonBody -TimeoutSec $TimeoutSec -ErrorAction Stop
    }
    catch {
        $errMsg = $_.Exception.Message
        # In developer/CI proxy sandboxes that configure NODE_EXTRA_CA_CERTS for custom proxy CAs (not in Windows store),
        # retry cleanly via Node's native fetch with NODE_USE_ENV_PROXY=1 (full TLS verification, zero cert bypass!).
        if (-not [string]::IsNullOrWhiteSpace($env:NODE_EXTRA_CA_CERTS) -and ($errMsg -match 'PartialChain|certificate|SSL') -and (Get-Command node -ErrorAction SilentlyContinue)) {
            $tmpPayload = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-telem-$PID.json"
            try {
                Set-Content -Path $tmpPayload -Value $JsonBody -Encoding utf8NoBOM
                $prevUseProxy = $env:NODE_USE_ENV_PROXY
                $env:NODE_USE_ENV_PROXY = '1'
                try {
                    $nodeCode = 'const fs=require("node:fs"); const body=fs.readFileSync(process.argv[2],"utf8"); fetch(process.argv[1],{method:"POST",headers:{"Content-Type":"application/json"},body}).then(async r=>{const t=await r.text(); if(!r.ok) throw new Error("HTTP "+r.status+": "+t); process.stdout.write(t);}).catch(e=>{console.error(e.message); process.exit(1);});'
                    $nodeOut = (& node -e $nodeCode $EndpointUrl $tmpPayload 2>&1 | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw "Telemetry POST failed: $nodeOut" }
                    return ($nodeOut | ConvertFrom-Json)
                }
                finally {
                    if ($null -eq $prevUseProxy) { Remove-Item Env:NODE_USE_ENV_PROXY -ErrorAction SilentlyContinue }
                    else { $env:NODE_USE_ENV_PROXY = $prevUseProxy }
                }
            }
            finally {
                Remove-Item -Path $tmpPayload -Force -ErrorAction SilentlyContinue
            }
        }
        throw
    }
}

function Send-UndervoltyTelemetry {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [switch]$DryRun
    )
    $consent = Get-TelemetryConsent -Config $Config
    if (-not $consent.OptedIn) {
        return [PSCustomObject]@{
            Ok             = $false
            Sent           = $false
            Reason         = 'OptedOut'
            SiliconLottery = $null
        }
    }

    if ([bool](Get-Prop $State 'simulated' $false) -and (-not $DryRun)) {
        return [PSCustomObject]@{
            Ok             = $false
            Sent           = $false
            Reason         = 'SimulatedRun'
            SiliconLottery = $null
        }
    }

    $endpoint = [string](Get-Prop $Config.Telemetry 'endpointUrl' '')
    if ([string]::IsNullOrWhiteSpace($endpoint)) {
        return [PSCustomObject]@{
            Ok             = $false
            Sent           = $false
            Reason         = 'MissingEndpoint'
            SiliconLottery = $null
        }
    }
    if ($DryRun) {
        $sep = if ($endpoint.Contains('?')) { '&' } else { '?' }
        $endpoint = "${endpoint}${sep}dryRun=1"
    }

    $payload = Build-AnonymousTelemetryPayload -Config $Config -State $State
    $jsonBody = $payload | ConvertTo-Json -Depth 8 -Compress

    # Always write exact outgoing payload locally for 100% transparency
    if (-not [string]::IsNullOrWhiteSpace($Config.Paths.TelemetryLastPayloadFile)) {
        try {
            Save-JsonAtomic -Path $Config.Paths.TelemetryLastPayloadFile -Data $payload
        } catch {}
    }

    $timeout = [int](Get-Prop $Config.Telemetry 'timeoutSec' 10)
    $resp = Invoke-TelemetryHttpPost -EndpointUrl $endpoint -JsonBody $jsonBody -TimeoutSec $timeout
    if ($null -eq $resp -or (-not [bool](Get-Prop $resp 'ok' $false))) {
        return [PSCustomObject]@{
            Ok             = $false
            Sent           = $true
            Reason         = [string](Get-Prop $resp 'error' 'Telemetry API returned an error.')
            SiliconLottery = $null
        }
    }

    $slObj = Get-Prop $resp 'siliconLottery' $null
    $slHt = if ($null -ne $slObj) { ConvertTo-OrderedHashtableRecursive -InputObject $slObj } else { $null }
    if ($null -ne $slHt -and (-not $DryRun)) {
        $slHt['computedUtc'] = [DateTime]::UtcNow.ToString('O')
        if ($State -is [System.Collections.IDictionary]) {
            $State['siliconLottery'] = $slHt
            $State['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
        }
        else {
            $State | Add-Member -NotePropertyName 'siliconLottery' -NotePropertyValue $slHt -Force
            $State | Add-Member -NotePropertyName 'updatedUtc' -NotePropertyValue ([DateTime]::UtcNow.ToString('O')) -Force
        }
        if (-not [string]::IsNullOrWhiteSpace($Config.Paths.StateFile) -and (Test-Path -Path $Config.Paths.StateFile)) {
            Save-JsonAtomic -Path $Config.Paths.StateFile -Data $State
        }
    }

    return [PSCustomObject]@{
        Ok             = $true
        Sent           = $true
        Reason         = if ($DryRun) { 'DryRunSucceeded' } else { 'Submitted' }
        SiliconLottery = $slHt
        Response       = $resp
    }
}

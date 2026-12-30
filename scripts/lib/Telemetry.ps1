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
        [string]$SinceUtc = '',
        [string]$UntilUtc = ''
    )
    $csvPath = $Config.Paths.TelemetryCsv
    $result = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($csvPath)) {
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
    $upperUtc = [DateTime]::MaxValue
    $untilVal = if (-not [string]::IsNullOrWhiteSpace($UntilUtc)) {
        $UntilUtc
    } elseif ($null -ne $State) {
        Get-Prop $State 'completedUtc' $null
    } else { $null }
    if ($null -ne $untilVal) {
        $parsedUpper = ConvertFrom-UtcTimestamp -Value $untilVal
        if ($parsedUpper -gt [DateTime]::MinValue) {
            $upperUtc = $parsedUpper.AddMinutes(5)
        }
    }
    try {
        $csvFiles = [System.Collections.Generic.List[string]]::new()
        $csvDir = Split-Path -Path $csvPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($csvDir) -and (Test-Path -Path $csvDir)) {
            foreach ($bak in @(Get-ChildItem -Path $csvDir -Filter 'telemetry.csv.*.bak' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)) {
                $csvFiles.Add($bak.FullName)
            }
        }
        $csvFiles.Add($csvPath)

        $acc = @{}
        foreach ($cf in $csvFiles) {
            if (-not (Test-Path -Path $cf)) { continue }
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($cf, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $rawText = try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            if ([string]::IsNullOrWhiteSpace($rawText)) { continue }
            $rawText = $rawText.Replace([string][char]0, '')
            if ([string]::IsNullOrWhiteSpace($rawText)) { continue }

            $rows = @($rawText | ConvertFrom-Csv)
            foreach ($r in $rows) {
                if ($cutoffUtc -gt [DateTime]::MinValue -or $upperUtc -lt [DateTime]::MaxValue) {
                    $rowTsVal = Get-Prop $r 'TimestampUtc' $null
                    if ($null -ne $rowTsVal) {
                        $rowDt = ConvertFrom-UtcTimestamp -Value $rowTsVal
                        if ($rowDt -gt [DateTime]::MinValue) {
                            if ($cutoffUtc -gt [DateTime]::MinValue -and $rowDt -lt $cutoffUtc) { continue }
                            if ($upperUtc -lt [DateTime]::MaxValue -and $rowDt -gt $upperUtc) { continue }
                        }
                    }
                }
                $ph = [string](Get-Prop $r 'Phase' '')
                if ([string]::IsNullOrWhiteSpace($ph)) { continue }
                $t = 0.0
                if (-not [double]::TryParse([string](Get-Prop $r 'TctlC' ''), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$t)) { continue }
                if ($t -le 0.0 -or $t -gt 130.0) { continue }
                $eff = 0.0
                [void][double]::TryParse([string](Get-Prop $r 'EffectiveMhz' ''), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$eff)

                if (-not $acc.ContainsKey($ph)) {
                    $acc[$ph] = @{ sumT = 0.0; peakT = 0.0; sumEff = 0.0; effCnt = 0; cnt = 0 }
                }
                $b = $acc[$ph]
                $b.sumT += $t
                if ($t -gt $b.peakT) { $b.peakT = $t }
                if ($eff -gt 0.0) { $b.sumEff += $eff; $b.effCnt++ }
                $b.cnt++
            }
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
    if ($r -imatch 'Komari|Kizuna|y-cruncher|yCruncher') { return 'yCruncher_Kizuna' }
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
    param(
        [Parameter(Mandatory)][string]$JsonText,
        [string[]]$FreeTextFields = @()
    )

    $forbiddenExact = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE) -and $env:USERPROFILE.Length -ge 4) {
        $forbiddenExact.Add($env:USERPROFILE)
        $forbiddenExact.Add($env:USERPROFILE.Replace('\', '\\'))
        $forbiddenExact.Add($env:USERPROFILE.Replace('\', '/'))
    }
    $rawGuid = Get-LocalMachineGuidRaw
    if (-not [string]::IsNullOrWhiteSpace($rawGuid) -and $rawGuid.Length -ge 8) {
        $forbiddenExact.Add($rawGuid)
    }

    foreach ($needle in $forbiddenExact) {
        if ($JsonText.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            throw "Telemetry PII safety guard blocked payload because it contained a local machine/user identifier."
        }
    }

    # Block path-delimited local username without false-positiving on JSON keys or hardware models (e.g. Max/Pro/Min/Sam/Tom/AMD/ASUS/MSI)
    if (-not [string]::IsNullOrWhiteSpace($env:USERNAME) -and $env:USERNAME.Length -ge 2) {
        $uEsc = [regex]::Escape($env:USERNAME)
        if ($JsonText -imatch "(?:\\\\|/)$uEsc(?:\\\\|/)") {
            throw "Telemetry PII safety guard blocked payload because it contained a local username in a filesystem path."
        }
    }

    # Block local Windows drive paths, UNC network paths, and Unix home paths
    if ($JsonText -imatch '[A-Za-z]:(?:\\\\|/)|\\\\\\\\[^\\\s"'']+\\\\[^\\\s"'']+|/Users/|/home/') {
        throw "Telemetry PII safety guard blocked payload because it contained a local filesystem path."
    }
}

function Build-AnonymousTelemetryPayload {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [double]$BclkOverride = 0.0,
        [switch]$SkipLocalCsv
    )

    $stStatus = [string](Get-Prop $State 'status' '')
    if ($stStatus -like 'ABORTED*') {
        throw "Refusing to build anonymous telemetry payload for aborted state (status='$stStatus')."
    }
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

    $baseYcSc = & $getNestedNum $base 'ycruncherSingle' 'computeTimeSec'
    $finYcSc  = & $getNestedNum $fin  'ycruncherSingle' 'computeTimeSec'
    $ycScGain = if ($null -ne $baseYcSc -and $null -ne $finYcSc -and $baseYcSc -gt 0) { [Math]::Round((($baseYcSc - $finYcSc) / $baseYcSc) * 100.0, 2) } else { $null }

    $baseCbSc = & $getNestedNum $base 'cinebenchSingle' 'avgScore'
    if ($null -eq $baseCbSc) { $baseCbSc = & $getNestedNum $base 'cinebenchSingle' 'score' }
    $finCbSc  = & $getNestedNum $fin  'cinebenchSingle' 'avgScore'
    if ($null -eq $finCbSc)  { $finCbSc  = & $getNestedNum $fin  'cinebenchSingle' 'score' }
    $cbScGain = if ($null -ne $baseCbSc -and $null -ne $finCbSc -and $baseCbSc -gt 0) { [Math]::Round((($finCbSc - $baseCbSc) / $baseCbSc) * 100.0, 2) } else { $null }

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
    $histHardTotal = 0
    $histSoftTotal = 0
    foreach ($c in @(Get-Prop $State 'crashHistory' @())) {
        if ($null -eq $c) { continue }
        $ph = [string](Get-Prop $c 'phase' 'Unknown')
        $tp = [string](Get-Prop $c 'type' 'OTHER')
        if (-not [string]::IsNullOrWhiteSpace($tp)) {
            if ($tp -ieq 'HARD_CRASH') { $histHardTotal++ }
            else { $histSoftTotal++ }
        }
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

    $bclkVal = 100.0
    $bclkCandidate = $null
    $bclkSources = [System.Collections.Generic.List[object]]::new()
    if ($BclkOverride -ge 90.0 -and $BclkOverride -le 135.0) {
        $bclkSources.Add($BclkOverride)
    }
    $bclkSources.Add((Get-Prop $hw 'bclkMhz' $null))
    $bclkSources.Add((Get-Prop $State 'bclkMhz' $null))
    foreach ($rawB in $bclkSources) {
        if ($null -eq $rawB) { continue }
        $parsedB = 0.0
        if ([double]::TryParse([string]$rawB, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedB) -and (-not [double]::IsNaN($parsedB)) -and (-not [double]::IsInfinity($parsedB)) -and $parsedB -gt 0.0) {
            $bclkCandidate = $parsedB
            break
        }
    }
    if ($null -ne $bclkCandidate) {
        $bclkVal = [Math]::Round([Math]::Max(90.0, [Math]::Min(135.0, $bclkCandidate)), 2)
    }

    $fusedFmax = $null
    $pboFmaxCandidate = if ($null -ne $pbo) { Get-Prop $pbo 'fmaxMhz' $null } else { $null }
    foreach ($rawFf in @((Get-Prop $hw 'initialFmaxMhz' $null), $pboFmaxCandidate)) {
        if ($null -eq $rawFf) { continue }
        $parsedFf = 0.0
        if ([double]::TryParse([string]$rawFf, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedFf) -and (-not [double]::IsNaN($parsedFf)) -and (-not [double]::IsInfinity($parsedFf)) -and $parsedFf -ge 2000.0) {
            $fusedFmax = [int][Math]::Round($parsedFf)
            break
        }
    }

    $hwBclkVal = 100.0
    $hwBclkRaw = Get-Prop $hw 'bclkMhz' $null
    if ($null -ne $hwBclkRaw) {
        $parsedHwB = 0.0
        if ([double]::TryParse([string]$hwBclkRaw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedHwB) -and (-not [double]::IsNaN($parsedHwB)) -and (-not [double]::IsInfinity($parsedHwB)) -and $parsedHwB -gt 0.0) {
            $hwBclkVal = [Math]::Round([Math]::Max(90.0, [Math]::Min(135.0, $parsedHwB)), 2)
        }
    }
    $bclkOverrideChangedHw = ($BclkOverride -ge 90.0 -and $BclkOverride -le 135.0 -and [Math]::Abs($bclkVal - $hwBclkVal) -gt 0.5)

    $truePeakFmax = $null
    $tpfRaw = if ($bclkOverrideChangedHw) { $null } else { Get-Prop $hw 'truePeakFmaxMhz' $null }
    if ($null -ne $tpfRaw) {
        $parsedTpf = 0.0
        if ([double]::TryParse([string]$tpfRaw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedTpf) -and (-not [double]::IsNaN($parsedTpf)) -and (-not [double]::IsInfinity($parsedTpf)) -and $parsedTpf -gt 0.0) {
            $truePeakFmax = [int][Math]::Round($parsedTpf)
        }
    }
    if ($null -eq $truePeakFmax -and $null -ne $fusedFmax -and $fusedFmax -ge 2000) {
        $truePeakFmax = [int][Math]::Round($fusedFmax * ($bclkVal / 100.0))
    }

    $phaseTempsOut = if ($SkipLocalCsv) { [ordered]@{} } else { Get-PhaseTemperatureSummary -Config $Config -State $State }

    $payload = [ordered]@{
        chipHash            = Get-AnonymousChipHash -State $State
        profileName         = [string](Get-Prop $State 'profileName' $Config.ProfileName)
        upgradedFrom        = Get-Prop $State 'upgradedFromProfile' $null
        appVersion          = '3.4.0'
        status              = $statusStr
        simulated           = $isSim
        cpuName             = ([string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')).Trim()
        archGen             = [string](Get-Prop $hw 'archGeneration' '')
        codeName            = [string](Get-Prop $hw 'codeName' '')
        cpuid               = [string](Get-Prop $hw 'cpuid' '')
        smuVersion          = [string](Get-Prop $hw 'smuVersion' '')
        isX3d               = [bool](Get-Prop $hw 'isX3d' $false)
        bclkMhz             = $bclkVal
        fusedFmaxMhz        = $fusedFmax
        truePeakFmaxMhz     = $truePeakFmax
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
        hardCrashes         = [Math]::Max($hardCrashTotal, $histHardTotal)
        softErrors          = [Math]::Max($softErrorTotal, $histSoftTotal)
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
        baseYcSingleSec     = $baseYcSc
        finalYcSingleSec    = $finYcSc
        ycSingleGainPct     = $ycScGain
        baseCbSingle        = $baseCbSc
        finalCbSingle       = $finCbSc
        cbSingleGainPct     = $cbScGain
        basePeakTempC       = $baseTemp
        finalPeakTempC      = $finTemp
        tempDeltaC          = $tempDelta
        phaseTemps          = $phaseTempsOut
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
        [switch]$DryRun,
        [double]$BclkOverride = 0.0,
        [switch]$SkipStateWrite,
        [switch]$SkipCloudVaultAutoSave,
        [switch]$SkipLocalCsv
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

    $payload = Build-AnonymousTelemetryPayload -Config $Config -State $State -BclkOverride $BclkOverride -SkipLocalCsv:$SkipLocalCsv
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
        $syncUtc = [DateTime]::UtcNow.ToString('O')
        $slHt['computedUtc'] = $syncUtc
        $slHt['telemetrySyncedUtc'] = $syncUtc
        $slHt['source'] = 'live-d1-cohort'
        if (-not $slHt.Contains('sampleSize') -and $slHt.Contains('liveSampleCount')) {
            $slHt['sampleSize'] = $slHt['liveSampleCount']
        }
    }
    if ($null -ne $slHt -and (-not $DryRun) -and (-not $SkipStateWrite)) {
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

    $vaultSynced = $false
    $vaultSlug = ''
    if (-not $DryRun -and (-not $SkipCloudVaultAutoSave) -and (-not [bool](Get-Prop $State 'simulated' $false)) -and ([string](Get-Prop $State 'status' '') -eq 'COMPLETED')) {
        try {
            $profNameRaw = [string](Get-Prop $State 'profileName' $Config.ProfileName)
            $autoSlug = ConvertTo-ProfileSlug -Name ("auto-" + $profNameRaw.ToLowerInvariant())
            $autoLabel = "Auto-Backup: $profNameRaw"
            $vRes = Save-CloudVaultProfile -Config $Config -State $State -ProfileSlug $autoSlug -ProfileLabel $autoLabel -BclkMhz ([double](Get-Prop $payload 'bclkMhz' 100.0))
            if ($null -ne $vRes -and $vRes.Ok -and $vRes.Saved) {
                $vaultSynced = $true
                $vaultSlug = $vRes.ProfileSlug
            }
        }
        catch {
            # Best-effort cloud vault backup; never fail telemetry submission or local completion
        }
    }

    return [PSCustomObject]@{
        Ok               = $true
        Sent             = $true
        Reason           = if ($DryRun) { 'DryRunSucceeded' } else { 'Submitted' }
        SiliconLottery   = $slHt
        CloudVaultSynced = $vaultSynced
        CloudVaultSlug   = $vaultSlug
        Payload          = $payload
        Response         = $resp
    }
}

function Sync-SavedProfilesToLeaderboard {
    param(
        [Parameter(Mandatory)]$Config,
        [switch]$DryRun
    )
    $consent = Get-TelemetryConsent -Config $Config
    if (-not $consent.OptedIn) {
        return [PSCustomObject]@{
            Ok        = $false
            Reason    = 'OptedOut'
            Submitted = 0
            Skipped   = 0
            Failed    = 0
            Results   = @()
        }
    }

    if (-not (Get-Command Get-SavedProfiles -ErrorAction SilentlyContinue)) {
        $pvPath = Join-Path $PSScriptRoot 'ProfileVault.ps1'
        if (Test-Path -Path $pvPath) { . $pvPath }
    }
    if (-not (Get-Command Get-SavedProfiles -ErrorAction SilentlyContinue)) {
        throw 'ProfileVault.ps1 is required for Sync-SavedProfilesToLeaderboard.'
    }

    $saved = @(Get-SavedProfiles -Config $Config)
    if ($saved.Count -eq 0) {
        return [PSCustomObject]@{
            Ok        = $true
            Reason    = 'NoSavedProfiles'
            Submitted = 0
            Skipped   = 0
            Failed    = 0
            Results   = @()
        }
    }

    # Deduplicate completed non-simulated profiles by (chipHash, profileName, 0.1 MHz BCLK), preferring newest/richest
    $byKey = [ordered]@{}
    $skipped = 0
    foreach ($p in $saved) {
        $st = Get-Prop $p 'state' $null
        if ($null -eq $st) { $skipped++; continue }
        $stStatus = [string](Get-Prop $st 'status' '')
        if ($stStatus -ne 'COMPLETED') { $skipped++; continue }
        if ([bool](Get-Prop $st 'simulated' $false) -and (-not $DryRun)) { $skipped++; continue }

        $profBclkRaw = Get-Prop $p 'bclkMhz' (Get-Prop (Get-Prop $st 'hardware' $null) 'bclkMhz' 100.0)
        $profBclk = 100.0
        if ($null -ne $profBclkRaw) {
            $parsed = 0.0
            if ([double]::TryParse([string]$profBclkRaw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -ge 90.0 -and $parsed -le 135.0) {
                $profBclk = [Math]::Round($parsed, 2)
            }
        }
        $profName = [string](Get-Prop $st 'profileName' (Get-Prop $p 'tuningProfile' 'Standard'))
        $chipHash = Get-AnonymousChipHash -State $st
        $bclkBucket = if ($profBclk -gt 100.5 -or $profBclk -lt 99.5) {
            [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, 'ECLK_{0:F1}', $profBclk)
        } else {
            'STOCK_100'
        }
        $key = "$chipHash|$profName|$bclkBucket"
        $tsUtc = [string](Get-Prop $st 'completedUtc' (Get-Prop $p 'savedUtc' ''))
        $hasBench = ($null -ne (Get-Prop $st 'finalBench' $null))
        $cand = [PSCustomObject]@{
            Profile    = $p
            State      = $st
            BclkMhz    = $profBclk
            BclkBucket = $bclkBucket
            ProfileName = $profName
            CompletedUtc = $tsUtc
            HasBench   = $hasBench
        }
        if (-not $byKey.Contains($key)) {
            $byKey[$key] = $cand
        } else {
            $cur = $byKey[$key]
            if (($cand.HasBench -and (-not $cur.HasBench)) -or ($cand.HasBench -eq $cur.HasBench -and $cand.CompletedUtc -gt $cur.CompletedUtc)) {
                $byKey[$key] = $cand
            }
            $skipped++
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $submitted = 0
    $failed = 0
    foreach ($entry in ($byKey.Values | Sort-Object -Property BclkMhz)) {
        try {
            $res = Send-UndervoltyTelemetry -Config $Config -State $entry.State -BclkOverride $entry.BclkMhz -DryRun:$DryRun -SkipStateWrite -SkipCloudVaultAutoSave
            if ($res.Ok) {
                $submitted++
            } else {
                $failed++
            }
            $results.Add([PSCustomObject]@{
                ProfileId    = [string](Get-Prop $entry.Profile 'id' '')
                ProfileLabel = [string](Get-Prop $entry.Profile 'name' '')
                ProfileName  = $entry.ProfileName
                BclkMhz      = $entry.BclkMhz
                BclkMode     = $entry.BclkBucket
                AvgFinalCo   = if ($null -ne $res.Payload) { $res.Payload.avgFinalCo } else { $null }
                PeakFmaxMhz  = if ($null -ne $res.Payload) { $res.Payload.truePeakFmaxMhz } else { $null }
                Ok           = [bool]$res.Ok
                Reason       = [string]$res.Reason
                SiliconLottery = $res.SiliconLottery
            })
        }
        catch {
            $failed++
            $results.Add([PSCustomObject]@{
                ProfileId    = [string](Get-Prop $entry.Profile 'id' '')
                ProfileLabel = [string](Get-Prop $entry.Profile 'name' '')
                ProfileName  = $entry.ProfileName
                BclkMhz      = $entry.BclkMhz
                BclkMode     = $entry.BclkBucket
                AvgFinalCo   = $null
                PeakFmaxMhz  = $null
                Ok           = $false
                Reason       = $_.Exception.Message
                SiliconLottery = $null
            })
        }
    }

    return [PSCustomObject]@{
        Ok        = ($failed -eq 0)
        Reason    = if ($DryRun) { 'DryRunCompleted' } elseif ($failed -eq 0) { 'Synced' } else { 'PartialFailure' }
        Submitted = $submitted
        Skipped   = $skipped
        Failed    = $failed
        Results   = $results.ToArray()
    }
}

# ==============================================================================
# DETERMINISTIC CLOUD PROFILE VAULT (SURVIVES WINDOWS REINSTALLS, ZERO PII)
# ==============================================================================

function ConvertTo-ProfileSlug {
    param([string]$Name = '')
    $s = if ($null -ne $Name) { $Name.Trim().ToLowerInvariant() } else { '' }
    $s = $s -replace '[^a-z0-9]+', '-'
    $s = $s.Trim('-')
    if ([string]::IsNullOrWhiteSpace($s)) { $s = 'profile' }
    if ($s.Length -gt 63) { $s = $s.Substring(0, 63).TrimEnd('-') }
    if ([string]::IsNullOrWhiteSpace($s) -or $s -notmatch '^[a-z0-9]') { $s = "p-$s" }
    if ($s.Length -gt 63) { $s = $s.Substring(0, 63).TrimEnd('-') }
    return $s
}

function Test-IsValidBoardUuid {
    param([string]$Uuid = '')
    if ([string]::IsNullOrWhiteSpace($Uuid)) { return $false }
    $u = $Uuid.Trim().ToUpperInvariant()
    if ($u -in @(
        '00000000-0000-0000-0000-000000000000',
        'FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF',
        '03000200-0400-0500-0006-000700080009'
    )) { return $false }
    if ($u -match 'DEFAULT|TO BE FILLED|NONE|NOT SPECIFIED') { return $false }
    return $true
}

function Get-HardwareBoardId {
    param([string]$BoardIdOverride = '')
    if (-not [string]::IsNullOrWhiteSpace($BoardIdOverride)) {
        $ov = $BoardIdOverride.Trim().ToUpperInvariant()
        if ($ov.StartsWith('BB:') -or $ov.StartsWith('MG:') -or (Test-IsValidBoardUuid -Uuid $ov)) {
            return $ov
        }
    }

    try {
        $csp = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $csp) {
            $uuid = ([string](Get-Prop $csp 'UUID' '')).Trim().ToUpperInvariant()
            if (Test-IsValidBoardUuid -Uuid $uuid) { return $uuid }
        }
    } catch {}

    try {
        $bb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $bb) {
            $mfg = ([string](Get-Prop $bb 'Manufacturer' '')).Trim().ToUpperInvariant()
            $prd = ([string](Get-Prop $bb 'Product' '')).Trim().ToUpperInvariant()
            $ser = ([string](Get-Prop $bb 'SerialNumber' '')).Trim().ToUpperInvariant()
            if (-not ([string]::IsNullOrWhiteSpace($mfg) -and [string]::IsNullOrWhiteSpace($prd) -and [string]::IsNullOrWhiteSpace($ser))) {
                return "BB:${mfg}:${prd}:${ser}"
            }
        }
    } catch {}

    $mg = (Get-LocalMachineGuidRaw).Trim().ToUpperInvariant()
    if (-not [string]::IsNullOrWhiteSpace($mg)) {
        return "MG:$mg"
    }
    return 'MG:AM5-LOCAL-FALLBACK'
}

function Get-CloudVaultHash {
    param(
        $State = $null,
        [string]$BoardIdOverride = '',
        [string]$CpuidOverride = '',
        [string]$CpuNameOverride = ''
    )
    $boardId = Get-HardwareBoardId -BoardIdOverride $BoardIdOverride

    $rawCpuid = $CpuidOverride
    $rawCpuName = $CpuNameOverride
    if ($null -ne $State) {
        $hw = Get-Prop $State 'hardware' $null
        if ([string]::IsNullOrWhiteSpace($rawCpuid)) {
            $rawCpuid = [string](Get-Prop $hw 'cpuid' '')
        }
        if ([string]::IsNullOrWhiteSpace($rawCpuName)) {
            $rawCpuName = [string](Get-Prop $hw 'cpuName' '')
        }
    }
    if ([string]::IsNullOrWhiteSpace($rawCpuid) -or [string]::IsNullOrWhiteSpace($rawCpuName)) {
        try {
            $live = Get-LiveProcessorIdentity
            if ($null -ne $live) {
                if ([string]::IsNullOrWhiteSpace($rawCpuid)) { $rawCpuid = [string](Get-Prop $live 'Cpuid' '') }
                if ([string]::IsNullOrWhiteSpace($rawCpuName)) { $rawCpuName = [string](Get-Prop $live 'CpuName' '') }
            }
        } catch {}
    }

    $cpuid8 = ([string]$rawCpuid).Trim() -replace '^0[xX]', ''
    $cpuid8 = $cpuid8.Trim().ToUpperInvariant()
    if ($cpuid8.Length -gt 8) {
        $cpuid8 = $cpuid8.Substring($cpuid8.Length - 8)
    }

    $cpuNameNorm = (([string]$rawCpuName).Trim() -replace '\s+', ' ').ToUpperInvariant()

    $material = "Undervolty-CloudVault-v1|$boardId|$cpuid8|$cpuNameNorm"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($material)
        $digest = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-CloudVaultBaseUrl {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$VaultBaseUrlOverride = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($VaultBaseUrlOverride)) {
        return $VaultBaseUrlOverride.TrimEnd('/')
    }
    $cfgVault = [string](Get-Prop $Config.Telemetry 'vaultBaseUrl' '')
    if (-not [string]::IsNullOrWhiteSpace($cfgVault)) {
        return $cfgVault.TrimEnd('/')
    }
    $ep = [string](Get-Prop $Config.Telemetry 'endpointUrl' 'https://undervolty-api.undervolty.workers.dev/api/v1/telemetry')
    if ($ep -match '^(https?://[^/]+(?:/api/v1)?)') {
        return ($Matches[1].TrimEnd('/') + '/vault')
    }
    return 'https://undervolty-api.undervolty.workers.dev/api/v1/vault'
}

function ConvertTo-SafeCloudString {
    param(
        [string]$Text = '',
        [int]$MaxLength = 240
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $clean = $Text.Trim()
    $clean = $clean -replace '\\\\[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '[A-Za-z]:(?:\\|/)[^\s"''<>|]+', '[path]'
    $clean = $clean -replace '/(?:Users|home)/[^\s"''<>|]+', '[path]'
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength) }
    return $clean
}

function Build-CloudVaultSavePayload {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$VaultHash,
        [Parameter(Mandatory)][string]$ProfileSlug,
        [Parameter(Mandatory)][string]$ProfileLabel,
        [string]$Notes = '',
        [double]$BclkMhz = 100.0
    )
    $stStatus = [string](Get-Prop $State 'status' '')
    if ($stStatus -like 'ABORTED*') {
        throw "Refusing to build Cloud Vault payload for aborted state (status='$stStatus')."
    }
    $hw = Get-Prop $State 'hardware' $null
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $State 'cores' $null
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $Config.Safety 'coMax' 5))
    $buf = [int](Get-Prop $State 'safetyBufferCo' (Get-Prop $Config.Safety 'safetyBufferCo' 1))
    $userSafetyAdd = [int](Get-Prop $State 'userSafetyAddCo' 0)
    $effMaxTemp = [double](Get-Prop $hw 'effectiveMaxTempC' (Get-Prop $hw 'recommendedMaxTempC' (Get-Prop $Config.Safety 'maxTempC' 92.0)))

    $coreList = [System.Collections.Generic.List[object]]::new()
    $finalVals = [System.Collections.Generic.List[int]]::new()
    $coPairs = [System.Collections.Generic.List[string]]::new()
    $vecParts = [System.Collections.Generic.List[string]]::new()
    $hasCppc = $false

    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { continue }
        $ccd = [int](Get-Prop $cs 'ccd' 0)
        $slot = [int](Get-Prop $cs 'physicalSlot' $i)
        $cppc = [int](Get-Prop $cs 'cppcPerfRank' 0)
        if ($cppc -gt 0) { $hasCppc = $true }
        $vecParts.Add("${ccd}:${slot}:${cppc}")

        $finRec = Get-Prop $cs 'finalRecommendedCo' $null
        $comb = Get-Prop $cs 'combinedLimit' $null
        $deep = Get-Prop $cs 'deepIsolatedLimit' $null
        $finCo = if ($null -ne $finRec) { [int]$finRec }
                 elseif ($null -ne $comb) { [Math]::Min($coMax, [int]$comb + $buf) }
                 elseif ($null -ne $deep) { [Math]::Min($coMax, [int]$deep + $buf) }
                 else { $null }
        if ($null -eq $finCo) { continue }
        $discCo = [int](Get-Prop $cs 'discoveredFinalCo' $finCo)
        $uAdj = [int](Get-Prop $cs 'userAdjustCo' 0)

        $finClamped = [Math]::Max(-50, [Math]::Min(30, $finCo))
        $discClamped = [Math]::Max(-50, [Math]::Min(30, $discCo))
        $finalVals.Add($finClamped)
        $coPairs.Add("${i}:${finClamped}")
        $coreList.Add([ordered]@{
            logicalCore        = $i
            physicalSlot       = $slot
            ccd                = $ccd
            cppcPerfRank       = $cppc
            discoveredFinalCo  = $discClamped
            userAdjustCo       = [Math]::Max(-10, [Math]::Min(15, $uAdj))
            finalRecommendedCo = $finClamped
        })
    }

    $avgFinalCo = if ($finalVals.Count -gt 0) { [Math]::Round(($finalVals | Measure-Object -Average).Average, 2) } else { 0.0 }
    $siliconVector = if ($hasCppc) { $vecParts -join ',' } else { '' }
    $coSummary = $coPairs -join ','

    $pbo = Get-Prop $State 'pboEnvelope' $null
    $pboMode = if ($null -ne $pbo) { [string](Get-Prop $pbo 'selectedName' 'BIOS_Current') } else { 'BIOS_Current' }
    $pboPpt = if ($null -ne $pbo) { Get-Prop $pbo 'ppt' $null } else { $null }
    $pboTdc = if ($null -ne $pbo) { Get-Prop $pbo 'tdc' $null } else { $null }
    $pboEdc = if ($null -ne $pbo) { Get-Prop $pbo 'edc' $null } else { $null }
    $pboFmax = if ($null -ne $pbo) { Get-Prop $pbo 'fmaxMhz' $null } else { $null }

    $finBench = Get-Prop $State 'finalBench' $null
    $acObj = Get-Prop $finBench 'allCoreBench' $null
    $ycObj = Get-Prop $finBench 'ycruncherMulti' $null
    $allCoreOps = Get-Prop $acObj 'totalScoreOpsPerSec' (Get-Prop $acObj 'scoreOpsPerSec' $null)
    if ($null -ne $allCoreOps) { $allCoreOps = [Math]::Round([double]$allCoreOps, 2) }
    $peakTemp = Get-Prop $ycObj 'peakTempC' (Get-Prop $acObj 'peakTempC' $null)
    if ($null -ne $peakTemp) { $peakTemp = [Math]::Round([double]$peakTemp, 2) }

    $sl = Get-Prop $State 'siliconLottery' $null
    $lotteryTier = if ($null -ne $sl) { [string](Get-Prop $sl 'tier' '') } else { '' }
    $lotteryPct = if ($null -ne $sl) { Get-Prop $sl 'percentile' $null } else { $null }
    if ($null -ne $lotteryPct) { $lotteryPct = [Math]::Max(1, [Math]::Min(99, [int]$lotteryPct)) }

    $clampedBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, [double]$BclkMhz)), 3)
    $slugClean = ConvertTo-ProfileSlug -Name $ProfileSlug

    $payload = [ordered]@{
        vaultHash         = $VaultHash.Trim().ToLowerInvariant()
        profileSlug       = $slugClean
        profileLabel      = ConvertTo-SafeCloudString -Text $ProfileLabel -MaxLength 80
        notes             = ConvertTo-SafeCloudString -Text $Notes -MaxLength 240
        bclkMhz           = $clampedBclk
        tuningProfile     = ConvertTo-SafeCloudString -Text ([string](Get-Prop $State 'profileName' $Config.ProfileName)) -MaxLength 32
        cpuName           = ConvertTo-SafeCloudString -Text ([string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')) -MaxLength 96
        cpuid             = ConvertTo-SafeCloudString -Text ([string](Get-Prop $hw 'cpuid' '')) -MaxLength 24
        physicalCores     = [Math]::Max(2, [Math]::Min(64, $physCores))
        ccds              = [Math]::Max(1, [Math]::Min(8, [int](Get-Prop $hw 'ccds' 1)))
        isX3d             = [bool](Get-Prop $hw 'isX3d' $false)
        siliconVector     = $siliconVector
        avgFinalCo        = $avgFinalCo
        coSummary         = $coSummary
        pboMode           = ConvertTo-SafeCloudString -Text $pboMode -MaxLength 40
        pboPpt            = if ($null -ne $pboPpt) { [int]$pboPpt } else { $null }
        pboTdc            = if ($null -ne $pboTdc) { [int]$pboTdc } else { $null }
        pboEdc            = if ($null -ne $pboEdc) { [int]$pboEdc } else { $null }
        pboFmaxMhz        = if ($null -ne $pboFmax) { [int]$pboFmax } else { $null }
        allCoreOpsPerSec  = $allCoreOps
        peakTempC         = $peakTemp
        lotteryTier       = ConvertTo-SafeCloudString -Text $lotteryTier -MaxLength 40
        lotteryPercentile = $lotteryPct
        mbVendor          = ConvertTo-SafeCloudString -Text ([string](Get-Prop $hw 'mbVendor' '')) -MaxLength 64
        mbName            = ConvertTo-SafeCloudString -Text ([string](Get-Prop $hw 'mbName' '')) -MaxLength 96
        effectiveMaxTempC = [Math]::Round([Math]::Max(50.0, [Math]::Min(115.0, $effMaxTemp)), 1)
        userSafetyAddCo   = [Math]::Max(0, [Math]::Min(15, $userSafetyAdd))
        safetyBufferCo    = [Math]::Max(0, [Math]::Min(15, $buf))
        cores             = $coreList.ToArray()
    }

    $jsonAudit = $payload | ConvertTo-Json -Depth 8 -Compress
    Assert-TelemetryPayloadHasNoPii -JsonText $jsonAudit
    return $payload
}

function Save-CloudVaultProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [string]$ProfileSlug = '',
        [string]$ProfileLabel = '',
        [string]$Notes = '',
        [double]$BclkMhz = 100.0,
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = '',
        [switch]$BypassConsentCheck,
        [switch]$DryRun
    )
    if (-not $BypassConsentCheck) {
        $consent = Get-TelemetryConsent -Config $Config
        if (-not $consent.OptedIn) {
            return [PSCustomObject]@{
                Ok            = $false
                Saved         = $false
                Reason        = 'OptedOut'
                ProfileSlug   = $ProfileSlug
                UpdatedUtc    = ''
                TotalProfiles = 0
                Payload       = $null
            }
        }
    }

    if ([bool](Get-Prop $State 'simulated' $false) -and (-not $DryRun)) {
        return [PSCustomObject]@{
            Ok            = $false
            Saved         = $false
            Reason        = 'SimulatedRun'
            ProfileSlug   = $ProfileSlug
            UpdatedUtc    = ''
            TotalProfiles = 0
            Payload       = $null
        }
    }

    $profName = [string](Get-Prop $State 'profileName' $Config.ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileLabel)) { $ProfileLabel = "$profName Tune" }
    if ([string]::IsNullOrWhiteSpace($ProfileSlug)) { $ProfileSlug = ConvertTo-ProfileSlug -Name $ProfileLabel }
    else { $ProfileSlug = ConvertTo-ProfileSlug -Name $ProfileSlug }

    $vaultHash = if (-not [string]::IsNullOrWhiteSpace($VaultHashOverride)) {
        $VaultHashOverride.Trim().ToLowerInvariant()
    } else {
        Get-CloudVaultHash -State $State
    }
    if ($vaultHash -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid Cloud Vault hash '$vaultHash' (expected 64 lowercase hex characters)."
    }

    $payload = Build-CloudVaultSavePayload -Config $Config -State $State -VaultHash $vaultHash `
        -ProfileSlug $ProfileSlug -ProfileLabel $ProfileLabel -Notes $Notes -BclkMhz $BclkMhz
    if ($DryRun) {
        return [PSCustomObject]@{
            Ok            = $true
            Saved         = $false
            Reason        = 'DryRun'
            ProfileSlug   = $payload.profileSlug
            UpdatedUtc    = [DateTime]::UtcNow.ToString('O')
            TotalProfiles = 0
            Payload       = $payload
        }
    }

    $baseUrl = Get-CloudVaultBaseUrl -Config $Config -VaultBaseUrlOverride $VaultBaseUrlOverride
    $endpoint = "$baseUrl/save"
    $timeout = [int](Get-Prop $Config.Telemetry 'timeoutSec' 10)
    $jsonBody = $payload | ConvertTo-Json -Depth 8 -Compress
    $resp = Invoke-TelemetryHttpPost -EndpointUrl $endpoint -JsonBody $jsonBody -TimeoutSec $timeout

    if ($null -eq $resp -or (-not [bool](Get-Prop $resp 'ok' $false))) {
        return [PSCustomObject]@{
            Ok            = $false
            Saved         = $false
            Reason        = [string](Get-Prop $resp 'error' 'Cloud Vault save API returned an error.')
            ProfileSlug   = $payload.profileSlug
            UpdatedUtc    = ''
            TotalProfiles = 0
            Payload       = $payload
        }
    }

    return [PSCustomObject]@{
        Ok            = $true
        Saved         = [bool](Get-Prop $resp 'saved' $true)
        Reason        = 'Saved'
        ProfileSlug   = [string](Get-Prop $resp 'profileSlug' $payload.profileSlug)
        UpdatedUtc    = [string](Get-Prop $resp 'updatedUtc' ([DateTime]::UtcNow.ToString('O')))
        TotalProfiles = [int](Get-Prop $resp 'totalProfiles' 1)
        Payload       = $payload
        Response      = $resp
    }
}

function Get-CloudVaultProfiles {
    param(
        [Parameter(Mandatory)]$Config,
        $State = $null,
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = ''
    )
    $vaultHash = if (-not [string]::IsNullOrWhiteSpace($VaultHashOverride)) {
        $VaultHashOverride.Trim().ToLowerInvariant()
    } else {
        Get-CloudVaultHash -State $State
    }
    if ($vaultHash -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid Cloud Vault hash '$vaultHash' (expected 64 lowercase hex characters)."
    }

    $baseUrl = Get-CloudVaultBaseUrl -Config $Config -VaultBaseUrlOverride $VaultBaseUrlOverride
    $endpoint = "$baseUrl/lookup"
    $timeout = [int](Get-Prop $Config.Telemetry 'timeoutSec' 10)
    $jsonBody = ([ordered]@{ vaultHash = $vaultHash } | ConvertTo-Json -Compress)
    $resp = Invoke-TelemetryHttpPost -EndpointUrl $endpoint -JsonBody $jsonBody -TimeoutSec $timeout

    if ($null -eq $resp -or (-not [bool](Get-Prop $resp 'ok' $false))) {
        return [PSCustomObject]@{
            Ok        = $false
            VaultHash = $vaultHash
            Count     = 0
            Profiles  = @()
            Reason    = [string](Get-Prop $resp 'error' 'Cloud Vault lookup API returned an error.')
        }
    }

    $profiles = @(Get-Prop $resp 'profiles' @() | Where-Object { $null -ne $_ })
    return [PSCustomObject]@{
        Ok        = $true
        VaultHash = $vaultHash
        Count     = $profiles.Count
        Profiles  = $profiles
        Reason    = 'OK'
    }
}

function Remove-CloudVaultProfile {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ProfileSlug = '',
        [switch]$DeleteAll,
        $State = $null,
        [string]$VaultHashOverride = '',
        [string]$VaultBaseUrlOverride = ''
    )
    $vaultHash = if (-not [string]::IsNullOrWhiteSpace($VaultHashOverride)) {
        $VaultHashOverride.Trim().ToLowerInvariant()
    } else {
        Get-CloudVaultHash -State $State
    }
    if ($vaultHash -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid Cloud Vault hash '$vaultHash' (expected 64 lowercase hex characters)."
    }

    $reqObj = [ordered]@{ vaultHash = $vaultHash }
    if ($DeleteAll) {
        $reqObj['deleteAll'] = $true
    }
    else {
        if ([string]::IsNullOrWhiteSpace($ProfileSlug)) {
            throw "Specify either -ProfileSlug <slug> or -DeleteAll when removing Cloud Vault data."
        }
        $reqObj['profileSlug'] = ConvertTo-ProfileSlug -Name $ProfileSlug
    }

    $baseUrl = Get-CloudVaultBaseUrl -Config $Config -VaultBaseUrlOverride $VaultBaseUrlOverride
    $endpoint = "$baseUrl/delete"
    $timeout = [int](Get-Prop $Config.Telemetry 'timeoutSec' 10)
    $jsonBody = ($reqObj | ConvertTo-Json -Compress)
    $resp = Invoke-TelemetryHttpPost -EndpointUrl $endpoint -JsonBody $jsonBody -TimeoutSec $timeout

    if ($null -eq $resp -or (-not [bool](Get-Prop $resp 'ok' $false))) {
        return [PSCustomObject]@{
            Ok      = $false
            Deleted = 0
            Reason  = [string](Get-Prop $resp 'error' 'Cloud Vault delete API returned an error.')
        }
    }

    return [PSCustomObject]@{
        Ok      = $true
        Deleted = [int](Get-Prop $resp 'deleted' 0)
        Reason  = 'Deleted'
    }
}

function ConvertFrom-CloudVaultProfileToState {
    param(
        [Parameter(Mandatory)]$CloudProfile
    )
    $payload = Get-Prop $CloudProfile 'payload' $null
    $cpuName = ([string](Get-Prop $CloudProfile 'cpuName' 'AMD Ryzen AM5')).Trim()
    $cpuidRaw = ([string](Get-Prop $CloudProfile 'cpuid' '')).Trim()
    $cpuidNorm = if (-not [string]::IsNullOrWhiteSpace($cpuidRaw)) { Convert-NormalizedCpuid $cpuidRaw } else { '' }
    $physCores = [int](Get-Prop $CloudProfile 'physicalCores' 0)
    $ccds = [Math]::Max(1, [int](Get-Prop $CloudProfile 'ccds' 1))
    $isX3d = [bool](Get-Prop $CloudProfile 'isX3d' ($cpuName -imatch 'X3D'))
    $tuningProfile = [string](Get-Prop $CloudProfile 'tuningProfile' 'Standard')
    if ([string]::IsNullOrWhiteSpace($tuningProfile)) { $tuningProfile = 'Standard' }
    $updatedUtc = [string](Get-Prop $CloudProfile 'updatedUtc' ([DateTime]::UtcNow.ToString('O')))
    $bclkVal = [double](Get-Prop $CloudProfile 'bclkMhz' (Get-Prop $payload 'bclkMhz' 100.0))
    if ($bclkVal -lt 95.0 -or $bclkVal -gt 120.0) { $bclkVal = 100.0 }
    $notes = [string](Get-Prop $CloudProfile 'notes' '')

    $buf = [int](Get-Prop $payload 'safetyBufferCo' 1)
    $userAdd = [int](Get-Prop $payload 'userSafetyAddCo' 0)
    $effMaxTemp = [double](Get-Prop $payload 'effectiveMaxTempC' $(if ($isX3d) { 89.0 } else { 92.0 }))
    $mbVendor = [string](Get-Prop $payload 'mbVendor' '')
    $mbName = [string](Get-Prop $payload 'mbName' '')

    $pboMode = [string](Get-Prop $CloudProfile 'pboMode' (Get-Prop $payload 'pboMode' 'BIOS_Current'))
    $pboPpt = Get-Prop $CloudProfile 'pboPpt' (Get-Prop $payload 'pboPpt' $null)
    $pboTdc = Get-Prop $CloudProfile 'pboTdc' (Get-Prop $payload 'pboTdc' $null)
    $pboEdc = Get-Prop $CloudProfile 'pboEdc' (Get-Prop $payload 'pboEdc' $null)
    $pboFmax = Get-Prop $CloudProfile 'pboFmaxMhz' (Get-Prop $payload 'pboFmaxMhz' $null)

    $coresTable = [ordered]@{}
    $payloadCores = @(Get-Prop $payload 'cores' @() | Where-Object { $null -ne $_ })
    if ($payloadCores.Count -gt 0) {
        foreach ($c in ($payloadCores | Sort-Object { [int](Get-Prop $_ 'logicalCore' 0) })) {
            $idx = [int](Get-Prop $c 'logicalCore' 0)
            $ccd = [int](Get-Prop $c 'ccd' 0)
            $slot = [int](Get-Prop $c 'physicalSlot' $idx)
            $cppc = [int](Get-Prop $c 'cppcPerfRank' 0)
            $finCo = [int](Get-Prop $c 'finalRecommendedCo' 0)
            $discCo = [int](Get-Prop $c 'discoveredFinalCo' $finCo)
            $uAdj = [int](Get-Prop $c 'userAdjustCo' 0)
            $coresTable["$idx"] = [ordered]@{
                logicalCore        = $idx
                physicalSlot       = $slot
                ccd                = $ccd
                ccx                = $ccd
                cppcPerfRank       = $cppc
                roughLimit         = $discCo
                perfKnee           = $discCo
                deepIsolatedLimit  = $discCo
                combinedLimit      = $discCo
                discoveredFinalCo  = $discCo
                userAdjustCo       = $uAdj
                finalRecommendedCo = $finCo
                hardCrashes        = 0
                softErrors         = 0
                perfCurve          = @()
                failedOffsets      = @()
            }
        }
    }
    else {
        # Fallback: parse coSummary ("0:-36,1:-35,...") and siliconVector ("0:0:208,0:1:196,...")
        $coSummaryStr = [string](Get-Prop $CloudProfile 'coSummary' '')
        $vecStr = [string](Get-Prop $CloudProfile 'siliconVector' '')
        $vecArr = if (-not [string]::IsNullOrWhiteSpace($vecStr)) { @($vecStr -split ',') } else { @() }
        foreach ($tok in ($coSummaryStr -split ',')) {
            if ($tok.Trim() -match '^(\d+):(-?\d+)$') {
                $idx = [int]$Matches[1]
                $coVal = [int]$Matches[2]
                $ccd = 0; $slot = $idx; $cppc = 0
                if ($idx -lt $vecArr.Count -and $vecArr[$idx].Trim() -match '^(\d+):(\d+):(\d+)$') {
                    $ccd = [int]$Matches[1]; $slot = [int]$Matches[2]; $cppc = [int]$Matches[3]
                }
                $coresTable["$idx"] = [ordered]@{
                    logicalCore        = $idx
                    physicalSlot       = $slot
                    ccd                = $ccd
                    ccx                = $ccd
                    cppcPerfRank       = $cppc
                    roughLimit         = $coVal
                    perfKnee           = $coVal
                    deepIsolatedLimit  = $coVal
                    combinedLimit      = $coVal
                    discoveredFinalCo  = $coVal
                    userAdjustCo       = 0
                    finalRecommendedCo = $coVal
                    hardCrashes        = 0
                    softErrors         = 0
                    perfCurve          = @()
                    failedOffsets      = @()
                }
            }
        }
    }

    if ($physCores -le 0) { $physCores = $coresTable.Count }

    $allCoreOps = Get-Prop $CloudProfile 'allCoreOpsPerSec' $null
    $peakTemp = Get-Prop $CloudProfile 'peakTempC' $null
    $finalBench = $null
    if ($null -ne $allCoreOps -or $null -ne $peakTemp) {
        $finalBench = [ordered]@{
            timestampUtc    = $updatedUtc
            allCoreBench    = [ordered]@{
                totalScoreOpsPerSec = if ($null -ne $allCoreOps) { [double]$allCoreOps } else { 0.0 }
                peakTempC           = if ($null -ne $peakTemp) { [double]$peakTemp } else { 0.0 }
            }
            ycruncherMulti  = $null
            ycruncherSingle = $null
            cinebenchMulti  = $null
            cinebenchSingle = $null
            perCoreBench    = [ordered]@{}
        }
    }

    $slTier = [string](Get-Prop $CloudProfile 'lotteryTier' '')
    $slPct = Get-Prop $CloudProfile 'lotteryPercentile' $null
    $slObj = $null
    if (-not [string]::IsNullOrWhiteSpace($slTier) -or $null -ne $slPct) {
        $slObj = [ordered]@{
            tier       = $slTier
            percentile = if ($null -ne $slPct) { [int]$slPct } else { $null }
            topPercent = if ($null -ne $slPct) { [Math]::Max(1, 100 - [int]$slPct) } else { $null }
            yourAvgCo  = [double](Get-Prop $CloudProfile 'avgFinalCo' 0.0)
        }
    }

    $maxRestoredCo = 0
    foreach ($ck in $coresTable.Keys) {
        $fVal = [int](Get-Prop $coresTable[$ck] 'finalRecommendedCo' 0)
        $dVal = [int](Get-Prop $coresTable[$ck] 'discoveredFinalCo' 0)
        if ($fVal -gt $maxRestoredCo) { $maxRestoredCo = $fVal }
        if ($dVal -gt $maxRestoredCo) { $maxRestoredCo = $dVal }
    }
    $restoredCoMax = if ($bclkVal -gt 100.5 -or $maxRestoredCo -gt 10) { [Math]::Min(30, [Math]::Max(15, $maxRestoredCo)) } else { 10 }

    return [ordered]@{
        schemaVersion          = 2
        status                 = 'COMPLETED'
        simulated              = $false
        currentPhase           = 'Phase7_FinalBenchmarkAndReport'
        profileName            = $tuningProfile
        safetyBufferCo         = $buf
        userSafetyAddCo        = $userAdd
        bclkMhz                = $bclkVal
        notes                  = $notes
        startedUtc             = $updatedUtc
        completedUtc           = $updatedUtc
        updatedUtc             = [DateTime]::UtcNow.ToString('O')
        restoredFromCloudVault = $true
        restoredFromCloudSlug  = [string](Get-Prop $CloudProfile 'profileSlug' '')
        hardware               = [ordered]@{
            cpuName             = $cpuName
            cpuid               = $cpuidNorm
            physicalCores       = $physCores
            logicalThreads      = $physCores * 2
            threadsPerCore      = 2
            ccds                = $ccds
            isX3d               = $isX3d
            bclkMhz             = $bclkVal
            mbVendor            = $mbVendor
            mbName              = $mbName
            recommendedMaxTempC = $effMaxTemp
            effectiveMaxTempC   = $effMaxTemp
            coMin               = -50
            coMax               = $restoredCoMax
        }
        pboEnvelope            = [ordered]@{
            selectedName = $pboMode
            ppt          = $pboPpt
            tdc          = $pboTdc
            edc          = $pboEdc
            fmaxMhz      = $pboFmax
            scalar       = 1
        }
        cores                  = $coresTable
        baseline               = $null
        finalBench             = $finalBench
        siliconLottery         = $slObj
        soak                   = [ordered]@{
            cleanSecondsElapsed = 0.0
            adjustments         = 0
            done                = $true
        }
        progress               = [ordered]@{
            phaseIndex            = 8
            totalPhases           = 8
            percentComplete       = 100.0
            estimatedRemainingMin = 0.0
            activeStageLabel      = 'Restored from Cloud Vault'
        }
        crashHistory           = @()
    }
}

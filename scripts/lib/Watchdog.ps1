#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-SystemBootTimeUtc {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $os) {
            $bt = Get-Prop $os 'LastBootUpTime' $null
            if ($null -ne $bt) { return ([DateTime]$bt).ToUniversalTime() }
        }
    } catch {}
    return [DateTime]::UtcNow.AddMilliseconds(-[Environment]::TickCount64)
}

function Get-MaxDieTempC {
    param($TelemetryLatest)
    if ($null -eq $TelemetryLatest) { return $null }
    $vals = [System.Collections.Generic.List[double]]::new()
    foreach ($prop in @('tctlC', 'ccd0TempC', 'ccd1TempC')) {
        $v = Get-Prop $TelemetryLatest $prop
        if ($null -ne $v) {
            $d = [double]$v
            if ($d -gt 0.0 -and $d -lt 150.0) { $vals.Add($d) }
        }
    }
    if ($vals.Count -eq 0) { return $null }
    return [double](($vals | Measure-Object -Maximum).Maximum)
}

function Convert-ApicIdToLogicalCore {
    param(
        [int]$ApicId,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    if ($ApicId -lt 0) { return -1 }

    # Prefer exact hardware x2APIC -> logical core map from SmuCtl info (essential for Dual-CCD Ryzen where CCD1 APIC jumps to 16+)
    if ($null -ne $ApicToCoreMap) {
        $keyStr = "$ApicId"
        if ($ApicToCoreMap.Contains($keyStr) -and $null -ne $ApicToCoreMap[$keyStr]) {
            return [int]$ApicToCoreMap[$keyStr]
        }
        if ($ApicToCoreMap.Contains($ApicId) -and $null -ne $ApicToCoreMap[$ApicId]) {
            return [int]$ApicToCoreMap[$ApicId]
        }
    }

    # Fallback heuristic for sequential single-CCD APIC IDs when hardware map is unavailable
    $core = [int][Math]::Floor($ApicId / [Math]::Max(1, $ThreadsPerCore))
    if ($core -ge 0 -and $core -lt $PhysicalCores) {
        return $core
    }
    return -1
}

function ConvertFrom-WheaEventXml {
    param(
        [AllowEmptyString()][AllowNull()][string]$XmlText = '',
        [AllowEmptyString()][AllowNull()][string]$FallbackMessage = ''
    )
    $apicId = -1
    $errorType = ''
    $errorSource = ''

    if (-not [string]::IsNullOrWhiteSpace($XmlText)) {
        try {
            $xml = [System.Xml.XmlDocument]::new()
            $xml.LoadXml($XmlText)
            $dataNodes = $xml.SelectNodes('//*[local-name()="Data"]')
            if ($null -ne $dataNodes) {
                foreach ($node in $dataNodes) {
                    if ($null -eq $node -or (-not ($node -is [System.Xml.XmlElement]))) { continue }
                    $attrName = [string]$node.GetAttribute('Name')
                    if ([string]::IsNullOrWhiteSpace($attrName)) { continue }
                    $textVal = ([string]$node.InnerText).Trim()
                    switch ($attrName) {
                        'ApicId'      { if ($textVal -match '^\d+$') { $apicId = [int]$textVal } }
                        'ErrorType'   { $errorType = $textVal }
                        'ErrorSource' { $errorSource = $textVal }
                    }
                }
            }
        }
        catch {
            # Malformed XML falls through cleanly to message regex fallback below
        }
    }

    if ($apicId -lt 0 -and (-not [string]::IsNullOrWhiteSpace($FallbackMessage))) {
        if ($FallbackMessage -match 'APIC[\s\-]*ID\s*[:=]\s*(\d+)') {
            $apicId = [int]$Matches[1]
        }
    }

    return [PSCustomObject]@{
        ApicId      = $apicId
        ErrorType   = $errorType
        ErrorSource = $errorSource
    }
}

function Get-WheaEventsSince {
    param(
        [Parameter(Mandatory)][DateTime]$SinceUtc,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $filter = @{
            LogName      = 'System'
            ProviderName = 'Microsoft-Windows-WHEA-Logger'
            StartTime    = $SinceUtc.ToLocalTime()
        }
        $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })
        foreach ($ev in $events) {
            if ($ev.Id -notin @(18, 19, 20, 46, 47)) { continue }
            $rawMsg = ''
            try {
                $mVal = Get-Prop $ev 'Message' $null
                if ($null -ne $mVal) { $rawMsg = [string]$mVal }
            } catch {}
            $xmlRaw = ''
            try { $xmlRaw = [string]$ev.ToXml() } catch {}
            $parsed = ConvertFrom-WheaEventXml -XmlText $xmlRaw -FallbackMessage $rawMsg
            $coreIdx = Convert-ApicIdToLogicalCore -ApicId $parsed.ApicId `
                -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap
            $tc = Get-Prop $ev 'TimeCreated' $null
            $timeUtcStr = if ($null -ne $tc) { ([DateTime]$tc).ToUniversalTime().ToString('O') } else { [DateTime]::UtcNow.ToString('O') }
            $results.Add([PSCustomObject]@{
                TimeUtc     = $timeUtcStr
                EventId     = [int]$ev.Id
                ApicId      = $parsed.ApicId
                LogicalCore = $coreIdx
                ErrorType   = $parsed.ErrorType
                ErrorSource = $parsed.ErrorSource
                Message     = ($rawMsg -replace '\r?\n', ' ').Trim()
            })
        }
    }
    catch {
        # No matching WHEA events throws an exception in Get-WinEvent on some builds; safe to ignore
    }
    return $results.ToArray()
}

function Get-CrashForensicsSince {
    param(
        [Parameter(Mandatory)][DateTime]$SinceUtc,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null
    )
    $whea = @(Get-WheaEventsSince -SinceUtc $SinceUtc -ThreadsPerCore $ThreadsPerCore `
        -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
    $bugchecks = [System.Collections.Generic.List[object]]::new()
    $unexpectedShutdowns = [System.Collections.Generic.List[object]]::new()
    $userCleanRestarts = [System.Collections.Generic.List[object]]::new()

    try {
        $sysEvents = @(Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            Id        = @(41, 6008, 1001, 1074)
            StartTime = $SinceUtc.ToLocalTime()
        } -ErrorAction SilentlyContinue | Where-Object { $null -ne $_ })

        foreach ($ev in $sysEvents) {
            $rawMsg = ''
            try {
                $mVal = Get-Prop $ev 'Message' $null
                if ($null -ne $mVal) { $rawMsg = [string]$mVal }
            } catch {}
            $tc = Get-Prop $ev 'TimeCreated' $null
            $timeUtcStr = if ($null -ne $tc) { ([DateTime]$tc).ToUniversalTime().ToString('O') } else { [DateTime]::UtcNow.ToString('O') }
            $provName = [string](Get-Prop $ev 'ProviderName' '')
            $summary = [PSCustomObject]@{
                TimeUtc  = $timeUtcStr
                EventId  = [int]$ev.Id
                Provider = $provName
                Message  = ($rawMsg -replace '\r?\n', ' ').Trim()
            }
            if ($ev.Id -eq 1001 -and $provName -match 'BugCheck|WER') {
                $bugchecks.Add($summary)
            }
            elseif (($ev.Id -eq 41 -and $provName -eq 'Microsoft-Windows-Kernel-Power') -or ($ev.Id -eq 6008 -and $provName -eq 'EventLog')) {
                $unexpectedShutdowns.Add($summary)
            }
            elseif ($ev.Id -eq 1074 -and $provName -match 'User32') {
                $userCleanRestarts.Add($summary)
            }
        }
    }
    catch { <# no events #> }

    $attributedCore = -1
    $wheaWithCore = $whea | Where-Object { $_.LogicalCore -ge 0 } | Select-Object -First 1
    if ($null -ne $wheaWithCore) {
        $attributedCore = $wheaWithCore.LogicalCore
    }

    return [PSCustomObject]@{
        WheaEvents          = @($whea)
        BugChecks           = $bugchecks.ToArray()
        UnexpectedShutdowns = $unexpectedShutdowns.ToArray()
        UserCleanRestarts   = $userCleanRestarts.ToArray()
        AttributedCore      = $attributedCore
        HasWhea             = (@($whea).Count -gt 0)
        HasCrashEvidence    = (@($whea).Count -gt 0 -or $bugchecks.Count -gt 0 -or $unexpectedShutdowns.Count -gt 0)
        HasUserCleanRestart = ($userCleanRestarts.Count -gt 0)
    }
}

function Stop-ProcessTreeSafe {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $Process.Kill($true)
            $Process.WaitForExit(5000) | Out-Null
        }
    }
    catch {
        try { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Wait-StressProcessWithWatchdog {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][int]$DurationSec,
        [Parameter(Mandatory)][DateTime]$StartUtc,
        [string]$Phase = '',
        [string]$TestName = '',
        [int[]]$TargetCores = @(),
        [string]$CoMapStr = '',
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [scriptblock]$LiveErrorCheck = $null,
        [switch]$ExpectNaturalExit
    )
    $pollSec = [Math]::Max(2, [int]$Config.Safety.watchdogPollIntervalSec)
    $maxTempC = if ($null -ne $EffectiveMaxTempC -and $EffectiveMaxTempC -gt 0) {
        [double]$EffectiveMaxTempC
    } else {
        [double]$Config.Safety.maxTempC
    }
    $maxHotPolls = [int]$Config.Safety.maxTempConsecutivePolls
    $hotPolls = 0

    $peakTemp = 0.0
    $tempSum = 0.0
    $tempSamples = 0
    $reportedSum = 0.0
    $effectiveSum = 0.0
    $stretchMin = 1.0
    $clockSamples = 0
    $vcoreSum = 0.0
    $vcoreSamples = 0

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastHbRefreshUtc = [DateTime]::MinValue
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $status = 'PASS'
    $reason = ''
    $wheaHit = @()
    $offendingCore = if ($TargetCores.Count -eq 1) { $TargetCores[0] } else { -1 }

    while ($true) {
        if (Test-Path $stopSentinel) {
            $status = 'USER_STOP'
            $reason = 'Graceful stop requested via stop.requested sentinel.'
            Stop-ProcessTreeSafe -Process $Process
            break
        }

        if ($Process.HasExited) {
            Start-Sleep -Milliseconds 250
            if ($LiveErrorCheck) {
                $errMsg = & $LiveErrorCheck
                if ($errMsg) {
                    $status = 'CALC_ERROR'
                    $reason = $errMsg
                    break
                }
            }
            if ($ExpectNaturalExit) {
                if ($Process.ExitCode -ne 0) {
                    $status = 'CALC_ERROR'
                    $reason = "Stress process exited prematurely with code $($Process.ExitCode)."
                }
                break
            }
            else {
                # Process wasn't supposed to exit before DurationSec
                if ($sw.Elapsed.TotalSeconds -lt ($DurationSec - 5) -or $Process.ExitCode -ne 0) {
                    $status = 'CALC_ERROR'
                    $reason = "Stress process exited unexpectedly at $([Math]::Round($sw.Elapsed.TotalSeconds,1))s with code $($Process.ExitCode)."
                }
                break
            }
        }

        if ($sw.Elapsed.TotalSeconds -ge $DurationSec) {
            break
        }

        # 1. Check live calculation error callback (Prime95 results.txt / y-cruncher log)
        if ($LiveErrorCheck) {
            $errMsg = & $LiveErrorCheck
            if ($errMsg) {
                $status = 'CALC_ERROR'
                $reason = $errMsg
                Stop-ProcessTreeSafe -Process $Process
                break
            }
        }

        # 2. Check WHEA-Logger events (Event ID 18/19/20/46/47) using exact hardware x2APIC map
        $whea = @(Get-WheaEventsSince -SinceUtc $StartUtc -ThreadsPerCore $ThreadsPerCore `
            -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
        if ($whea.Count -gt 0) {
            $status = 'WHEA_ERROR'
            $wheaHit = $whea
            if ($whea[0].LogicalCore -ge 0) { $offendingCore = $whea[0].LogicalCore }
            $reason = "WHEA Event ID $($whea[0].EventId) (APIC=$($whea[0].ApicId), Core=$offendingCore): $($whea[0].Message)"
            Stop-ProcessTreeSafe -Process $Process
            break
        }

        # 3. Poll SMU telemetry for thermal guardrail (max of Tctl, CCD0, CCD1) + effective clock / stretch tracking
        try {
            $tel = Get-SmuTelemetry -Config $Config -IntervalMs 250
            $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
            if ($null -ne $lat) {
                $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                if ($null -ne $tVal) {
                    $t = [double]$tVal
                    $tempSum += $t
                    $tempSamples++
                    if ($t -gt $peakTemp) { $peakTemp = $t }

                    if ($t -ge $maxTempC) {
                        $hotPolls++
                        if ($hotPolls -ge $maxHotPolls) {
                            $status = 'THERMAL_LIMIT'
                            $tctlRaw = Get-Prop $lat 'tctlC'
                            $ccd0Raw = Get-Prop $lat 'ccd0TempC'
                            $ccd1Raw = Get-Prop $lat 'ccd1TempC'
                            $sensorDetail = "Tctl=$(if ($null -ne $tctlRaw) { [Math]::Round([double]$tctlRaw,1) } else { 'n/a' })C"
                            if ($null -ne $ccd0Raw) { $sensorDetail += ", CCD0=$([Math]::Round([double]$ccd0Raw,1))C" }
                            if ($null -ne $ccd1Raw) { $sensorDetail += ", CCD1=$([Math]::Round([double]$ccd1Raw,1))C" }
                            $reason = "Die temperature reached $([Math]::Round($t,1))C ($sensorDetail >= cap ${maxTempC}C) for $hotPolls consecutive polls."
                            Stop-ProcessTreeSafe -Process $Process
                            break
                        }
                    }
                    else {
                        $hotPolls = 0
                    }
                }

                $vVal = Get-Prop $lat 'vcoreVidApproxV'
                if ($null -ne $vVal) {
                    $vcoreSum += [double]$vVal
                    $vcoreSamples++
                }

                # Average active clocks over target cores (or all cores if multi-core)
                $allCoreRows = @(Get-Prop $lat 'cores' @())
                $selectedCores = if ($TargetCores.Count -gt 0) {
                    @($allCoreRows | Where-Object { $TargetCores -contains [int](Get-Prop $_ 'logicalCore' -1) })
                } else {
                    $allCoreRows
                }
                if ($selectedCores.Count -gt 0) {
                    $repVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'reportedClockMhz' } | Where-Object { $null -ne $_ })
                    $rep = if ($repVals.Count -gt 0) { [double]($repVals | Measure-Object -Average).Average } else { 0.0 }
                    $effVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'activeClockMhz' } | Where-Object { $null -ne $_ })
                    $eff = if ($effVals.Count -gt 0) { [double]($effVals | Measure-Object -Average).Average } else { $rep }
                    $srVals = @($selectedCores | ForEach-Object { Get-Prop $_ 'stretchRatio' } | Where-Object { $null -ne $_ })
                    $sr = if ($srVals.Count -gt 0) { [double]($srVals | Measure-Object -Minimum).Minimum } else { 1.0 }

                    $reportedSum += $rep
                    $effectiveSum += $eff
                    $clockSamples++
                    if ($sr -lt $stretchMin) { $stretchMin = $sr }

                    Write-TelemetryRow -Config $Config -Phase $Phase -TestName $TestName `
                        -TargetCore ($TargetCores -join ';') -CoMapStr $CoMapStr `
                        -TctlC ([double]($tVal ?? 0.0)) -ReportedMhz $rep -EffectiveMhz $eff `
                        -StretchRatio $sr -VcoreV ([double]($vVal ?? 0.0))
                }
            }
        }
        catch {
            # Telemetry read failures must never crash the stress watchdog loop
        }

        if ((-not (Test-SmuSimulationActive)) -and (([DateTime]::UtcNow - $lastHbRefreshUtc).TotalSeconds -ge 15) -and (Get-Command Set-ActiveRunHeartbeat -ErrorAction SilentlyContinue)) {
            try {
                $hbStage = if ($TestName) { "$Phase - $TestName" } else { $Phase }
                Set-ActiveRunHeartbeat -Config $Config -ProfileName ([string](Get-Prop $Config 'ProfileName' '')) -Stage $hbStage
                $lastHbRefreshUtc = [DateTime]::UtcNow
            } catch {}
        }

        $remainingMs = [int](($DurationSec - $sw.Elapsed.TotalSeconds) * 1000)
        $sleepMs = [Math]::Min($pollSec * 1000, [Math]::Max(200, $remainingMs))
        Start-Sleep -Milliseconds $sleepMs
    }

    # Ensure process is stopped when duration completes
    if (-not $Process.HasExited) {
        Stop-ProcessTreeSafe -Process $Process
    }
    $sw.Stop()

    # Final post-stop WHEA check (catches errors raised during final burst/de-ramp)
    if ($status -eq 'PASS') {
        $finalWhea = @(Get-WheaEventsSince -SinceUtc $StartUtc -ThreadsPerCore $ThreadsPerCore `
            -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
        if ($finalWhea.Count -gt 0) {
            $status = 'WHEA_ERROR'
            $wheaHit = $finalWhea
            if ($finalWhea[0].LogicalCore -ge 0) { $offendingCore = $finalWhea[0].LogicalCore }
            $reason = "Post-run WHEA Event ID $($finalWhea[0].EventId) (APIC=$($finalWhea[0].ApicId), Core=$offendingCore)"
        }
    }

    return [PSCustomObject]@{
        Status          = $status
        Passed          = ($status -eq 'PASS')
        Reason          = $reason
        ElapsedSec      = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        OffendingCore   = $offendingCore
        WheaEvents      = $wheaHit
        PeakTempC       = [Math]::Round($peakTemp, 2)
        AvgTempC        = if ($tempSamples -gt 0) { [Math]::Round($tempSum / $tempSamples, 2) } else { 0.0 }
        AvgReportedMhz  = if ($clockSamples -gt 0) { [Math]::Round($reportedSum / $clockSamples, 1) } else { 0.0 }
        AvgEffectiveMhz = if ($clockSamples -gt 0) { [Math]::Round($effectiveSum / $clockSamples, 1) } else { 0.0 }
        MinStretchRatio = [Math]::Round($stretchMin, 4)
        AvgVcoreV       = if ($vcoreSamples -gt 0) { [Math]::Round($vcoreSum / $vcoreSamples, 4) } else { 0.0 }
    }
}

function Select-ClockStretchKnee {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CurvePoints,
        [Parameter(Mandatory)][int]$RoughLimit,
        [double]$MinStretchRatio = 0.965,
        [double]$PerfDropPct = 1.5
    )
    $sorted = @($CurvePoints | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Prop $_ 'co' 0) } -Descending)
    if ($sorted.Count -eq 0) {
        return [PSCustomObject]@{
            KneeCo      = $RoughLimit
            PeakScore   = 0.0
            TriggeredAt = $null
        }
    }
    $bestScore = 0.0
    $kneeCo = $RoughLimit
    $triggeredPt = $null
    $unstretchedDropThresh = [Math]::Max(3.5, $PerfDropPct * 2.2)

    for ($idx = 0; $idx -lt $sorted.Count; $idx++) {
        $pt = $sorted[$idx]
        $sc = [double](Get-Prop $pt 'scoreOpsPerSec' 0)
        $sr = [double](Get-Prop $pt 'stretchRatio' 1.0)
        $dropFromPeakPct = if ($bestScore -gt 0) { (($bestScore - $sc) / $bestScore) * 100.0 } else { 0.0 }

        # 1. Hardware APERF/MPERF clock stretching (< 0.965), OR mild ratio sag (< 0.980) paired with throughput drop (> 1.5%)
        $isHardwareStretched = ($sr -gt 0 -and $sr -lt $MinStretchRatio) -or ($sr -gt 0 -and $sr -lt 0.980 -and $dropFromPeakPct -gt $PerfDropPct)

        # 2. Pure throughput regression when APERF/MPERF shows NO stretching (ratio >= 0.980):
        #    Require >3.5% drop AND confirmation by the next more-negative point (if one exists) to ignore 1-sample OS jitter on flat-FMax X3D cores!
        $isConfirmedThroughputCollapse = $false
        if (-not $isHardwareStretched -and $dropFromPeakPct -gt $unstretchedDropThresh) {
            if ($idx -eq ($sorted.Count - 1)) {
                $isConfirmedThroughputCollapse = $true
            } else {
                $nextPt = $sorted[$idx + 1]
                $nextSc = [double](Get-Prop $nextPt 'scoreOpsPerSec' 0)
                $nextSr = [double](Get-Prop $nextPt 'stretchRatio' 1.0)
                $nextDrop = if ($bestScore -gt 0) { (($bestScore - $nextSc) / $bestScore) * 100.0 } else { 0.0 }
                if (($nextSr -gt 0 -and $nextSr -lt 0.980) -or ($nextDrop -gt $unstretchedDropThresh)) {
                    $isConfirmedThroughputCollapse = $true
                }
            }
        }

        if ($isHardwareStretched -or $isConfirmedThroughputCollapse) {
            $triggeredPt = [PSCustomObject]@{
                Co        = [int](Get-Prop $pt 'co' 0)
                Ratio     = $sr
                Score     = $sc
                PeakScore = $bestScore
            }
            break
        }

        if ($sc -ge $bestScore) { $bestScore = $sc }
        $kneeCo = [int](Get-Prop $pt 'co' 0)
    }

    return [PSCustomObject]@{
        KneeCo      = $kneeCo
        PeakScore   = $bestScore
        TriggeredAt = $triggeredPt
    }
}

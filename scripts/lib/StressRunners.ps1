#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-AffinityMaskForCores {
    param(
        [Parameter(Mandatory)][int[]]$Cores,
        [int]$ThreadsPerCore = 2,
        [bool]$UseSmt = $true
    )
    [uint64]$mask = 0
    foreach ($c in $Cores) {
        if ($UseSmt -and $ThreadsPerCore -ge 2) {
            for ($t = 0; $t -lt $ThreadsPerCore; $t++) {
                $mask = $mask -bor ([uint64]1 -shl ($c * $ThreadsPerCore + $t))
            }
        }
        else {
            $mask = $mask -bor ([uint64]1 -shl ($c * $ThreadsPerCore))
        }
    }
    return $mask
}

function Get-LogicalThreadsForCores {
    param(
        [Parameter(Mandatory)][int[]]$Cores,
        [int]$ThreadsPerCore = 2,
        [bool]$UseSmt = $true
    )
    $threads = [System.Collections.Generic.List[int]]::new()
    foreach ($c in $Cores) {
        if ($UseSmt -and $ThreadsPerCore -ge 2) {
            for ($t = 0; $t -lt $ThreadsPerCore; $t++) { $threads.Add($c * $ThreadsPerCore + $t) }
        }
        else {
            $threads.Add($c * $ThreadsPerCore)
        }
    }
    return ,$threads.ToArray()
}

function Invoke-SimulatedStressOutcome {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$TestName,
        [int[]]$TargetCores,
        [bool]$IsCombined = $false,
        [int]$SensitivityBias = 0,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [string]$Phase = ''
    )
    $s = Get-SmuSimulationState
    $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
    $maxDieTemp = Get-MaxDieTempC -TelemetryLatest $tel.latest
    $peakTemp = if ($null -ne $maxDieTemp) { [double]$maxDieTemp } else { [double]$tel.latest.tctlC }

    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    if (Test-Path $stopSentinel) {
        return [PSCustomObject]@{
            Status          = 'USER_STOP'
            Passed          = $false
            Reason          = '[SIM] Graceful stop requested via stop.requested sentinel.'
            ElapsedSec      = 0.1
            OffendingCore   = -1
            WheaEvents      = @()
            PeakTempC       = $peakTemp
            AvgTempC        = $peakTemp
            AvgReportedMhz  = 4750.0
            AvgEffectiveMhz = 4720.0
            MinStretchRatio = 0.99
            AvgVcoreV       = $tel.latest.vcoreVidApproxV
        }
    }

    $maxTempC = if ($null -ne $EffectiveMaxTempC -and $EffectiveMaxTempC -gt 0) {
        [double]$EffectiveMaxTempC
    } else {
        [double]$Config.Safety.maxTempC
    }
    $pptStepEnabled = [bool](Get-Prop $Config.Safety 'enableThermalPptStepDown' $false)
    $emergMargin = [double](Get-Prop $Config.Safety 'emergencyThermalAbortMarginC' 4.0)
    $abortTempC = if ($pptStepEnabled -or $Phase -eq 'Phase0_Baseline' -or $Phase -eq 'Phase1_PboEnvelope') {
        $maxTempC
    } else {
        $maxTempC + [Math]::Max(1.5, $emergMargin)
    }

    if ($peakTemp -ge $abortTempC) {
        return [PSCustomObject]@{
            Status          = 'THERMAL_LIMIT'
            Passed          = $false
            Reason          = "[SIM] Die temperature exceeded abort cap (${peakTemp}C >= ${abortTempC}C; Tctl limit ${maxTempC}C)"
            ElapsedSec      = 1.0
            OffendingCore   = -1
            WheaEvents      = @()
            PeakTempC       = $peakTemp
            AvgTempC        = $peakTemp
            AvgReportedMhz  = 4750.0
            AvgEffectiveMhz = 4720.0
            MinStretchRatio = 0.99
            AvgVcoreV       = $tel.latest.vcoreVidApproxV
        }
    }

    # Zen 5 Curve Shaper simulation stability check
    if ($s.ArchGeneration -eq 'Zen5' -and $null -ne (Get-Prop $s 'CurrentCurveShaper' $null)) {
        $csMed  = $s.CurrentCurveShaper['Med']
        $csHigh = $s.CurrentCurveShaper['High']
        $csMax  = $s.CurrentCurveShaper['Max']
        $csMedMin  = if ($null -ne $csMed) { [Math]::Min([int]$csMed['med'], [int]$csMed['high']) } else { 0 }
        $csHighMin = [Math]::Min([int]$csHigh['med'], [int]$csHigh['high'])
        $csMaxMin  = [Math]::Min([int]$csMax['med'], [int]$csMax['high'])
        $trueMedLim  = [int](Get-Prop $s 'TrueCurveShaperMedLimit' -12)
        $trueHighLim = [int](Get-Prop $s 'TrueCurveShaperHighLimit' -9)
        $trueMaxLim  = [int](Get-Prop $s 'TrueCurveShaperMaxLimit' -6)

        if ($IsCombined -and $csMedMin -lt $trueMedLim) {
            return [PSCustomObject]@{
                Status          = 'CALC_ERROR'
                Passed          = $false
                Reason          = "[SIM] Zen 5 Curve Shaper Med-freq band unstable (med=$($csMed['med']), high=$($csMed['high']) < limit $trueMedLim) during $TestName"
                ElapsedSec      = 0.5
                OffendingCore   = -1
                WheaEvents      = @()
                PeakTempC       = $peakTemp
                AvgTempC        = $peakTemp
                AvgReportedMhz  = 4900.0
                AvgEffectiveMhz = 4870.0
                MinStretchRatio = 0.99
                AvgVcoreV       = $tel.latest.vcoreVidApproxV
            }
        }
        if ($IsCombined -and $csHighMin -lt $trueHighLim) {
            return [PSCustomObject]@{
                Status          = 'CALC_ERROR'
                Passed          = $false
                Reason          = "[SIM] Zen 5 Curve Shaper High-freq band unstable (med=$($csHigh['med']), high=$($csHigh['high']) < limit $trueHighLim) during $TestName"
                ElapsedSec      = 0.5
                OffendingCore   = -1
                WheaEvents      = @()
                PeakTempC       = $peakTemp
                AvgTempC        = $peakTemp
                AvgReportedMhz  = 4900.0
                AvgEffectiveMhz = 4870.0
                MinStretchRatio = 0.99
                AvgVcoreV       = $tel.latest.vcoreVidApproxV
            }
        }
        if ((-not $IsCombined) -and $csMaxMin -lt $trueMaxLim) {
            $csOffCore = if ($TargetCores.Count -eq 1) { $TargetCores[0] } else { -1 }
            return [PSCustomObject]@{
                Status          = 'CALC_ERROR'
                Passed          = $false
                Reason          = "[SIM] Zen 5 Curve Shaper Max-freq band unstable (med=$($csMax['med']), high=$($csMax['high']) < limit $trueMaxLim) during $TestName"
                ElapsedSec      = 0.5
                OffendingCore   = $csOffCore
                WheaEvents      = @()
                PeakTempC       = $peakTemp
                AvgTempC        = $peakTemp
                AvgReportedMhz  = 4900.0
                AvgEffectiveMhz = 4870.0
                MinStretchRatio = 0.99
                AvgVcoreV       = $tel.latest.vcoreVidApproxV
            }
        }
    }

    $simCliffLimits = Get-Prop $s 'CliffWakeLimits' $null
    foreach ($c in $TargetCores) {
        $co = [int]$s.CurrentOffsets["$c"]
        $limit = $s.TrueCrashLimits[$c] + $SensitivityBias
        if ($IsCombined) {
            $limit += $s.CombinedPenalty[$c]
        }
        if ($TestName -eq 'TransientCliffDrop' -and $null -ne $simCliffLimits -and $c -lt $simCliffLimits.Count -and $null -ne $simCliffLimits[$c]) {
            $limit = [Math]::Max($limit, [int]$simCliffLimits[$c])
        }
        if ($co -lt $limit) {
            $coreApics = Get-Prop $s 'CoreApicIds' $null
            $coreApicsArr = if ($null -ne $coreApics) { @($coreApics) } else { @() }
            $cApics = if ($c -lt $coreApicsArr.Count -and $null -ne $coreApicsArr[$c]) { @($coreApicsArr[$c] | Where-Object { $null -ne $_ }) } else { @() }
            $simApic = if ($cApics.Count -gt 0) {
                [int]$cApics[0]
            } else {
                $c * [Math]::Max(1, [int](Get-Prop $s 'ThreadsPerCore' 2))
            }

            # Simulate a realistic hard-crash reboot or WHEA/calc error
            $isHard = ($c -eq $s.SimulateHardCrashCore -and $co -le $s.SimulateHardCrashAtOrBelow)
            if ($isHard) {
                $s.HardCrashCount++
                return [PSCustomObject]@{
                    Status          = 'HARD_CRASH'
                    Passed          = $false
                    Reason          = "[SIM] Sudden reboot / WHEA 18 on core $c at CO $co (true limit $limit)"
                    ElapsedSec      = 0.5
                    OffendingCore   = $c
                    WheaEvents      = @([PSCustomObject]@{ EventId = 18; ApicId = $simApic; LogicalCore = $c })
                    PeakTempC       = $peakTemp
                    AvgTempC        = $peakTemp
                    AvgReportedMhz  = 4900.0
                    AvgEffectiveMhz = 4870.0
                    MinStretchRatio = 0.99
                    AvgVcoreV       = $tel.latest.vcoreVidApproxV
                }
            }
            $st = if (($c % 2) -eq 0) { 'CALC_ERROR' } else { 'WHEA_ERROR' }
            return [PSCustomObject]@{
                Status          = $st
                Passed          = $false
                Reason          = "[SIM] $st on core $c at CO $co (true limit $limit) during $TestName"
                ElapsedSec      = 0.5
                OffendingCore   = $c
                WheaEvents      = if ($st -eq 'WHEA_ERROR') { @([PSCustomObject]@{ EventId = 19; ApicId = $simApic; LogicalCore = $c }) } else { @() }
                PeakTempC       = $peakTemp
                AvgTempC        = $peakTemp
                AvgReportedMhz  = 4900.0
                AvgEffectiveMhz = 4870.0
                MinStretchRatio = 0.99
                AvgVcoreV       = $tel.latest.vcoreVidApproxV
            }
        }
    }

    $sel = $tel.latest.cores | Where-Object { $TargetCores -contains [int]$_.logicalCore }
    $rep = if ($sel) { ($sel | Measure-Object -Property reportedClockMhz -Average).Average } else { 4850.0 }
    $eff = if ($sel) { ($sel | Measure-Object -Property activeClockMhz -Average).Average } else { 4830.0 }
    $sr  = if ($sel) { ($sel | Measure-Object -Property stretchRatio -Minimum).Minimum } else { 0.995 }

    return [PSCustomObject]@{
        Status          = 'PASS'
        Passed          = $true
        Reason          = ''
        ElapsedSec      = 0.5
        OffendingCore   = -1
        WheaEvents      = @()
        PeakTempC       = $peakTemp
        AvgTempC        = $peakTemp
        AvgReportedMhz  = [Math]::Round($rep, 1)
        AvgEffectiveMhz = [Math]::Round($eff, 1)
        MinStretchRatio = [Math]::Round($sr, 4)
        AvgVcoreV       = $tel.latest.vcoreVidApproxV
    }
}

function Remove-AnsiEscapeCodes {
    param([AllowNull()][AllowEmptyString()][string]$Text = '')
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [regex]::Replace($Text, '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
}

function Get-YCruncherFailingSubtest {
    param([AllowNull()][AllowEmptyString()][string]$Text = '')
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }

    $clean = Remove-AnsiEscapeCodes -Text $Text
    $subtests = @('VT3', 'BKT', 'N63', 'BBP', 'VST', 'C17', 'SFTv4', 'SFT', 'SNT', 'SVT', 'N64', 'N32', 'HNT', 'FFTv4', 'FFT')
    $canon = @{}
    foreach ($st in $subtests) { $canon[$st.ToLowerInvariant()] = $st }
    $alt = ($subtests | ForEach-Object { [regex]::Escape($_) }) -join '|'

    $failLineRe = "(?i)(?:Test\s+Failed|Failed\s+Test|Error\(s\)\s+(?:detected\s+|encountered\s+)?in(?:\s+test)?|Failure\s+in)[:\s-]+\b($alt)\b"
    $activeRe   = "(?i)^\s*(?:\[?(?:\d{4}-\d{2}-\d{2}\s+)?\d{2}:\d{2}:\d{2}(?:\.\d+)?\]?\s+)?(?:Running|Starting|Executing|Test(?:\s+#?\d+)?)\b[^`"\n]*?[:\-\s]\b($alt)\b"
    $menuRowRe  = "(?i)^\s*\d+\s+($alt)\b"
    $rowRe      = "(?i)^\s*($alt)\b\s*(?:\||-\s+[A-Za-z]|\(\d|\s+(?:Running|Starting|Failed|Fail|Pass))"
    $tokenRe    = "(?i)\b($alt)\b"
    $zeroFailRe = '(?i)\b(?:0\s+fail(?:ed|ures?)?|fail(?:ed|ures?)?\s*[:=\s]\s*0)\b'
    $errRe      = '(?i)Coefficient is too large|Hardware Error|Hardware Failure|Logical Error|Computation failed|AlgorithmFailedException|StressTestFailedException|Checksum Mismatch|Exception|Mismatch|CORRUPTION|Error\(s\) Detected|Error\(s\) encountered|Stopping test'

    $activeSub = ''
    $lastSeenActive = ''
    foreach ($rawLine in ($clean -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if (($line.StartsWith('"') -and $line.EndsWith('"')) -or ($line -match $menuRowRe)) { continue }

        if ($line -match $failLineRe) {
            $k = $Matches[1].ToLowerInvariant()
            if ($canon.ContainsKey($k)) { return $canon[$k] }
        }

        if ($line -match $activeRe) {
            $k = $Matches[1].ToLowerInvariant()
            if ($canon.ContainsKey($k)) {
                $activeSub = $canon[$k]
                $lastSeenActive = $activeSub
            }
        }
        elseif ($line -match $rowRe) {
            $k = $Matches[1].ToLowerInvariant()
            if ($canon.ContainsKey($k)) {
                $activeSub = $canon[$k]
                $lastSeenActive = $activeSub
            }
        }

        if ($line -match $errRe) {
            if ($line -match $tokenRe) {
                $k = $Matches[1].ToLowerInvariant()
                if ($canon.ContainsKey($k)) { return $canon[$k] }
            }
            if (-not [string]::IsNullOrWhiteSpace($activeSub)) { return $activeSub }
        }

        if (-not [string]::IsNullOrWhiteSpace($activeSub)) {
            $scrubbed = [regex]::Replace($line, $zeroFailRe, '')
            if ($scrubbed -match '(?i)\bFAIL(?:ED|URE)?\b') {
                return $activeSub
            }
        }
    }

    return $lastSeenActive
}

function Resolve-YCruncherBinaryPath {
    param(
        [Parameter(Mandatory)]$Config,
        [ValidateSet('Kagari', 'Kizuna', 'Komari', 'Auto')]
        [string]$BinaryProfile = 'Auto',
        [string]$ArchGeneration = ''
    )
    $pathsObj = Get-Prop $Config 'Paths' $null
    $binDir = [string](Get-Prop $pathsObj 'YCruncherBin' '')
    $fallbackExe = [string](Get-Prop $pathsObj 'YCruncherExe' '')
    $komariExe = if (-not [string]::IsNullOrWhiteSpace($binDir)) { Join-Path $binDir '24-ZN5 ~ Komari.exe' } else { '' }
    $kizunaExe = if (-not [string]::IsNullOrWhiteSpace($binDir)) { Join-Path $binDir '22-ZN4 ~ Kizuna.exe' } else { '' }
    $kagariExe = if (-not [string]::IsNullOrWhiteSpace($binDir)) { Join-Path $binDir '19-ZN2 ~ Kagari.exe' } else { '' }

    $effArch = $ArchGeneration
    if ([string]::IsNullOrWhiteSpace($effArch)) {
        $effArch = [string](Get-Prop $Config 'ArchGeneration' (Get-Prop (Get-Prop $Config 'Hardware' $null) 'archGeneration' ''))
    }

    switch ($BinaryProfile) {
        'Kagari' {
            if (-not [string]::IsNullOrWhiteSpace($kagariExe) -and (Test-Path -Path $kagariExe)) { return $kagariExe }
            return $fallbackExe
        }
        'Kizuna' {
            if (-not [string]::IsNullOrWhiteSpace($kizunaExe) -and (Test-Path -Path $kizunaExe)) { return $kizunaExe }
            return $fallbackExe
        }
        'Komari' {
            if (-not [string]::IsNullOrWhiteSpace($komariExe) -and (Test-Path -Path $komariExe)) { return $komariExe }
            if (-not [string]::IsNullOrWhiteSpace($kizunaExe) -and (Test-Path -Path $kizunaExe)) { return $kizunaExe }
            return $fallbackExe
        }
        default {
            # 'Auto': Prefer 24-ZN5 ~ Komari.exe on Zen 5 (or when ArchGeneration is unspecified and Komari exists),
            # falling back to 22-ZN4 ~ Kizuna.exe -> y-cruncher.exe.
            $preferKomari = ([string]::IsNullOrWhiteSpace($effArch) -or ($effArch -ieq 'Zen5'))
            if ($preferKomari -and (-not [string]::IsNullOrWhiteSpace($komariExe)) -and (Test-Path -Path $komariExe)) {
                return $komariExe
            }
            if (-not [string]::IsNullOrWhiteSpace($kizunaExe) -and (Test-Path -Path $kizunaExe)) {
                return $kizunaExe
            }
            return $fallbackExe
        }
    }
}

function Invoke-YCruncherStress {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int[]]$TargetCores,
        [Parameter(Mandatory)][int]$DurationSec,
        [ValidateSet('Kagari', 'Kizuna', 'Komari', 'Auto')]
        [string]$BinaryProfile = 'Auto',
        [string[]]$Tests = @('VT3', 'BKT', 'N63', 'BBP'),
        [int]$MemoryMB = 512,
        [bool]$UseSmt = $true,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [string]$Phase = '',
        [string]$CoMapStr = '',
        [bool]$IsCombined = $false,
        [switch]$UseFmaxSoftLanding,
        [scriptblock]$BeforeProcessTerminate = $null,
        $C0HandoffScope = $null,
        [string]$ArchGeneration = '',
        [switch]$ShortBisectFloor
    )
    if (Test-SmuSimulationActive) {
        if ($null -ne $C0HandoffScope) {
            Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
        }
        $bias = if ($BinaryProfile -eq 'Kagari') { 0 } else { 1 }
        $simOut = Invoke-SimulatedStressOutcome -Config $Config -TestName "yCruncher-$BinaryProfile" `
            -TargetCores $TargetCores -IsCombined $IsCombined -SensitivityBias $bias `
            -EffectiveMaxTempC $EffectiveMaxTempC -Phase $Phase
        if ($null -eq $simOut.PSObject.Properties['FailedSubtest']) {
            $simOut | Add-Member -NotePropertyName 'FailedSubtest' -NotePropertyValue '' -Force
        }
        if ($null -ne $C0HandoffScope) {
            Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
        }
        if ($null -ne $BeforeProcessTerminate) {
            try { & $BeforeProcessTerminate } catch {}
        }
        return $simOut
    }

    $exePath = Resolve-YCruncherBinaryPath -Config $Config -BinaryProfile $BinaryProfile -ArchGeneration $ArchGeneration
    if (-not (Test-Path $exePath)) {
        throw "y-cruncher executable not found at '$exePath'. Run Setup-Environment.ps1 first."
    }

    $workDir = Join-Path $Config.Paths.WorkDir 'ycruncher'
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null
    $cfgPath = Join-Path $workDir 'stress_run.cfg'
    $stdoutLog = Join-Path $workDir 'stdout.log'
    $stderrLog = Join-Path $workDir 'stderr.log'
    Remove-Item $stdoutLog, $stderrLog -Force -ErrorAction SilentlyContinue

    [int[]]$logicalThreads = Get-LogicalThreadsForCores -Cores $TargetCores -ThreadsPerCore $ThreadsPerCore -UseSmt $UseSmt
    $effectiveTests = @($Tests)
    if ($ShortBisectFloor) {
        $maxTestsForDuration = [Math]::Max(1, [int][Math]::Floor($DurationSec / 4))
        if ($effectiveTests.Count -gt $maxTestsForDuration) {
            $effectiveTests = @($effectiveTests | Select-Object -First $maxTestsForDuration)
        }
        $perTestSec = [Math]::Max(4, [int][Math]::Floor($DurationSec / [Math]::Max(1, $effectiveTests.Count)))
    }
    else {
        $maxTestsForDuration = [Math]::Max(1, [int][Math]::Floor($DurationSec / 8))
        if ($effectiveTests.Count -gt $maxTestsForDuration) {
            $effectiveTests = @($effectiveTests | Select-Object -First $maxTestsForDuration)
        }
        $perTestSec = [Math]::Max(8, [int][Math]::Floor($DurationSec / [Math]::Max(1, $effectiveTests.Count)))
    }
    $totalMemBytes = [int64]$MemoryMB * 1024L * 1024L
    $testsBlock = ($effectiveTests | ForEach-Object { "            `"$_`"" }) -join "`n"
    $coresBlock = ($logicalThreads -join ' ')

    $effectiveBeforeTerminate = if ($null -ne $C0HandoffScope -or $null -ne $BeforeProcessTerminate) {
        $scopeRefYc = $C0HandoffScope
        $userHookYc = $BeforeProcessTerminate
        {
            if ($null -ne $scopeRefYc) {
                try { Resume-C0WarmHandoffScope -Scope $scopeRefYc -SettleMs 20 } catch {}
            }
            if ($null -ne $userHookYc) {
                try { & $userHookYc } catch {}
            }
        }.GetNewClosure()
    } else {
        $null
    }
    $useControlledStop = ($null -ne $effectiveBeforeTerminate) -and ($UseFmaxSoftLanding -or $null -ne $C0HandoffScope)
    $cfgSecondsTotal = if ($useControlledStop) { $DurationSec + 5 } else { $DurationSec }
    $cfgContent = @"
{
    Action : "StressTest"
    StressTest : {
        AllocateLocally : "true"
        LogicalCores : [$coresBlock]
        TotalMemory : $totalMemBytes
        SecondsPerTest : $perTestSec
        SecondsTotal : $cfgSecondsTotal
        StopOnError : "true"
        Tests : [
$testsBlock
        ]
    }
}
"@
    Set-Content -Path $cfgPath -Value $cfgContent -Encoding ascii

    if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
        try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 } catch {}
    }

    $startUtc = [DateTime]::UtcNow
    $argList = @('pause:-2', 'skip-warnings', 'priority:0', 'config', "`"$cfgPath`"")
    $proc = Start-Process -FilePath $exePath -ArgumentList $argList `
        -WorkingDirectory (Split-Path -Path $exePath -Parent) `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -NoNewWindow -PassThru

    $readSharedText = {
        param([string]$p)
        if (-not (Test-Path $p)) { return '' }
        try {
            $fs = [System.IO.FileStream]::new($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $sr = [System.IO.StreamReader]::new($fs)
                return $sr.ReadToEnd()
            }
            finally { $fs.Dispose() }
        }
        catch { return '' }
    }

    $errorPatterns = 'Coefficient is too large|Hardware Error|Hardware Failure|Logical Error|Computation failed|AlgorithmFailedException|StressTestFailedException|Checksum Mismatch|Exception|Mismatch|CORRUPTION|Error\(s\) Detected|Error\(s\) encountered|Stopping test'
    $liveCheck = {
        $rawTxt = (& $readSharedText $stdoutLog) + "`n" + (& $readSharedText $stderrLog)
        $txt = Remove-AnsiEscapeCodes -Text $rawTxt
        if ($txt -match $errorPatterns) {
            $m = ($txt -split "`r?`n" | Where-Object { $_ -match $errorPatterns } | Select-Object -First 1)
            $detSub = Get-YCruncherFailingSubtest -Text $txt
            if (-not [string]::IsNullOrWhiteSpace($detSub)) {
                return "y-cruncher [$detSub] reported error: $m"
            }
            return "y-cruncher reported error: $m"
        }
        return $null
    }

    try {
        if ($null -ne $C0HandoffScope) {
            $swHoldYc = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swHoldYc.ElapsedMilliseconds -lt 200 -and (-not $proc.HasExited)) {
                Start-Sleep -Milliseconds 25
            }
            if (-not $proc.HasExited) {
                Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
            }
        }

        if ($useControlledStop) {
            $result = Wait-StressProcessWithWatchdog -Config $Config -Process $proc `
                -DurationSec $DurationSec -StartUtc $startUtc `
                -Phase $Phase -TestName "yCruncher-$BinaryProfile($($effectiveTests -join '+'))" `
                -TargetCores $TargetCores -CoMapStr $CoMapStr `
                -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores `
                -ApicToCoreMap $ApicToCoreMap -EffectiveMaxTempC $EffectiveMaxTempC `
                -LiveErrorCheck $liveCheck -BeforeProcessTerminate $effectiveBeforeTerminate
        }
        else {
            $result = Wait-StressProcessWithWatchdog -Config $Config -Process $proc `
                -DurationSec ($DurationSec + 15) -StartUtc $startUtc `
                -Phase $Phase -TestName "yCruncher-$BinaryProfile($($effectiveTests -join '+'))" `
                -TargetCores $TargetCores -CoMapStr $CoMapStr `
                -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores `
                -ApicToCoreMap $ApicToCoreMap -EffectiveMaxTempC $EffectiveMaxTempC `
                -LiveErrorCheck $liveCheck -ExpectNaturalExit -BeforeProcessTerminate $effectiveBeforeTerminate
        }
    }
    finally {
        if ($null -ne $C0HandoffScope -and $C0HandoffScope.Suspended) {
            $settleYc = if (-not $proc.HasExited) { 20 } else { 0 }
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs $settleYc } catch {}
        }
        Stop-ProcessTreeSafe -Process $proc
        $proc.Dispose()
    }

    $failedSubtest = ''
    if ($null -ne $result -and (-not $result.Passed)) {
        $finalOutTxt = (& $readSharedText $stdoutLog) + "`n" + (& $readSharedText $stderrLog)
        $failedSubtest = Get-YCruncherFailingSubtest -Text $finalOutTxt
        if (-not [string]::IsNullOrWhiteSpace($failedSubtest)) {
            $curReason = [string](Get-Prop $result 'Reason' '')
            if ($curReason -notmatch "\b$([regex]::Escape($failedSubtest))\b") {
                $result.Reason = if ([string]::IsNullOrWhiteSpace($curReason)) {
                    "y-cruncher [$failedSubtest] failed"
                } else {
                    "$curReason [subtest: $failedSubtest]"
                }
            }
        }
    }
    if ($null -ne $result) {
        $result | Add-Member -NotePropertyName 'FailedSubtest' -NotePropertyValue $failedSubtest -Force
    }

    return $result
}

function Invoke-Prime95Stress {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int[]]$TargetCores,
        [Parameter(Mandatory)][int]$DurationSec,
        [ValidateSet('SSE_Huge', 'SSE_Large', 'AVX2_Small', 'AVX2_720K', 'Blend_AllCore')]
        [string]$Preset = 'SSE_Huge',
        [bool]$UseSmt = $true,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [string]$Phase = '',
        [string]$CoMapStr = '',
        [bool]$IsCombined = $false,
        [scriptblock]$BeforeProcessTerminate = $null,
        $C0HandoffScope = $null
    )
    if (Test-SmuSimulationActive) {
        if ($null -ne $C0HandoffScope) {
            Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
        }
        $bias = if ($Preset -like 'SSE*') { 0 } else { 1 }
        $simOutP95 = Invoke-SimulatedStressOutcome -Config $Config -TestName "Prime95-$Preset" `
            -TargetCores $TargetCores -IsCombined $IsCombined -SensitivityBias $bias `
            -EffectiveMaxTempC $EffectiveMaxTempC -Phase $Phase
        if ($null -ne $C0HandoffScope) {
            Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
        }
        if ($null -ne $BeforeProcessTerminate) {
            try { & $BeforeProcessTerminate } catch {}
        }
        return $simOutP95
    }

    $srcExe = $Config.Paths.Prime95Exe
    if (-not (Test-Path $srcExe)) {
        throw "prime95.exe not found at '$srcExe'. Run Setup-Environment.ps1 first."
    }

    # Copy Prime95 into an isolated working dir so we NEVER overwrite user's vendor/Downloads copy
    $workDir = Join-Path $Config.Paths.WorkDir 'prime95'
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null
    $workExe = Join-Path $workDir 'prime95.exe'
    if (-not (Test-Path $workExe)) {
        Copy-Item -Path (Join-Path (Split-Path $srcExe -Parent) '*') -Destination $workDir -Force
    }

    $resultsFile = Join-Path $workDir 'results.txt'
    Remove-Item $resultsFile -Force -ErrorAction SilentlyContinue

    [int[]]$logicalThreads = Get-LogicalThreadsForCores -Cores $TargetCores -ThreadsPerCore $ThreadsPerCore -UseSmt $UseSmt
    $threadCount = $logicalThreads.Count
    $mask = Get-AffinityMaskForCores -Cores $TargetCores -ThreadsPerCore $ThreadsPerCore -UseSmt $UseSmt
    $maskHex = '0x{0:X}' -f $mask

    $p = switch ($Preset) {
        'SSE_Huge'      { @{ Avx = 0; Avx2 = 0; Fma3 = 0; Avx512 = 0; MinFft = 4096; MaxFft = 32768; Mem = 1024 } }
        'SSE_Large'     { @{ Avx = 0; Avx2 = 0; Fma3 = 0; Avx512 = 0; MinFft = 128;  MaxFft = 4096;  Mem = 512  } }
        'AVX2_Small'    { @{ Avx = 1; Avx2 = 1; Fma3 = 1; Avx512 = 0; MinFft = 36;   MaxFft = 248;   Mem = 0    } }
        'AVX2_720K'     { @{ Avx = 1; Avx2 = 1; Fma3 = 1; Avx512 = 0; MinFft = 720;  MaxFft = 720;   Mem = 0    } }
        'Blend_AllCore' { @{ Avx = 1; Avx2 = 1; Fma3 = 1; Avx512 = 0; MinFft = 8;    MaxFft = 8192;  Mem = 4096 } }
    }

    $htFlag = if ($UseSmt -and $ThreadsPerCore -ge 2) { 1 } else { 0 }
    $localTxt = @"
V24OptionsConverted=1
WGUID_version=2
StressTester=1
UsePrimenet=0
MinTortureFFT=$($p.MinFft)
MaxTortureFFT=$($p.MaxFft)
TortureMem=$($p.Mem)
TortureTime=3
TortureWeak=0
TortureThreads=$threadCount
TortureHyperthreading=$htFlag
CpuSupportsAVX=$($p.Avx)
CpuSupportsAVX2=$($p.Avx2)
CpuSupportsFMA3=$($p.Fma3)
CpuSupportsAVX512F=$($p.Avx512)
"@
    $primeTxt = @"
V24OptionsConverted=1
StressTester=1
UsePrimenet=0
AskBeforeEnding=0
MergeWindows=12
NumCPUs=$threadCount
"@
    Set-Content -Path (Join-Path $workDir 'local.txt') -Value $localTxt -Encoding ascii
    Set-Content -Path (Join-Path $workDir 'prime.txt') -Value $primeTxt -Encoding ascii

    $startUtc = [DateTime]::UtcNow
    # Launch Prime95 through SmuCtl run-pinned so affinity is inherited from instruction 0
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Config.Paths.SmuCtlExe
    $psi.WorkingDirectory = $workDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($a in @('run-pinned', '--mask', $maskHex, '--cwd', $workDir, '--exe', $workExe, '--pass', '-t')) {
        $psi.ArgumentList.Add($a)
    }

    $effectiveBeforeTerminateP95 = if ($null -ne $C0HandoffScope -or $null -ne $BeforeProcessTerminate) {
        $scopeRefP95 = $C0HandoffScope
        $userHookP95 = $BeforeProcessTerminate
        {
            if ($null -ne $scopeRefP95) {
                try { Resume-C0WarmHandoffScope -Scope $scopeRefP95 -SettleMs 20 } catch {}
            }
            if ($null -ne $userHookP95) {
                try { & $userHookP95 } catch {}
            }
        }.GetNewClosure()
    } else {
        $null
    }

    if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
        try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 } catch {}
    }

    $proc = [System.Diagnostics.Process]::Start($psi)

    $liveCheck = {
        if (Test-Path $resultsFile) {
            $txt = ''
            try {
                $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
                $fs = [System.IO.FileStream]::new($resultsFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
                try {
                    $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                    try { $txt = $sr.ReadToEnd() } finally { $sr.Dispose() }
                } finally { $fs.Dispose() }
            } catch {}
            if ($txt -and $txt -match 'FATAL ERROR|Rounding was|HARDWARE FAILURE|ILLEGAL SUMOUT|Possible hardware failure') {
                $line = ($txt -split "`r?`n" | Where-Object { $_ -match 'FATAL ERROR|Rounding|HARDWARE FAILURE|ILLEGAL SUMOUT' } | Select-Object -First 1)
                return "Prime95 error in results.txt: $line"
            }
        }
        return $null
    }

    try {
        if ($null -ne $C0HandoffScope) {
            $swHoldP95 = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swHoldP95.ElapsedMilliseconds -lt 200 -and (-not $proc.HasExited)) {
                Start-Sleep -Milliseconds 25
            }
            if (-not $proc.HasExited) {
                Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
            }
        }

        $result = Wait-StressProcessWithWatchdog -Config $Config -Process $proc `
            -DurationSec $DurationSec -StartUtc $startUtc `
            -Phase $Phase -TestName "Prime95-$Preset" `
            -TargetCores $TargetCores -CoMapStr $CoMapStr `
            -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores `
            -ApicToCoreMap $ApicToCoreMap -EffectiveMaxTempC $EffectiveMaxTempC `
            -LiveErrorCheck $liveCheck -BeforeProcessTerminate $effectiveBeforeTerminateP95
    }
    finally {
        if ($null -ne $C0HandoffScope -and $C0HandoffScope.Suspended) {
            $settleP95 = if (-not $proc.HasExited) { 20 } else { 0 }
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs $settleP95 } catch {}
        }
        Stop-ProcessTreeSafe -Process $proc
        # Ensure prime95.exe child is definitely killed cleanly
        Get-Process -Name 'prime95' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $workExe } | Stop-Process -Force -ErrorAction SilentlyContinue
        $proc.Dispose()
    }

    return $result
}

function Invoke-PulseStress {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$TargetCore, # -1 = rotate/sync across all cores
        [Parameter(Mandatory)][int]$DurationSec,
        [ValidateSet('mixed', 'cliff')]
        [string]$Mode = 'mixed',
        [switch]$SyncDrop,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [string]$Phase = '',
        [string]$CoMapStr = '',
        [bool]$IsCombined = $false
    )
    $coresList = if ($TargetCore -lt 0) { @(0..($PhysicalCores - 1)) } else { @($TargetCore) }
    if (Test-SmuSimulationActive) {
        $simTestName = if ($Mode -eq 'cliff') { 'TransientCliffDrop' } else { 'TransientPulse' }
        $simBias = if ($Mode -eq 'cliff') { 1 } else { 0 }
        return Invoke-SimulatedStressOutcome -Config $Config -TestName $simTestName `
            -TargetCores $coresList -IsCombined $IsCombined -SensitivityBias $simBias `
            -EffectiveMaxTempC $EffectiveMaxTempC -Phase $Phase
    }

    $pulseThreads = [Math]::Max(1, [Math]::Min(2, $ThreadsPerCore))
    $startUtc = [DateTime]::UtcNow
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Config.Paths.SmuCtlExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $pulseArgs = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('pulse', '--core', "$TargetCore", '--duration-sec', "$DurationSec", '--threads', "$pulseThreads", '--mode', $Mode)) {
        $pulseArgs.Add($a)
    }
    if ($SyncDrop) {
        $pulseArgs.Add('--sync-drop')
    }
    foreach ($a in $pulseArgs) {
        $psi.ArgumentList.Add($a)
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $wdTestName = if ($Mode -eq 'cliff') { "PulseCliff(core=$TargetCore)" } else { "Pulse(core=$TargetCore)" }

    try {
        $result = Wait-StressProcessWithWatchdog -Config $Config -Process $proc `
            -DurationSec ($DurationSec + 20) -StartUtc $startUtc `
            -Phase $Phase -TestName $wdTestName `
            -TargetCores $coresList -CoMapStr $CoMapStr `
            -ThreadsPerCore $ThreadsPerCore -PhysicalCores $PhysicalCores `
            -ApicToCoreMap $ApicToCoreMap -EffectiveMaxTempC $EffectiveMaxTempC `
            -ExpectNaturalExit
    }
    finally {
        if (-not $proc.HasExited) { Stop-ProcessTreeSafe -Process $proc }
        $stdout = if ($stdoutTask.Wait(2000)) { $stdoutTask.Result } else { '' }
        $null = $stderrTask.Wait(1000)
        $proc.Dispose()
    }

    if ($result.Status -eq 'PASS' -and $stdout) {
        try {
            $j = $stdout | ConvertFrom-Json
            if (-not (Get-Prop $j 'ok' $false)) {
                $result.Status = 'CALC_ERROR'
                $result.Passed = $false
                $result.Reason = "Pulse checksum mismatch: $(Get-Prop $j 'firstError' 'unknown')"
            }
        }
        catch { <# ignore non-json tail #> }
    }

    return $result
}

function Invoke-CoreMicroBenchCanary {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$Core,
        [int]$DurationSec = 2,
        [int]$ThreadsPerCore = 2,
        [int]$PhysicalCores = 6,
        [System.Collections.IDictionary]$ApicToCoreMap = $null,
        [Nullable[double]]$EffectiveMaxTempC = $null,
        [string]$Phase = '',
        [string]$CoMapStr = '',
        [double]$BaselineOpsPerAperf = 0.0,
        [int]$Windows = 3,
        [double]$OpsPerAperfDropPct = 3.0,
        $C0HandoffScope = $null
    )
    $dur = [Math]::Max(1, $DurationSec)
    $winCount = [Math]::Max(1, [Math]::Min(5, $Windows))
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'

    if (Test-SmuSimulationActive) {
        if ($null -ne $C0HandoffScope) {
            Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
        }
        try {
        $s = Get-SmuSimulationState
        $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
        $maxDieTemp = Get-MaxDieTempC -TelemetryLatest $tel.latest
        $peakTemp = if ($null -ne $maxDieTemp) { [double]$maxDieTemp } else { [double]$tel.latest.tctlC }

        if (Test-Path $stopSentinel) {
            return [PSCustomObject]@{
                Status            = 'USER_STOP'
                Passed            = $false
                CanaryCaught      = $false
                Reason            = '[SIM] Graceful stop requested via stop.requested sentinel during pre-stress canary.'
                ElapsedSec        = 0.1
                OffendingCore     = -1
                WheaEvents        = @()
                PeakTempC         = $peakTemp
                AvgTempC          = $peakTemp
                AvgReportedMhz    = 4850.0
                AvgEffectiveMhz   = 4830.0
                MinStretchRatio   = 1.0
                AvgVcoreV         = $tel.latest.vcoreVidApproxV
                AperfClockMhz     = 4830.0
                OpsPerAperf       = 0.0
                WindowOpsPerAperf = @()
                StretchEval       = $null
            }
        }

        $maxTempC = if ($null -ne $EffectiveMaxTempC -and $EffectiveMaxTempC -gt 0) {
            [double]$EffectiveMaxTempC
        } else {
            [double]$Config.Safety.maxTempC
        }
        $pptStepEnabled = [bool](Get-Prop $Config.Safety 'enableThermalPptStepDown' $false)
        $emergMargin = [double](Get-Prop $Config.Safety 'emergencyThermalAbortMarginC' 4.0)
        $abortTempC = if ($pptStepEnabled -or $Phase -eq 'Phase0_Baseline' -or $Phase -eq 'Phase1_PboEnvelope') {
            $maxTempC
        } else {
            $maxTempC + [Math]::Max(1.5, $emergMargin)
        }
        if ($peakTemp -ge $abortTempC) {
            return [PSCustomObject]@{
                Status            = 'THERMAL_LIMIT'
                Passed            = $false
                CanaryCaught      = $false
                Reason            = "[SIM] Pre-stress canary die temperature exceeded abort cap (${peakTemp}C >= ${abortTempC}C; Tctl limit ${maxTempC}C)"
                ElapsedSec        = 0.2
                OffendingCore     = -1
                WheaEvents        = @()
                PeakTempC         = $peakTemp
                AvgTempC          = $peakTemp
                AvgReportedMhz    = 4850.0
                AvgEffectiveMhz   = 4830.0
                MinStretchRatio   = 1.0
                AvgVcoreV         = $tel.latest.vcoreVidApproxV
                AperfClockMhz     = 4830.0
                OpsPerAperf       = 0.0
                WindowOpsPerAperf = @()
                StretchEval       = $null
            }
        }

        $co = [int]$s.CurrentOffsets["$Core"]
        $trueLim = [int]$s.TrueCrashLimits[$Core]
        $kneeSim = if ($Core -lt $s.ClockStretchKnees.Count) { [int]$s.ClockStretchKnees[$Core] } else { $trueLim }
        $baseSimOpa = [Math]::Round(860.0 + ($Core * 2.5), 4)
        $stretchDropFactor = if ($co -lt $kneeSim) {
            [Math]::Max(0.70, 1.0 - (($kneeSim - $co) * 0.018))
        } else {
            1.0
        }
        $simOpa = [Math]::Round($baseSimOpa * $stretchDropFactor, 4)
        $simWins = [double[]]@(for ($wi = 0; $wi -lt $winCount; $wi++) { $simOpa })

        if ($co -le ($trueLim - 4)) {
            return [PSCustomObject]@{
                Status            = 'CALC_ERROR'
                Passed            = $false
                CanaryCaught      = $true
                Reason            = "[SIM] Pre-stress ${dur}s ALU/FPU canary caught gross instability on Core $Core at CO=$co (true limit $trueLim) before heavy load"
                ElapsedSec        = 0.2
                OffendingCore     = $Core
                WheaEvents        = @()
                PeakTempC         = $peakTemp
                AvgTempC          = $peakTemp
                AvgReportedMhz    = 4850.0
                AvgEffectiveMhz   = 4830.0
                MinStretchRatio   = 1.0
                AvgVcoreV         = $tel.latest.vcoreVidApproxV
                AperfClockMhz     = 4830.0
                OpsPerAperf       = $simOpa
                WindowOpsPerAperf = $simWins
                StretchEval       = $null
            }
        }

        $simStretchEval = if ($BaselineOpsPerAperf -gt 0.0) {
            Test-OpsPerAperfStretch -BaselineOpsPerAperf $BaselineOpsPerAperf -WindowOpsPerAperf $simWins `
                -MedianOpsPerAperf $simOpa -DropThresholdPct $OpsPerAperfDropPct
        } else { $null }
        if ($null -ne $simStretchEval -and $simStretchEval.Stretched) {
            return [PSCustomObject]@{
                Status            = 'CLOCK_STRETCH'
                Passed            = $false
                CanaryCaught      = $true
                Reason            = "[SIM] $($simStretchEval.Reason)"
                ElapsedSec        = 0.2
                OffendingCore     = $Core
                WheaEvents        = @()
                PeakTempC         = $peakTemp
                AvgTempC          = $peakTemp
                AvgReportedMhz    = 4850.0
                AvgEffectiveMhz   = [Math]::Round(4830.0 * $stretchDropFactor, 1)
                MinStretchRatio   = [Math]::Round($stretchDropFactor, 4)
                AvgVcoreV         = $tel.latest.vcoreVidApproxV
                AperfClockMhz     = [Math]::Round(4830.0 * $stretchDropFactor, 1)
                OpsPerAperf       = $simOpa
                WindowOpsPerAperf = $simWins
                StretchEval       = $simStretchEval
            }
        }

        return [PSCustomObject]@{
            Status            = 'PASS'
            Passed            = $true
            CanaryCaught      = $false
            Reason            = ''
            ElapsedSec        = 0.2
            OffendingCore     = -1
            WheaEvents        = @()
            PeakTempC         = $peakTemp
            AvgTempC          = $peakTemp
            AvgReportedMhz    = 4850.0
            AvgEffectiveMhz   = 4830.0
            MinStretchRatio   = 1.0
            AvgVcoreV         = $tel.latest.vcoreVidApproxV
            AperfClockMhz     = 4830.0
            OpsPerAperf       = $simOpa
            WindowOpsPerAperf = $simWins
            StretchEval       = $simStretchEval
        }
        }
        finally {
            if ($null -ne $C0HandoffScope) {
                Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
            }
        }
    }

    if (Test-Path $stopSentinel) {
        return [PSCustomObject]@{
            Status            = 'USER_STOP'
            Passed            = $false
            CanaryCaught      = $false
            Reason            = 'Graceful stop requested via stop.requested sentinel before pre-stress canary.'
            ElapsedSec        = 0.0
            OffendingCore     = -1
            WheaEvents        = @()
            PeakTempC         = 0.0
            AvgTempC          = 0.0
            AvgReportedMhz    = 0.0
            AvgEffectiveMhz   = 0.0
            MinStretchRatio   = 1.0
            AvgVcoreV         = 0.0
            AperfClockMhz     = 0.0
            OpsPerAperf       = 0.0
            WindowOpsPerAperf = @()
            StretchEval       = $null
        }
    }

    $preYield = Get-Session0DesktopYieldDecision
    if ($preYield.ShouldYield -or ($preYield.WaitForLogonBurst -and (-not $preYield.AutoLogon))) {
        return [PSCustomObject]@{
            Status            = 'DESKTOP_YIELD'
            Passed            = $false
            CanaryCaught      = $false
            Reason            = $preYield.Reason
            ElapsedSec        = 0.0
            OffendingCore     = -1
            WheaEvents        = @()
            PeakTempC         = 0.0
            AvgTempC          = 0.0
            AvgReportedMhz    = 0.0
            AvgEffectiveMhz   = 0.0
            MinStretchRatio   = 1.0
            AvgVcoreV         = 0.0
            AperfClockMhz     = 0.0
            OpsPerAperf       = 0.0
            WindowOpsPerAperf = @()
            StretchEval       = $null
        }
    }

    $tpc = [Math]::Max(1, [Math]::Min(2, $ThreadsPerCore))
    $invokeCanaryOnce = {
        $startUtcOnce = [DateTime]::UtcNow
        $holdEvCanary = if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped) -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $C0HandoffScope 'HoldEventName' '')))) {
            Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
            [string]$C0HandoffScope.HoldEventName
        } else { '' }
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $Config.Paths.SmuCtlExe
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        foreach ($a in @('bench', '--core', "$Core", '--duration-sec', "$dur", '--windows', "$winCount")) {
            $psi.ArgumentList.Add($a)
        }
        if (-not [string]::IsNullOrWhiteSpace($holdEvCanary)) {
            $psi.ArgumentList.Add('--hold-event')
            $psi.ArgumentList.Add($holdEvCanary)
        }

        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $timeoutSec = [Math]::Max(15, $dur + 12)
        $swOnce = [System.Diagnostics.Stopwatch]::StartNew()
        $stOnce = 'PASS'
        $rsnOnce = ''
        $caughtOnce = $false
        $offCoreOnce = -1
        $wheaOnce = @()
        $outText = ''
        $errText = ''
        $exitCode = -1
        $aperfMhzOnce = 0.0
        $opaOnce = 0.0
        $allContendedOnce = $false
        $winOpaList = [System.Collections.Generic.List[double]]::new()

        $stopCanaryWithHandoff = {
            if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
                try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 20 } catch {}
            }
            Stop-ProcessTreeSafe -Process $proc
        }

        try {
            while (-not $proc.HasExited) {
                if (Test-Path $stopSentinel) {
                    $stOnce = 'USER_STOP'
                    $rsnOnce = 'Graceful stop requested via stop.requested sentinel during pre-stress canary.'
                    & $stopCanaryWithHandoff
                    break
                }
                $yd = Get-Session0DesktopYieldDecision
                if ($yd.ShouldYield -or ($yd.WaitForLogonBurst -and (-not $yd.AutoLogon))) {
                    $stOnce = 'DESKTOP_YIELD'
                    $rsnOnce = $yd.Reason
                    & $stopCanaryWithHandoff
                    break
                }
                if ($swOnce.Elapsed.TotalSeconds -ge $timeoutSec) {
                    $stOnce = 'CALC_ERROR'
                    $caughtOnce = $true
                    $offCoreOnce = $Core
                    $rsnOnce = "Pre-stress ${dur}s ALU/FPU canary timed out after ${timeoutSec}s on Core $Core (possible soft hang)"
                    & $stopCanaryWithHandoff
                    break
                }
                Start-Sleep -Milliseconds 200
            }

            if ($stOnce -eq 'PASS' -and $proc.HasExited) {
                $exitCode = [int]$proc.ExitCode
                $outText = if ($outTask.Wait(2000)) { $outTask.Result } else { '' }
                $errText = if ($errTask.Wait(1000)) { $errTask.Result } else { '' }
            }
        }
        finally {
            $swOnce.Stop()
            $needsKillCanary = (-not $proc.HasExited)
            if ($needsKillCanary) {
                & $stopCanaryWithHandoff
            }
            $proc.Dispose()
            if ((-not $needsKillCanary) -and $null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
                try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 } catch {}
            }
        }

        if ($stOnce -eq 'PASS') {
            $whea = @(Get-WheaEventsSince -SinceUtc $startUtcOnce -ThreadsPerCore $tpc `
                -PhysicalCores $PhysicalCores -ApicToCoreMap $ApicToCoreMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
            if ($whea.Count -gt 0) {
                $stOnce = 'WHEA_ERROR'
                $caughtOnce = $true
                $wheaOnce = $whea
                $offCoreOnce = if ($whea[0].LogicalCore -ge 0) { $whea[0].LogicalCore } else { $Core }
                $rsnOnce = "Pre-stress canary WHEA Event ID $($whea[0].EventId) (APIC=$($whea[0].ApicId), Core=$offCoreOnce): $($whea[0].Message)"
            }
            else {
                $j = $null
                try {
                    if (-not [string]::IsNullOrWhiteSpace($outText)) {
                        $j = $outText.Trim() | ConvertFrom-Json -ErrorAction Stop
                    }
                } catch {}
                $jsonOk = ($null -ne $j) -and [bool](Get-Prop $j 'ok' $false)
                $checksumOk = ($null -ne $j) -and [bool](Get-Prop $j 'checksumValid' $false)
                if ($exitCode -ne 0 -or (-not $jsonOk) -or (-not $checksumOk)) {
                    $stOnce = 'CALC_ERROR'
                    $caughtOnce = $true
                    $offCoreOnce = $Core
                    $jErr = if ($null -ne $j) { [string](Get-Prop $j 'error' (Get-Prop $j 'message' '')) } else { '' }
                    if ([string]::IsNullOrWhiteSpace($jErr) -and (-not [string]::IsNullOrWhiteSpace($errText))) {
                        $jErr = $errText.Trim()
                    }
                    $detailSuffix = if ($jErr) { " ($jErr)" } else { '' }
                    $rsnOnce = "Pre-stress ${dur}s ALU/FPU canary failed on Core $Core (exit=$exitCode, ok=$jsonOk, checksumValid=$checksumOk)$detailSuffix"
                }
                else {
                    $aperfMhzOnce = [double](Get-Prop $j 'aperfClockMhz' 0.0)
                    $opaOnce = [double](Get-Prop $j 'opsPerAperf' 0.0)
                    $allContendedOnce = [bool](Get-Prop $j 'allWindowsContended' $false)
                    foreach ($wm in @(Get-Prop $j 'windowMetrics' @())) {
                        if ($null -eq $wm) { continue }
                        if ([bool](Get-Prop $wm 'contended' $false)) { continue }
                        $wOpa = [double](Get-Prop $wm 'opsPerAperf' 0.0)
                        if ($wOpa -gt 0.0) { $winOpaList.Add($wOpa) }
                    }
                }
            }
        }

        return [PSCustomObject]@{
            Status              = $stOnce
            CanaryCaught        = $caughtOnce
            Reason              = $rsnOnce
            ElapsedSec          = [Math]::Round($swOnce.Elapsed.TotalSeconds, 2)
            OffendingCore       = $offCoreOnce
            WheaEvents          = $wheaOnce
            AperfClockMhz       = $aperfMhzOnce
            OpsPerAperf         = $opaOnce
            WindowOpsPerAperf   = [double[]]$winOpaList.ToArray()
            AllWindowsContended = [bool]$allContendedOnce
        }
    }

    $run1 = & $invokeCanaryOnce
    $status = $run1.Status
    $reason = $run1.Reason
    $canaryCaught = $run1.CanaryCaught
    $offendingCore = $run1.OffendingCore
    $wheaHit = $run1.WheaEvents
    $totalElapsed = [double]$run1.ElapsedSec
    $aperfMhzOut = [double]$run1.AperfClockMhz
    $opaOut = [double]$run1.OpsPerAperf
    $winOpaOut = [double[]]$run1.WindowOpsPerAperf
    $allContendedOut = [bool]$run1.AllWindowsContended
    $stretchEval = $null

    if ($status -eq 'PASS' -and $BaselineOpsPerAperf -gt 0.0 -and (-not $allContendedOut)) {
        $stretchEval = Test-OpsPerAperfStretch -BaselineOpsPerAperf $BaselineOpsPerAperf `
            -WindowOpsPerAperf $winOpaOut -MedianOpsPerAperf $opaOut -DropThresholdPct $OpsPerAperfDropPct
        if ($stretchEval.Stretched) {
            # Confirmation re-probe across a fresh multi-window burst so transient Windows IRQ/background spikes never false-trip
            $run2 = & $invokeCanaryOnce
            $totalElapsed += [double]$run2.ElapsedSec
            if ($run2.Status -ne 'PASS') {
                $status = $run2.Status
                $reason = $run2.Reason
                $canaryCaught = $run2.CanaryCaught
                $offendingCore = $run2.OffendingCore
                $wheaHit = $run2.WheaEvents
            }
            elseif (-not [bool]$run2.AllWindowsContended) {
                $eval2 = Test-OpsPerAperfStretch -BaselineOpsPerAperf $BaselineOpsPerAperf `
                    -WindowOpsPerAperf $run2.WindowOpsPerAperf -MedianOpsPerAperf $run2.OpsPerAperf -DropThresholdPct $OpsPerAperfDropPct
                $stretchEval = $eval2
                $aperfMhzOut = [double]$run2.AperfClockMhz
                $opaOut = [double]$run2.OpsPerAperf
                $winOpaOut = [double[]]$run2.WindowOpsPerAperf
                $allContendedOut = [bool]$run2.AllWindowsContended
                if ($eval2.Stretched) {
                    $status = 'CLOCK_STRETCH'
                    $canaryCaught = $true
                    $offendingCore = $Core
                    $reason = "$($eval2.Reason) (confirmed across 2 consecutive multi-window probes)"
                }
            }
            else {
                $allContendedOut = $true
            }
        }
    }

    return [PSCustomObject]@{
        Status              = $status
        Passed              = ($status -eq 'PASS')
        CanaryCaught        = $canaryCaught
        Reason              = $reason
        ElapsedSec          = [Math]::Round($totalElapsed, 2)
        OffendingCore       = $offendingCore
        WheaEvents          = $wheaHit
        PeakTempC           = 0.0
        AvgTempC            = 0.0
        AvgReportedMhz      = 0.0
        AvgEffectiveMhz     = [Math]::Round($aperfMhzOut, 1)
        MinStretchRatio     = 1.0
        AvgVcoreV           = 0.0
        AperfClockMhz       = [Math]::Round($aperfMhzOut, 1)
        OpsPerAperf         = [Math]::Round($opaOut, 4)
        WindowOpsPerAperf   = $winOpaOut
        AllWindowsContended = [bool]$allContendedOut
        StretchEval         = $stretchEval
    }
}

function Invoke-PerCoreMicroBench {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$Core,
        [int]$DurationSec = 6,
        $C0HandoffScope = $null
    )
    if (Test-SmuSimulationActive) {
        if ($null -ne $C0HandoffScope) { Suspend-C0WarmHandoffScope -Scope $C0HandoffScope }
        try {
            $s = Get-SmuSimulationState
            $co = [int]$s.CurrentOffsets["$Core"]
            $knee = $s.ClockStretchKnees[$Core]
            $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
            $cTel = $tel.latest.cores | Where-Object { [int]$_.logicalCore -eq $Core } | Select-Object -First 1
            $maxDieT = Get-MaxDieTempC -TelemetryLatest $tel.latest
            # Simulate throughput rising gently with negative CO until knee, then dropping due to clock stretching!
            $gain = [Math]::Min(-$co, -$knee) * 18.0
            $stretchPenalty = if ($co -lt $knee) { ($knee - $co) * 95.0 } else { 0.0 }
            $score = [Math]::Round(4300.0 + $gain - $stretchPenalty + ($Core * 12.0), 2)
            return [PSCustomObject]@{
                Ok               = $true
                Core             = $Core
                CoOffset         = $co
                ScoreOpsPerSec   = $score
                ReportedMhz      = $cTel.reportedClockMhz
                EffectiveMhz     = $cTel.activeClockMhz
                PeakEffectiveMhz = [Math]::Round([Math]::Max([double]$cTel.activeClockMhz, [double]$cTel.reportedClockMhz), 1)
                StretchRatio     = $cTel.stretchRatio
                TctlC            = [Math]::Round([double]($maxDieT ?? $tel.latest.tctlC), 2)
                LoadVidV         = [double](Get-Prop $tel.latest 'vcoreVidApproxV' 0.0)
            }
        }
        finally {
            if ($null -ne $C0HandoffScope) { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 }
        }
    }

    $holdEvPc = if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped) -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $C0HandoffScope 'HoldEventName' '')))) {
        Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
        [string]$C0HandoffScope.HoldEventName
    } else { '' }

    # Start bench asynchronously so we can sample live SMU telemetry mid-load for true clock-stretch ratio!
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Config.Paths.SmuCtlExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($a in @('bench', '--core', "$Core", '--duration-sec', "$DurationSec")) {
        $psi.ArgumentList.Add($a)
    }
    if (-not [string]::IsNullOrWhiteSpace($holdEvPc)) {
        $psi.ArgumentList.Add('--hold-event')
        $psi.ArgumentList.Add($holdEvPc)
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $repVals = [System.Collections.Generic.List[double]]::new()
    $effVals = [System.Collections.Generic.List[double]]::new()
    $srVals = [System.Collections.Generic.List[double]]::new()
    $tempVals = [System.Collections.Generic.List[double]]::new()
    $vidVals = [System.Collections.Generic.List[double]]::new()
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $timeoutSec = [Math]::Max(45, $DurationSec + 30)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $outText = ''
    $exitCode = -1

    $stopPcBenchWithHandoff = {
        if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 20 } catch {}
        }
        Stop-ProcessTreeSafe -Process $proc
    }

    try {
        # Wait up to 1.5s for boost steady-state while watching for early exit / stop.requested
        for ($w = 0; $w -lt 6 -and (-not $proc.HasExited); $w++) {
            if (Test-Path -Path $stopSentinel) { break }
            Start-Sleep -Milliseconds 250
        }

        while (-not $proc.HasExited) {
            if ((Test-Path -Path $stopSentinel) -or ($sw.Elapsed.TotalSeconds -ge $timeoutSec)) {
                & $stopPcBenchWithHandoff
                break
            }
            try {
                $tel = Get-SmuTelemetry -Config $Config -IntervalMs 400
                $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
                if ($null -ne $lat) {
                    $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                    if ($null -ne $tVal) { $tempVals.Add([double]$tVal) }
                    $vValPc = Get-Prop $lat 'vcoreVidApproxV' $null
                    if ($null -ne $vValPc -and [double]$vValPc -ge 0.50 -and [double]$vValPc -le 1.65) { $vidVals.Add([double]$vValPc) }
                    $cTel = @(Get-Prop $lat 'cores' @()) | Where-Object { [int](Get-Prop $_ 'logicalCore' -1) -eq $Core } | Select-Object -First 1
                    if ($null -ne $cTel) {
                        $repVal = Get-Prop $cTel 'reportedClockMhz'
                        $effVal = Get-Prop $cTel 'activeClockMhz'
                        $srVal  = Get-Prop $cTel 'stretchRatio'
                        if ($null -ne $repVal) { $repVals.Add([double]$repVal) }
                        if ($null -ne $effVal) { $effVals.Add([double]$effVal) }
                        if ($null -ne $srVal)  { $srVals.Add([double]$srVal) }
                    }
                }
            }
            catch { <# best-effort telemetry during microbench #> }
            Start-Sleep -Milliseconds 250
        }

        if ($proc.HasExited) {
            $outText = if ($outTask.Wait(3000)) { $outTask.Result } else { '' }
            $null = $errTask.Wait(1000)
            $exitCode = $proc.ExitCode
        }
    }
    finally {
        $sw.Stop()
        $needsKillPc = (-not $proc.HasExited)
        if ($needsKillPc) { & $stopPcBenchWithHandoff }
        $proc.Dispose()
        if ((-not $needsKillPc) -and $null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 } catch {}
        }
    }

    $j = $null
    try { $j = $outText | ConvertFrom-Json } catch {}
    $ok = ($exitCode -eq 0 -and $null -ne $j -and [bool](Get-Prop $j 'ok' $false))

    $effAvgPc = if ($effVals.Count -gt 0) { [Math]::Round(($effVals | Measure-Object -Average).Average, 1) } else { [double](Get-Prop $j 'aperfClockMhz' 0.0) }
    $jPeakEff = if ($j) { [double](Get-Prop $j 'peakEffectiveMhz' 0.0) } else { 0.0 }
    $peakEffPc = [Math]::Round([Math]::Max($jPeakEff, $effAvgPc), 1)
    $jLoadVid = if ($j) { Get-Prop $j 'loadVidV' $null } else { $null }
    $loadVidPc = if ($null -ne $jLoadVid -and [double]$jLoadVid -ge 0.50 -and [double]$jLoadVid -le 1.65) {
        [Math]::Round([double]$jLoadVid, 3)
    } elseif ($vidVals.Count -gt 0) {
        [Math]::Round(($vidVals | Measure-Object -Average).Average, 3)
    } else {
        $null
    }

    return [PSCustomObject]@{
        Ok               = $ok
        Core             = $Core
        ScoreOpsPerSec   = if ($j) { [double](Get-Prop $j 'scoreOpsPerSec' 0.0) } else { 0.0 }
        ReportedMhz      = if ($repVals.Count -gt 0) { [Math]::Round(($repVals | Measure-Object -Average).Average, 1) } else { 0.0 }
        EffectiveMhz     = $effAvgPc
        PeakEffectiveMhz = $peakEffPc
        StretchRatio     = if ($srVals.Count -gt 0) { [Math]::Round(($srVals | Measure-Object -Average).Average, 4) } else { 1.0 }
        TctlC            = if ($tempVals.Count -gt 0) { [Math]::Round(($tempVals | Measure-Object -Maximum).Maximum, 2) } else { 0.0 }
        LoadVidV         = $loadVidPc
    }
}

function Invoke-AllCoreMicroBench {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$DurationSec = 8,
        $C0HandoffScope = $null
    )
    if (Test-SmuSimulationActive) {
        if ($null -ne $C0HandoffScope) { Suspend-C0WarmHandoffScope -Scope $C0HandoffScope }
        try {
            $res = Invoke-SmuAllCoreBench -Config $Config -DurationSec $DurationSec
            $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
            $maxDieT = Get-MaxDieTempC -TelemetryLatest $tel.latest
            return [PSCustomObject]@{
                Ok                  = [bool](Get-Prop $res 'ok' $false)
                CoreCount           = [int](Get-Prop $res 'coreCount' 0)
                ElapsedSec          = [double](Get-Prop $res 'elapsedSec' $DurationSec)
                TotalScoreOpsPerSec = [double](Get-Prop $res 'totalScoreOpsPerSec' 0.0)
                PerCoreOpsPerSec    = @(Get-Prop $res 'perCoreOpsPerSec' @())
                ChecksumValid       = [bool](Get-Prop $res 'checksumValid' $false)
                PeakTempC           = [Math]::Round([double]($maxDieT ?? $tel.latest.tctlC), 2)
                LoadVidV            = [double](Get-Prop $tel.latest 'vcoreVidApproxV' 0.0)
            }
        }
        finally {
            if ($null -ne $C0HandoffScope) { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 }
        }
    }

    $holdEvAc = if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped) -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $C0HandoffScope 'HoldEventName' '')))) {
        Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0
        [string]$C0HandoffScope.HoldEventName
    } else { '' }

    # Run SmuCtl bench --all-cores asynchronously so we sample live SMU peak die temp mid-load
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Config.Paths.SmuCtlExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($a in @('bench', '--all-cores', '--duration-sec', "$DurationSec")) {
        $psi.ArgumentList.Add($a)
    }
    if (-not [string]::IsNullOrWhiteSpace($holdEvAc)) {
        $psi.ArgumentList.Add('--hold-event')
        $psi.ArgumentList.Add($holdEvAc)
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $peakTemp = 0.0
    $acVidVals = [System.Collections.Generic.List[double]]::new()
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $timeoutSec = [Math]::Max(45, $DurationSec + 30)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $outText = ''
    $exitCode = -1

    $stopAcBenchWithHandoff = {
        if ($null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 20 } catch {}
        }
        Stop-ProcessTreeSafe -Process $proc
    }

    try {
        for ($w = 0; $w -lt 4 -and (-not $proc.HasExited); $w++) {
            if (Test-Path -Path $stopSentinel) { break }
            Start-Sleep -Milliseconds 250
        }
        while (-not $proc.HasExited) {
            if ((Test-Path -Path $stopSentinel) -or ($sw.Elapsed.TotalSeconds -ge $timeoutSec)) {
                & $stopAcBenchWithHandoff
                break
            }
            try {
                $tel = Get-SmuTelemetry -Config $Config -IntervalMs 350
                $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
                $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                if ($null -ne $tVal -and [double]$tVal -gt $peakTemp) {
                    $peakTemp = [double]$tVal
                }
                $vValAc = Get-Prop $lat 'vcoreVidApproxV' $null
                if ($null -ne $vValAc -and [double]$vValAc -ge 0.50 -and [double]$vValAc -le 1.65) {
                    $acVidVals.Add([double]$vValAc)
                }
            }
            catch { <# best-effort telemetry during all-core microbench #> }
            Start-Sleep -Milliseconds 250
        }

        if ($proc.HasExited) {
            $outText = if ($outTask.Wait(5000)) { $outTask.Result } else { '' }
            $null = $errTask.Wait(1000)
            $exitCode = $proc.ExitCode
        }
    }
    finally {
        $sw.Stop()
        $needsKillAc = (-not $proc.HasExited)
        if ($needsKillAc) { & $stopAcBenchWithHandoff }
        $proc.Dispose()
        if ((-not $needsKillAc) -and $null -ne $C0HandoffScope -and (-not $C0HandoffScope.Stopped)) {
            try { Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 0 } catch {}
        }
    }

    $j = $null
    try { $j = $outText | ConvertFrom-Json } catch {}
    $ok = ($exitCode -eq 0 -and $null -ne $j -and [bool](Get-Prop $j 'ok' $false) -and [bool](Get-Prop $j 'checksumValid' $true))

    $jLoadVidAc = if ($j) { Get-Prop $j 'loadVidV' $null } else { $null }
    $loadVidAc = if ($null -ne $jLoadVidAc -and [double]$jLoadVidAc -ge 0.50 -and [double]$jLoadVidAc -le 1.65) {
        [Math]::Round([double]$jLoadVidAc, 3)
    } elseif ($acVidVals.Count -gt 0) {
        [Math]::Round(($acVidVals | Measure-Object -Average).Average, 3)
    } else {
        $null
    }

    return [PSCustomObject]@{
        Ok                  = $ok
        CoreCount           = [int](Get-Prop $j 'coreCount' 0)
        ElapsedSec          = [double](Get-Prop $j 'elapsedSec' $DurationSec)
        TotalScoreOpsPerSec = [double](Get-Prop $j 'totalScoreOpsPerSec' 0.0)
        PerCoreOpsPerSec    = @(Get-Prop $j 'perCoreOpsPerSec' @())
        ChecksumValid       = [bool](Get-Prop $j 'checksumValid' $false)
        PeakTempC           = [Math]::Round($peakTemp, 2)
        LoadVidV            = $loadVidAc
    }
}

function Invoke-YCruncherBench {
    param(
        [Parameter(Mandatory)]$Config,
        [ValidateSet('25m', '50m', '100m', '250m', '500m')]
        [string]$Digits = '250m',
        [switch]$SingleCore,
        [int]$Core = 0,
        [int]$ThreadsPerCore = 2
    )
    if (Test-SmuSimulationActive) {
        $s = Get-SmuSimulationState
        $avgCo = 0.0
        for ($i = 0; $i -lt $s.CoreCount; $i++) { $avgCo += $s.CurrentOffsets["$i"] }
        $avgCo /= [Math]::Max(1, $s.CoreCount)
        $pptBonus = [Math]::Min(1.0, ($s.CurrentPptW - 75) / 50.0) * 0.14
        $fmaxBonus = ($s.CurrentFmaxMhz - 4750) / 200.0 * 0.04
        $coBonus = (-$avgCo / 30.0) * 0.07
        $baseSec = if ($SingleCore) { 4.8 } else { 2.2 }
        $timeSec = [Math]::Round($baseSec / (1.0 + $pptBonus + $fmaxBonus + $coBonus), 3)
        $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
        $maxDieT = Get-MaxDieTempC -TelemetryLatest $tel.latest
        return [PSCustomObject]@{
            Ok             = $true
            Digits         = $Digits
            SingleCore     = [bool]$SingleCore
            ComputeTimeSec = $timeSec
            WallTimeSec    = [Math]::Round($timeSec + 0.08, 3)
            PeakTempC      = [Math]::Round([double]($maxDieT ?? $tel.latest.tctlC), 2)
        }
    }

    $exe = $Config.Paths.YCruncherExe
    if (-not (Test-Path $exe)) {
        return [PSCustomObject]@{ Ok = $false; Digits = $Digits; SingleCore = [bool]$SingleCore; ComputeTimeSec = 0.0; WallTimeSec = 0.0; PeakTempC = 0.0; Reason = 'y-cruncher.exe not found' }
    }
    $workDir = Join-Path $Config.Paths.WorkDir 'yc_bench'
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null

    $ycArgs = @('pause:-2', 'skip-warnings', 'bench', $Digits, '-od:0')
    if ($SingleCore) { $ycArgs += @('-TD:1', '-PF:none') }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    if ($SingleCore) {
        $maskHex = '0x{0:X}' -f (Get-AffinityMaskForCores -Cores @($Core) -ThreadsPerCore $ThreadsPerCore -UseSmt $false)
        $psi.FileName = $Config.Paths.SmuCtlExe
        foreach ($a in @('run-pinned', '--mask', $maskHex, '--cwd', $workDir, '--exe', $exe, '--pass') + $ycArgs) {
            $psi.ArgumentList.Add($a)
        }
    }
    else {
        $psi.FileName = $exe
        foreach ($a in $ycArgs) { $psi.ArgumentList.Add($a) }
    }
    $psi.WorkingDirectory = $workDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $peakTemp = 0.0
    $acVidVals = [System.Collections.Generic.List[double]]::new()
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $timeoutSec = 300
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = ''
    $code = -1

    try {
        while (-not $proc.HasExited) {
            if ((Test-Path -Path $stopSentinel) -or ($sw.Elapsed.TotalSeconds -ge $timeoutSec)) {
                Stop-ProcessTreeSafe -Process $proc
                break
            }
            try {
                $tel = Get-SmuTelemetry -Config $Config -IntervalMs 300
                $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
                $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                if ($null -ne $tVal -and [double]$tVal -gt $peakTemp) {
                    $peakTemp = [double]$tVal
                }
                $vValAc = Get-Prop $lat 'vcoreVidApproxV' $null
                if ($null -ne $vValAc -and [double]$vValAc -ge 0.50 -and [double]$vValAc -le 1.65) {
                    $acVidVals.Add([double]$vValAc)
                }
            } catch {}
            Start-Sleep -Milliseconds 300
        }
        if ($proc.HasExited) {
            $out = if ($outTask.Wait(5000)) { $outTask.Result } else { '' }
            $null = $errTask.Wait(1000)
            $code = $proc.ExitCode
        }
    }
    finally {
        $sw.Stop()
        if (-not $proc.HasExited) { Stop-ProcessTreeSafe -Process $proc }
        $proc.Dispose()
    }
    Remove-Item (Join-Path $workDir 'Pi - *.txt') -Force -ErrorAction SilentlyContinue

    $compSec = 0.0
    $wallSec = 0.0
    if ($out -match 'Total Computation Time:\s+([\d\.]+)\s+seconds') {
        [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$compSec)
    }
    if ($out -match 'Start-to-End Wall Time:\s+([\d\.]+)\s+seconds') {
        [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$wallSec)
    }

    return [PSCustomObject]@{
        Ok             = ($code -eq 0 -and $compSec -gt 0)
        Digits         = $Digits
        SingleCore     = [bool]$SingleCore
        ComputeTimeSec = $compSec
        WallTimeSec    = $wallSec
        PeakTempC      = [Math]::Round($peakTemp, 2)
    }
}

function Test-CinebenchHeadlessSession0 {
    param(
        [Nullable[int]]$SessionIdOverride = $null,
        [Nullable[bool]]$UserInteractiveOverride = $null
    )
    $curSessionId = if ($null -ne $SessionIdOverride) {
        [int]$SessionIdOverride
    } else {
        try { [System.Diagnostics.Process]::GetCurrentProcess().SessionId } catch { 1 }
    }
    $isInteractive = if ($null -ne $UserInteractiveOverride) {
        [bool]$UserInteractiveOverride
    } else {
        [Environment]::UserInteractive
    }
    return ($curSessionId -eq 0 -or (-not $isInteractive))
}

function Invoke-Cinebench2024 {
    param(
        [Parameter(Mandatory)]$Config,
        [ValidateSet('Multi', 'Single')]
        [string]$Mode = 'Multi',
        [Nullable[int]]$SessionIdOverride = $null,
        [Nullable[bool]]$UserInteractiveOverride = $null,
        [int]$IdleWatchdogSec = 45,
        [double]$IdleWatchdogMinCpuSec = 2.0
    )
    $hasSessionOverride = ($null -ne $SessionIdOverride) -or ($null -ne $UserInteractiveOverride)
    if ((Test-SmuSimulationActive) -and (-not $hasSessionOverride)) {
        $s = Get-SmuSimulationState
        $avgCo = 0.0
        for ($i = 0; $i -lt $s.CoreCount; $i++) { $avgCo += $s.CurrentOffsets["$i"] }
        $avgCo /= [Math]::Max(1, $s.CoreCount)
        $tel = Get-SmuTelemetry -Config $Config -IntervalMs 50
        $maxDieT = Get-MaxDieTempC -TelemetryLatest $tel.latest
        if ($Mode -eq 'Multi') {
            $pptGain = [Math]::Min(120, [Math]::Max(0, ($s.CurrentPptW - 88) * 1.8))
            $coGain = (-$avgCo) * 2.2
            $fmaxGain = ($s.CurrentFmaxMhz - 4750) * 0.15
            $score = [Math]::Round(760 + $pptGain + $coGain + $fmaxGain, 1)
        }
        else {
            $bestCo = ($s.CurrentOffsets.Values | Measure-Object -Minimum).Minimum
            $score = [Math]::Round(104 + (($s.CurrentFmaxMhz - 4750) * 0.025) + ((-$bestCo) * 0.09), 1)
        }
        return [PSCustomObject]@{
            Ok              = $true
            SkippedSession0 = $false
            StuckNoCpu      = $false
            Mode            = $Mode
            Score           = $score
            PeakTempC       = [Math]::Round([double]($maxDieT ?? $tel.latest.tctlC), 2)
            Reason          = ''
        }
    }

    # Immediately guard headless Windows Session 0 / non-interactive desktop before launching Cinebench.exe (0ms return)
    if (Test-CinebenchHeadlessSession0 -SessionIdOverride $SessionIdOverride -UserInteractiveOverride $UserInteractiveOverride) {
        return [PSCustomObject]@{
            Ok              = $false
            SkippedSession0 = $true
            StuckNoCpu      = $false
            Mode            = $Mode
            Score           = 0.0
            PeakTempC       = 0.0
            Reason          = "Skipped Cinebench 2024 in headless Windows Session 0 (lock-screen crash recovery has no interactive GUI desktop). Use 'Run A/B Bench' from Undervolty on your desktop anytime."
        }
    }

    $cbExe = [string](Get-Prop $Config.Paths 'CinebenchExe' '')
    if ([string]::IsNullOrWhiteSpace($cbExe) -or (-not (Test-Path $cbExe))) {
        return [PSCustomObject]@{
            Ok              = $false
            SkippedSession0 = $false
            StuckNoCpu      = $false
            Mode            = $Mode
            Score           = 0.0
            PeakTempC       = 0.0
            Reason          = "Cinebench 2024 not found at $cbExe"
        }
    }

    $flag = if ($Mode -eq 'Multi') { 'g_CinebenchCpuXTest=true' } else { 'g_CinebenchCpu1Test=true' }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $cbExe
    $psi.WorkingDirectory = (Split-Path $cbExe -Parent)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($a in @($flag, 'g_CinebenchMinimumTestDuration=1', 'g_acceptDisclaimer=true')) {
        $psi.ArgumentList.Add($a)
    }

    $launchStartLocal = [DateTime]::Now
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $peakTemp = 0.0
    $acVidVals = [System.Collections.Generic.List[double]]::new()
    $stopSentinel = Join-Path $Config.Paths.StateDir 'stop.requested'
    $cpuActivityVerified = $false
    $stuckNoCpu = $false
    $userStopped = $false
    $timedOut = $false
    $sleepMs = if ($IdleWatchdogSec -lt 10) { 250 } else { 2000 }
    $out = ''
    $err = ''
    $exitCode = -1
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        while (-not $proc.HasExited -and $sw.Elapsed.TotalMinutes -lt 25) {
            if (Test-Path -Path $stopSentinel) {
                $userStopped = $true
                Stop-ProcessTreeSafe -Process $proc
                break
            }

            # 45-second CPU-activity liveness watchdog across $proc and newly-spawned child Cinebench* processes
            if ((-not $cpuActivityVerified) -and ($IdleWatchdogSec -gt 0) -and ($sw.Elapsed.TotalSeconds -ge $IdleWatchdogSec)) {
                $seenPids = [System.Collections.Generic.HashSet[int]]::new()
                $totalCpuSec = 0.0
                $spawnedChildProcs = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
                try {
                    $proc.Refresh()
                    if (-not $proc.HasExited) {
                        [void]$seenPids.Add($proc.Id)
                        $totalCpuSec += [double]$proc.TotalProcessorTime.TotalSeconds
                    }
                } catch {}
                try {
                    foreach ($cp in @(Get-Process -Name 'Cinebench*' -ErrorAction SilentlyContinue)) {
                        $keepCp = $false
                        try {
                            $cpStart = $cp.StartTime
                            if ($cpStart -ge $launchStartLocal.AddSeconds(-2) -and $seenPids.Add($cp.Id)) {
                                $totalCpuSec += [double]$cp.TotalProcessorTime.TotalSeconds
                                $spawnedChildProcs.Add($cp)
                                $keepCp = $true
                            }
                        } catch {}
                        if (-not $keepCp) {
                            try { $cp.Dispose() } catch {}
                        }
                    }
                } catch {}

                if ($totalCpuSec -ge $IdleWatchdogMinCpuSec) {
                    $cpuActivityVerified = $true
                    foreach ($cpDone in $spawnedChildProcs) {
                        try { $cpDone.Dispose() } catch {}
                    }
                }
                else {
                    $stuckNoCpu = $true
                    Stop-ProcessTreeSafe -Process $proc
                    foreach ($cpKill in $spawnedChildProcs) {
                        try { Stop-ProcessTreeSafe -Process $cpKill } catch {}
                        try { $cpKill.Dispose() } catch {}
                    }
                    break
                }
            }

            if ($IdleWatchdogSec -ge 10) {
                try {
                    $tel = Get-SmuTelemetry -Config $Config -IntervalMs 500
                    $lat = if ($null -ne $tel -and (Get-Prop $tel 'ok' $false)) { Get-Prop $tel 'latest' } else { $null }
                    $tVal = Get-MaxDieTempC -TelemetryLatest $lat
                    if ($null -ne $tVal -and [double]$tVal -gt $peakTemp) {
                        $peakTemp = [double]$tVal
                    }
                } catch {}
            }
            Start-Sleep -Milliseconds $sleepMs
        }

        if ((-not $stuckNoCpu) -and (-not $userStopped) -and (-not $proc.HasExited)) {
            $timedOut = $true
            Stop-ProcessTreeSafe -Process $proc
        }

        if ((-not $stuckNoCpu) -and (-not $userStopped) -and (-not $timedOut) -and $proc.HasExited) {
            $out = if ($outTask.Wait(5000)) { $outTask.Result } else { '' }
            $err = if ($errTask.Wait(2000)) { $errTask.Result } else { '' }
            $exitCode = [int]$proc.ExitCode
        }
    }
    finally {
        $sw.Stop()
        if (-not $proc.HasExited) { Stop-ProcessTreeSafe -Process $proc }
        $proc.Dispose()
    }

    if ($stuckNoCpu) {
        return [PSCustomObject]@{
            Ok              = $false
            SkippedSession0 = $false
            StuckNoCpu      = $true
            Mode            = $Mode
            Score           = 0.0
            PeakTempC       = [Math]::Round($peakTemp, 2)
            Reason          = "Cinebench 2024 stalled with <2s CPU activity after 45s (GUI/Redshift init blocked); skipped without retry."
        }
    }
    if ($userStopped) {
        return [PSCustomObject]@{
            Ok              = $false
            SkippedSession0 = $false
            StuckNoCpu      = $false
            Mode            = $Mode
            Score           = 0.0
            PeakTempC       = [Math]::Round($peakTemp, 2)
            Reason          = 'Graceful stop requested via stop.requested sentinel.'
        }
    }
    if ($timedOut) {
        return [PSCustomObject]@{
            Ok              = $false
            SkippedSession0 = $false
            StuckNoCpu      = $false
            Mode            = $Mode
            Score           = 0.0
            PeakTempC       = [Math]::Round($peakTemp, 2)
            Reason          = 'Cinebench timed out after 25m'
        }
    }

    $score = 0.0
    if ($out -match 'CB\s+([\d\.]+)') {
        [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$score)
    }
    $reason = ''
    if ($score -le 0) {
        $tailRaw = ("$out`n$err" -replace '\r?\n', ' ').Trim()
        if ($tailRaw.Length -gt 200) { $tailRaw = $tailRaw.Substring($tailRaw.Length - 200) }
        $reason = "Cinebench exited with code $exitCode without a score"
        if ($tailRaw) { $reason += " (tail: $tailRaw)" }
    }
    return [PSCustomObject]@{
        Ok              = ($score -gt 0)
        SkippedSession0 = $false
        StuckNoCpu      = $false
        Mode            = $Mode
        Score           = $score
        PeakTempC       = [Math]::Round($peakTemp, 2)
        Reason          = $reason
    }
}

#Requires -Version 7.0
Set-StrictMode -Version Latest

# Global simulation context when running with -Simulate (for automated integration tests & dry runs)
$script:SimState = $null

function Initialize-SmuSimulation {
    param(
        [int[]]$TrueCrashLimits = @(-32, -26, -38, -22, -35, -28),
        [int[]]$ClockStretchKnees = @(-30, -26, -32, -22, -34, -28),
        [int[]]$CombinedPenalty = @(2, 0, 2, 0, 1, 0),
        [int]$SimulateHardCrashCore = 3,
        [int]$SimulateHardCrashAtOrBelow = -24,
        [double]$BaseTempC = 64.0
    )
    $coreCount = $TrueCrashLimits.Count
    $offsets = @{}
    for ($i = 0; $i -lt $coreCount; $i++) { $offsets["$i"] = 0 }
    $script:SimState = [PSCustomObject]@{
        Enabled                     = $true
        CoreCount                   = $coreCount
        PhysicalSlots               = @(0, 1, 2, 3, 5, 7)[0..($coreCount - 1)]
        TrueCrashLimits             = $TrueCrashLimits
        ClockStretchKnees           = $ClockStretchKnees
        CombinedPenalty             = $CombinedPenalty
        SimulateHardCrashCore       = $SimulateHardCrashCore
        SimulateHardCrashAtOrBelow  = $SimulateHardCrashAtOrBelow
        CurrentOffsets              = $offsets
        CurrentFmaxMhz              = 4950
        CurrentPptW                 = 88
        CurrentTdcA                 = 75
        CurrentEdcA                 = 150
        CurrentScalar               = 1
        BaseTempC                   = $BaseTempC
        HardCrashCount              = 0
    }
}

function Disable-SmuSimulation {
    $script:SimState = $null
}

function Test-SmuSimulationActive {
    return ($null -ne $script:SimState -and $script:SimState.Enabled)
}

function Get-SmuSimulationState {
    return $script:SimState
}

function Invoke-SmuCtlRaw {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $exe = $Config.Paths.SmuCtlExe
    if (-not (Test-Path $exe)) {
        throw "SmuCtl.exe not found at '$exe'. Run scripts/Setup-Environment.ps1 or build src/SmuCtl first."
    }
    $output = & $exe @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $rawText = ($output | Out-String).Trim()

    $parsed = $null
    try {
        $parsed = $rawText | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $parsed = [PSCustomObject]@{
            ok      = ($exitCode -eq 0)
            error   = 'INVALID_JSON'
            message = $rawText
        }
    }
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Json     = $parsed
        Raw      = $rawText
    }
}

function Get-SmuInfo {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $cores = for ($i = 0; $i -lt $s.CoreCount; $i++) {
            [PSCustomObject]@{
                logicalCore      = $i
                physicalSlot     = $s.PhysicalSlots[$i]
                ccd              = 0
                ccx              = 0
                osThreads        = @(($i * 2), ($i * 2 + 1))
                cppcPerfRank     = (196 - $i * 4)
                coOffset         = $s.CurrentOffsets["$i"]
                reportedClockMhz = [double]$s.CurrentFmaxMhz
            }
        }
        return [PSCustomObject]@{
            ok           = $true
            timestampUtc = [DateTime]::UtcNow.ToString('O')
            cpu          = [PSCustomObject]@{
                name         = 'AMD Ryzen 5 8400F 6-Core Processor [SIMULATED]'
                vendor       = 'AuthenticAMD'
                codeName     = 'Phoenix'
                cpuid        = '0x00A70F52'
                family       = 'FAMILY_19H'
                model        = '0x75'
                stepping     = 2
                smuVersion   = '76.80.0'
                smuType      = 'TYPE_APU2'
                isApuSmu     = $true
                mbVendor     = 'ASUSTeK COMPUTER INC.'
                mbName       = 'ROG STRIX X870E-E GAMING WIFI'
                biosVersion  = '2503'
                agesaVersion = 'ComboAm5PI 1.3.0.1'
            }
            topology = [PSCustomObject]@{
                physicalCores  = $s.CoreCount
                logicalThreads = $s.CoreCount * 2
                threadsPerCore = 2
                ccds           = 1
                ccxs           = 1
                coresPerCcx    = 8
                coreDisableMap = @('0x50')
            }
            pbo = [PSCustomObject]@{
                coMin       = -50
                coMax       = 50
                fmaxMhz     = $s.CurrentFmaxMhz
                pboScalar   = $s.CurrentScalar
                ocMode      = $false
                isExpoActive = $true
                fusedLimits = [PSCustomObject]@{
                    powerLimit       = 88
                    slowLimit        = 88
                    fastLimit        = 88
                    vrmVddTdcCurrent = 75
                }
            }
            clocksAndPower = [PSCustomObject]@{
                bclkMhz   = 100.0
                fclkMhz   = 2000.0
                uclkMhz   = 3000.0
                mclkMhz   = 3000.0
                vddcrSocV = 1.20
                tctlC     = 42.0
                ccd0TempC = 41.0
            }
            cores = $cores
        }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('info')
    if (-not $res.Json.ok) {
        throw "SmuCtl info failed (exit $($res.ExitCode)): $($res.Json.message)"
    }
    return $res.Json
}

function Get-SmuCo {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        $copy = @{}
        foreach ($k in $script:SimState.CurrentOffsets.Keys) {
            $copy[$k] = $script:SimState.CurrentOffsets[$k]
        }
        return [PSCustomObject]@{
            ok               = $true
            offsetsByLogical = [PSCustomObject]$copy
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('get-co')
    if (-not $res.Json.ok) {
        throw "SmuCtl get-co failed: $($res.Json.message)"
    }
    return $res.Json
}

function Set-SmuCoIsolate {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$Core,
        [Parameter(Mandatory)][int]$Offset
    )
    if (Test-SmuSimulationActive) {
        for ($i = 0; $i -lt $script:SimState.CoreCount; $i++) {
            $script:SimState.CurrentOffsets["$i"] = if ($i -eq $Core) { $Offset } else { 0 }
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true; core = $Core; offset = $Offset }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('isolate-co', '--core', "$Core", '--offset', "$Offset")
    if (-not $res.Json.ok) {
        throw "SmuCtl isolate-co (core $Core, offset $Offset) failed: $($res.Raw)"
    }
    return $res.Json
}

function Set-SmuCoMap {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][hashtable]$OffsetMap
    )
    if (Test-SmuSimulationActive) {
        foreach ($k in $OffsetMap.Keys) {
            $script:SimState.CurrentOffsets["$k"] = [int]$OffsetMap[$k]
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true }
    }
    $pairs = ($OffsetMap.Keys | Sort-Object { [int]$_ } | ForEach-Object { "${_}:$($OffsetMap[$_])" }) -join ','
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('set-co', '--map', $pairs)
    if (-not $res.Json.ok) {
        throw "SmuCtl set-co ($pairs) failed: $($res.Raw)"
    }
    return $res.Json
}

function Reset-SmuCo {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        for ($i = 0; $i -lt $script:SimState.CoreCount; $i++) {
            $script:SimState.CurrentOffsets["$i"] = 0
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('reset-co')
    if (-not $res.Json.ok) {
        throw "SmuCtl reset-co failed: $($res.Raw)"
    }
    return $res.Json
}

function Set-SmuPbo {
    param(
        [Parameter(Mandatory)]$Config,
        [Nullable[int]]$Ppt = $null,
        [Nullable[int]]$Tdc = $null,
        [Nullable[int]]$Edc = $null,
        [Nullable[int]]$Tctl = $null,
        [Nullable[int]]$Fmax = $null,
        [Nullable[int]]$Scalar = $null
    )
    if (Test-SmuSimulationActive) {
        if ($null -ne $Ppt) { $script:SimState.CurrentPptW = $Ppt }
        if ($null -ne $Tdc) { $script:SimState.CurrentTdcA = $Tdc }
        if ($null -ne $Edc) { $script:SimState.CurrentEdcA = $Edc }
        if ($null -ne $Fmax) { $script:SimState.CurrentFmaxMhz = $Fmax }
        if ($null -ne $Scalar) { $script:SimState.CurrentScalar = $Scalar }
        return [PSCustomObject]@{ ok = $true; simulated = $true }
    }

    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('set-pbo')
    if ($null -ne $Ppt) { $argsList.Add('--ppt'); $argsList.Add("$Ppt") }
    if ($null -ne $Tdc) { $argsList.Add('--tdc'); $argsList.Add("$Tdc") }
    if ($null -ne $Edc) { $argsList.Add('--edc'); $argsList.Add("$Edc") }
    if ($null -ne $Tctl) { $argsList.Add('--tctl'); $argsList.Add("$Tctl") }
    if ($null -ne $Fmax) { $argsList.Add('--fmax'); $argsList.Add("$Fmax") }
    if ($null -ne $Scalar) { $argsList.Add('--scalar'); $argsList.Add("$Scalar") }

    if ($argsList.Count -eq 1) {
        return [PSCustomObject]@{ ok = $true; skipped = $true }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList.ToArray()
    return $res.Json
}

function Get-SmuTelemetry {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$IntervalMs = 250
    )
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $avgCo = 0.0
        for ($i = 0; $i -lt $s.CoreCount; $i++) { $avgCo += $s.CurrentOffsets["$i"] }
        $avgCo /= $s.CoreCount

        # Higher PPT raises temp; negative CO lowers temp
        $pptDelta = ($s.CurrentPptW - 88) * 0.28
        $coCooling = $avgCo * 0.18
        $tctl = [Math]::Round([Math]::Max(40.0, $s.BaseTempC + $pptDelta + $coCooling), 2)

        $cores = for ($i = 0; $i -lt $s.CoreCount; $i++) {
            $co = [int]$s.CurrentOffsets["$i"]
            $knee = $s.ClockStretchKnees[$i]
            $reported = [double]$s.CurrentFmaxMhz - [Math]::Max(0, ($co + 50) * 0.6)
            $reported = [Math]::Min([double]$s.CurrentFmaxMhz, 4700.0 + (-$co * 4.5))
            # If pushed past clock stretch knee, effective clock drops sharply!
            $stretch = 0.996
            if ($co -lt $knee) {
                $stretch = [Math]::Max(0.86, 0.995 - (($knee - $co) * 0.015))
            }
            $eff = [Math]::Round($reported * $stretch, 1)
            [PSCustomObject]@{
                logicalCore      = $i
                physicalSlot     = $s.PhysicalSlots[$i]
                reportedClockMhz = [Math]::Round($reported, 1)
                effectiveClockMhz = $eff
                activeClockMhz   = $eff
                c0ResidencyPct   = 99.5
                stretchRatio     = [Math]::Round($stretch, 4)
                coOffset         = $co
            }
        }

        return [PSCustomObject]@{
            ok     = $true
            latest = [PSCustomObject]@{
                timestampUtc    = [DateTime]::UtcNow.ToString('O')
                tctlC           = $tctl
                ccd0TempC       = $tctl - 1.0
                bclkMhz         = 100.0
                vcoreVidApproxV = [Math]::Round(1.26 + ($avgCo * 0.0035), 4)
                cores           = $cores
            }
        }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('telemetry', '--samples', '1', '--interval-ms', "$IntervalMs")
    if (-not $res.Json.ok) {
        return $null
    }
    return $res.Json
}

function Invoke-SmuSelfTest {
    param(
        [Parameter(Mandatory)]$Config,
        [switch]$SafeWrite
    )
    if (Test-SmuSimulationActive) {
        return [PSCustomObject]@{ ok = $true; simulated = $true; checks = @() }
    }
    $argsList = @('selftest')
    if ($SafeWrite) { $argsList += '--safe-write' }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList
    return $res.Json
}

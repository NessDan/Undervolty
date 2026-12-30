#Requires -Version 7.0
Set-StrictMode -Version Latest

# Global simulation context when running with -Simulate (for automated integration tests & dry runs)
$script:SimState = $null

$script:FmaxHandoffState = @{
    IsClamped         = $false
    OriginalFmaxMhz   = 0
    ClampMhz          = 0
    UnsupportedCached = $false
}

$script:ActiveC0HandoffScopes = [System.Collections.Generic.List[object]]::new()

function Reset-SmuFmaxHandoffCache {
    $script:FmaxHandoffState = @{
        IsClamped         = $false
        OriginalFmaxMhz   = 0
        ClampMhz          = 0
        UnsupportedCached = $false
    }
}

function Test-SmuFmaxHandoffClamped {
    return [bool]$script:FmaxHandoffState['IsClamped']
}

function Initialize-SmuSimulation {
    param(
        [int[]]$TrueCrashLimits = @(-32, -26, -38, -22, -35, -28),
        [int[]]$ClockStretchKnees = @(-30, -26, -32, -22, -34, -28),
        [int[]]$CombinedPenalty = @(2, 0, 2, 0, 1, 0),
        [int[]]$CliffWakeLimits = $null,
        [int]$SimulateHardCrashCore = 3,
        [int]$SimulateHardCrashAtOrBelow = -24,
        [double]$BaseTempC = 64.0,
        [switch]$IsX3d,
        [switch]$DualCcd,
        [string]$MbVendor = 'ASUSTeK COMPUTER INC.',
        [string]$MbName = 'ROG STRIX X870E-E GAMING WIFI',
        [Nullable[double]]$RecommendedMaxTempC = $null,
        [ValidateSet('Zen4', 'Zen5')]
        [string]$ArchGeneration = 'Zen4',
        [int]$ThreadsPerCore = 2,
        [int[]]$InitialOffsets = $null,
        [double]$Ccd1TempOffsetC = -0.5,
        [int]$TrueCurveShaperMedLimit = -12,
        [int]$TrueCurveShaperHighLimit = -9,
        [int]$TrueCurveShaperMaxLimit = -6,
        [switch]$CurveShaperLocked,
        [int]$InitialFmaxMhz = 0
    )
    Stop-AllC0WarmHandoffScopes
    Reset-SmuFmaxHandoffCache

    if ($DualCcd -and (-not $PSBoundParameters.ContainsKey('TrueCrashLimits'))) {
        $TrueCrashLimits = @(-30, -26, -34, -22, -32, -28, -24, -20, -28, -26, -30, -22)
        if (-not $PSBoundParameters.ContainsKey('ClockStretchKnees')) {
            $ClockStretchKnees = @(-28, -26, -30, -22, -30, -28, -24, -20, -26, -26, -28, -22)
        }
        if (-not $PSBoundParameters.ContainsKey('CombinedPenalty')) {
            $CombinedPenalty = @(2, 0, 2, 0, 1, 0, 1, 0, 2, 0, 1, 0)
        }
    }

    $coreCount = $TrueCrashLimits.Count
    $tpc = [Math]::Max(1, [Math]::Min(2, $ThreadsPerCore))
    $ccds = if ($DualCcd -or $coreCount -gt 8) { 2 } else { 1 }
    $coresPerCcd = if ($ccds -gt 1) { [int][Math]::Ceiling($coreCount / 2.0) } else { $coreCount }

    # Ensure knees & combined penalty arrays cover all cores cleanly
    $knees = [int[]]::new($coreCount)
    $penalties = [int[]]::new($coreCount)
    for ($i = 0; $i -lt $coreCount; $i++) {
        $knees[$i] = if ($i -lt $ClockStretchKnees.Count) { $ClockStretchKnees[$i] } else { [Math]::Min(0, $TrueCrashLimits[$i] + 2) }
        $penalties[$i] = if ($i -lt $CombinedPenalty.Count) { $CombinedPenalty[$i] } else { ($i % 2) }
    }

    # Build realistic per-core topology, physical slots, OS threads, and hardware x2APIC IDs
    $physSlots = [int[]]::new($coreCount)
    $coreCcds = [int[]]::new($coreCount)
    $coreApicIds = [object[]]::new($coreCount)
    $coreOsThreads = [object[]]::new($coreCount)

    $defaultSixSlots = @(0, 1, 2, 3, 5, 7)
    for ($i = 0; $i -lt $coreCount; $i++) {
        $ccdIdx = if ($ccds -gt 1 -and $i -ge $coresPerCcd) { 1 } else { 0 }
        $slotInCcd = if ($ccdIdx -eq 0) { $i } else { $i - $coresPerCcd }
        $coreCcds[$i] = $ccdIdx

        if ($ccds -eq 1 -and $coreCount -eq 6) {
            $physSlots[$i] = $defaultSixSlots[$i]
        }
        else {
            # Per-CCD physical core slot (0..7 on CCD 0 and 0..7 on CCD 1), matching real SmuCtl.exe info!
            $physSlots[$i] = $slotInCcd
        }

        if ($tpc -ge 2) {
            $coreOsThreads[$i] = @(($i * 2), ($i * 2 + 1))
        }
        else {
            $coreOsThreads[$i] = @($i)
        }

        # On Dual-CCD AM5 (e.g. 7900X/9900X 12C), CCD0 uses APIC 0..11 and CCD1 jumps to 16..27 (stride 16 per CCD)
        $baseApic = if ($ccds -gt 1) {
            ($ccdIdx * 16) + ($slotInCcd * $tpc)
        }
        else {
            $i * $tpc
        }
        if ($tpc -ge 2) {
            $coreApicIds[$i] = @($baseApic, ($baseApic + 1))
        }
        else {
            $coreApicIds[$i] = @($baseApic)
        }
    }

    $recMaxTemp = if ($null -ne $RecommendedMaxTempC) {
        [double]$RecommendedMaxTempC
    }
    elseif ($IsX3d) {
        if ($ArchGeneration -eq 'Zen5') { 90.0 } else { 87.0 }
    }
    else {
        92.0
    }

    $cpuName = if ($IsX3d -and $ccds -gt 1) {
        if ($ArchGeneration -eq 'Zen5') { "AMD Ryzen 9 9950X3D ${coreCount}-Core Processor [SIMULATED]" }
        else { "AMD Ryzen 9 7900X3D ${coreCount}-Core Processor [SIMULATED]" }
    }
    elseif ($IsX3d) {
        if ($ArchGeneration -eq 'Zen5') { "AMD Ryzen 7 9800X3D ${coreCount}-Core Processor [SIMULATED]" }
        else { "AMD Ryzen 7 7800X3D ${coreCount}-Core Processor [SIMULATED]" }
    }
    elseif ($ccds -gt 1) {
        if ($ArchGeneration -eq 'Zen5') { "AMD Ryzen 9 9900X ${coreCount}-Core Processor [SIMULATED]" }
        else { "AMD Ryzen 9 7900X ${coreCount}-Core Processor [SIMULATED]" }
    }
    else {
        if ($ArchGeneration -eq 'Zen5') {
            if ($coreCount -eq 8) { "AMD Ryzen 7 9700X ${coreCount}-Core Processor [SIMULATED]" }
            else { "AMD Ryzen 5 9600X ${coreCount}-Core Processor [SIMULATED]" }
        }
        else { "AMD Ryzen 5 8400F ${coreCount}-Core Processor [SIMULATED]" }
    }

    $codeName = if ($ArchGeneration -eq 'Zen5') { 'GraniteRidge' } elseif ($IsX3d -or $ccds -gt 1) { 'Raphael' } else { 'Phoenix' }
    $family = if ($ArchGeneration -eq 'Zen5') { 'FAMILY_1AH' } else { 'FAMILY_19H' }

    $offsets = @{}
    for ($i = 0; $i -lt $coreCount; $i++) {
        $offsets["$i"] = if ($null -ne $InitialOffsets -and $i -lt $InitialOffsets.Count) { [int]$InitialOffsets[$i] } else { 0 }
    }

    $currentCs = [ordered]@{
        Min  = [ordered]@{ low = 0; med = 0; high = 0 }
        Low  = [ordered]@{ low = 0; med = 0; high = 0 }
        Med  = [ordered]@{ low = 0; med = 0; high = 0 }
        High = [ordered]@{ low = 0; med = 0; high = 0 }
        Max  = [ordered]@{ low = 0; med = 0; high = 0 }
    }

    $script:SimState = [PSCustomObject]@{
        Enabled                    = $true
        CoreCount                  = $coreCount
        ThreadsPerCore             = $tpc
        Ccds                       = $ccds
        CoreCcds                   = $coreCcds
        PhysicalSlots              = $physSlots
        CoreApicIds                = $coreApicIds
        CoreOsThreads              = $coreOsThreads
        IsX3d                      = [bool]$IsX3d
        ArchGeneration             = $ArchGeneration
        RecommendedMaxTempC        = $recMaxTemp
        CpuName                    = $cpuName
        CodeName                   = $codeName
        Family                     = $family
        MbVendor                   = $MbVendor
        MbName                     = $MbName
        Ccd1TempOffsetC            = $Ccd1TempOffsetC
        TrueCrashLimits            = $TrueCrashLimits
        ClockStretchKnees          = $knees
        CombinedPenalty            = $penalties
        CliffWakeLimits            = $CliffWakeLimits
        SimulateHardCrashCore      = $SimulateHardCrashCore
        SimulateHardCrashAtOrBelow = $SimulateHardCrashAtOrBelow
        CurrentOffsets             = $offsets
        TrueCurveShaperMedLimit    = $TrueCurveShaperMedLimit
        TrueCurveShaperHighLimit   = $TrueCurveShaperHighLimit
        TrueCurveShaperMaxLimit    = $TrueCurveShaperMaxLimit
        CurveShaperLocked          = [bool]$CurveShaperLocked
        CurrentCurveShaper         = $currentCs
        CurrentFmaxMhz             = if ($InitialFmaxMhz -gt 0) { $InitialFmaxMhz } else { 4950 }
        OriginalFmaxMhz            = if ($InitialFmaxMhz -gt 0) { $InitialFmaxMhz } else { 4950 }
        FmaxClampCount             = 0
        FmaxRestoreCount           = 0
        FmaxClampEvents            = [System.Collections.Generic.List[string]]::new()
        C0HandoffEnterCount        = 0
        C0HandoffSuspendCount      = 0
        C0HandoffResumeCount       = 0
        C0HandoffActive            = $false
        CurrentPptW                = 88
        CurrentTdcA                = 75
        CurrentEdcA                = 150
        CurrentScalar              = 1
        BaseTempC                  = $BaseTempC
        HardCrashCount             = 0
    }
}

function Convert-SimCurveShaperToSnapshot {
    param($SimState)
    if ($null -eq $SimState -or $SimState.ArchGeneration -ne 'Zen5') {
        return [PSCustomObject]@{
            supported  = $false
            hasNonZero = $false
            tiers      = @()
        }
    }
    $tierOrder = @('Min', 'Low', 'Med', 'High', 'Max')
    $hasNonZero = $false
    $tiersList = [System.Collections.Generic.List[object]]::new()
    foreach ($tn in $tierOrder) {
        $t = $SimState.CurrentCurveShaper[$tn]
        $lo = [int]$t['low']
        $md = [int]$t['med']
        $hi = [int]$t['high']
        if ($lo -ne 0 -or $md -ne 0 -or $hi -ne 0) { $hasNonZero = $true }
        $tiersList.Add([PSCustomObject]@{
            tier = $tn
            low  = $lo
            med  = $md
            high = $hi
        })
    }
    return [PSCustomObject]@{
        supported  = $true
        hasNonZero = $hasNonZero
        tiers      = $tiersList.ToArray()
    }
}

function Disable-SmuSimulation {
    Stop-AllC0WarmHandoffScopes
    $script:SimState = $null
    Reset-SmuFmaxHandoffCache
}

function Start-HoldC0WorkerProcess {
    param(
        [Parameter(Mandatory)][string]$SmuCtlExe,
        [Parameter(Mandatory)][string]$CoresArg,
        [Parameter(Mandatory)][string]$HoldEventName,
        [Parameter(Mandatory)][string]$ExitEventName,
        [Parameter(Mandatory)][string]$ReadyEventName,
        [Parameter(Mandatory)][System.Threading.EventWaitHandle]$ReadyEvent,
        [Alias('MaxSeconds')]
        [int]$MaxSec = 0,
        [int]$ReadyTimeoutMs = 800
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $SmuCtlExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($tok in @(
        'hold-c0',
        '--cores', $CoresArg,
        '--event', $HoldEventName,
        '--exit-event', $ExitEventName,
        '--ready-event', $ReadyEventName,
        '--parent-pid', "$PID",
        '--max-sec', "$MaxSec"
    )) {
        $psi.ArgumentList.Add($tok)
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) {
        return [PSCustomObject]@{ Started = $false; Ready = $false; Process = $null }
    }

    $ready = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ReadyTimeoutMs) {
        if ($ReadyEvent.WaitOne(20)) {
            $ready = $true
            break
        }
        if ($proc.HasExited) {
            break
        }
    }
    $sw.Stop()

    if ($proc.HasExited) {
        try { $proc.Dispose() } catch {}
        return [PSCustomObject]@{ Started = $false; Ready = $false; Process = $null }
    }
    return [PSCustomObject]@{ Started = $true; Ready = $ready; Process = $proc }
}

function Start-C0WarmHandoffScope {
    param(
        [Parameter(Mandatory)]$Config,
        [int[]]$Cores = @(),
        [switch]$AllCores,
        [Alias('MaxSeconds')]
        [int]$MaxSec = 0
    )
    $cfgSafety = Get-Prop $Config 'Safety' $null
    $enabled = [bool](Get-Prop $cfgSafety 'c0WarmHandoffEnabled' $true)
    if (-not $enabled) { return $null }

    $coresArg = if ($AllCores -or $Cores.Count -eq 0) {
        'all'
    } else {
        (@($Cores | ForEach-Object { [int]$_ } | Select-Object -Unique | Sort-Object) -join ',')
    }
    $effMaxSec = if ($MaxSec -le 0) { 0 } else { [Math]::Max(1, [Math]::Min(600, $MaxSec)) }
    $guid = [Guid]::NewGuid().ToString('N').Substring(0, 12)

    if (Test-SmuSimulationActive) {
        $script:SimState.C0HandoffEnterCount++
        $script:SimState.C0HandoffActive = $true
        $simScope = [PSCustomObject]@{
            Simulated      = $true
            Active         = $true
            Suspended      = $false
            Stopped        = $false
            CoresArg       = $coresArg
            MaxSec         = $effMaxSec
            StartedUtc     = [DateTime]::UtcNow
            HoldEventName  = "Local\UndervoltyC0Hold_SIM_${PID}_${guid}"
            ExitEventName  = "Local\UndervoltyC0Hold_SIM_${PID}_${guid}_exit"
            ReadyEventName = "Local\UndervoltyC0Hold_SIM_${PID}_${guid}_ready"
            HoldEvent      = $null
            ExitEvent      = $null
            ReadyEvent     = $null
            Process        = $null
            SmuCtlExe      = ''
        }
        $script:ActiveC0HandoffScopes.Add($simScope)
        return $simScope
    }

    $smuExe = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'SmuCtlExe' '')
    if ([string]::IsNullOrWhiteSpace($smuExe) -or (-not (Test-Path -Path $smuExe))) {
        return $null
    }

    $baseName = "Local\UndervoltyC0Hold_${PID}_${guid}"
    $holdName = $baseName
    $exitName = "${baseName}_exit"
    $readyName = "${baseName}_ready"

    $holdEv = $null
    $exitEv = $null
    $readyEv = $null
    try {
        $holdEv = [System.Threading.EventWaitHandle]::new($true, [System.Threading.EventResetMode]::ManualReset, $holdName)
        $exitEv = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $exitName)
        $readyEv = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $readyName)

        $launch = Start-HoldC0WorkerProcess -SmuCtlExe $smuExe -CoresArg $coresArg `
            -HoldEventName $holdName -ExitEventName $exitName -ReadyEventName $readyName `
            -ReadyEvent $readyEv -MaxSec $effMaxSec -ReadyTimeoutMs 800

        if (-not $launch.Started -or $null -eq $launch.Process) {
            try { $holdEv.Dispose() } catch {}
            try { $exitEv.Dispose() } catch {}
            try { $readyEv.Dispose() } catch {}
            return $null
        }

        $scope = [PSCustomObject]@{
            Simulated      = $false
            Active         = $true
            Suspended      = $false
            Stopped        = $false
            CoresArg       = $coresArg
            MaxSec         = $effMaxSec
            StartedUtc     = [DateTime]::UtcNow
            HoldEventName  = $holdName
            ExitEventName  = $exitName
            ReadyEventName = $readyName
            HoldEvent      = $holdEv
            ExitEvent      = $exitEv
            ReadyEvent     = $readyEv
            Process        = $launch.Process
            SmuCtlExe      = $smuExe
        }
        $script:ActiveC0HandoffScopes.Add($scope)
        return $scope
    }
    catch {
        if ($null -ne $exitEv) { try { [void]$exitEv.Set() } catch {} }
        if ($null -ne $holdEv) { try { $holdEv.Dispose() } catch {} }
        if ($null -ne $exitEv) { try { $exitEv.Dispose() } catch {} }
        if ($null -ne $readyEv) { try { $readyEv.Dispose() } catch {} }
        return $null
    }
}

function Suspend-C0WarmHandoffScope {
    param($Scope)
    if ($null -eq $Scope -or $Scope.Stopped -or $Scope.Suspended) { return }
    $Scope.Suspended = $true
    $Scope.Active = $false
    if ($Scope.Simulated) {
        if (Test-SmuSimulationActive) {
            $script:SimState.C0HandoffSuspendCount++
            $script:SimState.C0HandoffActive = $false
        }
        return
    }
    if ($null -ne $Scope.HoldEvent) {
        try { [void]$Scope.HoldEvent.Reset() } catch {}
    }
}

function Resume-C0WarmHandoffScope {
    param(
        $Scope,
        [int]$SettleMs = 20
    )
    if ($null -eq $Scope -or $Scope.Stopped) { return }
    $wasSuspended = [bool]$Scope.Suspended
    $Scope.Suspended = $false
    $Scope.Active = $true

    if ($Scope.Simulated) {
        if ($wasSuspended -and (Test-SmuSimulationActive)) {
            $script:SimState.C0HandoffResumeCount++
            $script:SimState.C0HandoffActive = $true
        }
        elseif (Test-SmuSimulationActive) {
            $script:SimState.C0HandoffActive = $true
        }
        return
    }

    if ($null -ne $Scope.HoldEvent) {
        try { [void]$Scope.HoldEvent.Set() } catch {}
    }

    # If the hold-c0 helper exited during a long (>180s) stage, OR is within 10s of --max-sec expiry,
    # recycle seamlessly while keeping the same named events so it never expires mid-SMU-write.
    $needsRespawn = ($null -eq $Scope.Process)
    $nearExpiry = $false
    if (-not $needsRespawn) {
        try { $needsRespawn = [bool]$Scope.Process.HasExited } catch { $needsRespawn = $true }
    }
    if (-not $needsRespawn -and $Scope.MaxSec -ge 15) {
        $startedUtcVal = Get-Prop $Scope 'StartedUtc' $null
        if ($startedUtcVal -is [DateTime] -and (([DateTime]::UtcNow - $startedUtcVal).TotalSeconds -ge ($Scope.MaxSec - 10))) {
            $nearExpiry = $true
            $needsRespawn = $true
        }
    }
    if ($needsRespawn -and (-not [string]::IsNullOrWhiteSpace($Scope.SmuCtlExe)) -and (Test-Path -Path $Scope.SmuCtlExe)) {
        if ($null -ne $Scope.Process) {
            if ($nearExpiry) {
                try {
                    if (-not $Scope.Process.HasExited) {
                        if ($null -ne $Scope.ExitEvent) { [void]$Scope.ExitEvent.Set() }
                        if (-not $Scope.Process.WaitForExit(300)) {
                            $Scope.Process.Kill($true)
                            $Scope.Process.WaitForExit(1000) | Out-Null
                        }
                    }
                } catch {}
            }
            try { $Scope.Process.Dispose() } catch {}
            $Scope.Process = $null
        }
        try { if ($null -ne $Scope.ExitEvent) { [void]$Scope.ExitEvent.Reset() } } catch {}
        try { if ($null -ne $Scope.ReadyEvent) { [void]$Scope.ReadyEvent.Reset() } } catch {}
        try {
            $reLaunch = Start-HoldC0WorkerProcess -SmuCtlExe $Scope.SmuCtlExe -CoresArg $Scope.CoresArg `
                -HoldEventName $Scope.HoldEventName -ExitEventName $Scope.ExitEventName -ReadyEventName $Scope.ReadyEventName `
                -ReadyEvent $Scope.ReadyEvent -MaxSec $Scope.MaxSec -ReadyTimeoutMs 800
            if ($reLaunch.Started) {
                $Scope.Process = $reLaunch.Process
                $Scope.StartedUtc = [DateTime]::UtcNow
            }
        } catch {}
    }

    if ($SettleMs -gt 0) {
        Start-Sleep -Milliseconds $SettleMs
    }
}

function Stop-C0WarmHandoffScope {
    param($Scope)
    if ($null -eq $Scope) { return }
    [void]$script:ActiveC0HandoffScopes.Remove($Scope)
    if ($Scope.Stopped) { return }
    $Scope.Stopped = $true
    $Scope.Active = $false
    $Scope.Suspended = $false

    if ($Scope.Simulated) {
        if (Test-SmuSimulationActive) {
            $script:SimState.C0HandoffActive = $false
        }
        return
    }

    if ($null -ne $Scope.ExitEvent) {
        try { [void]$Scope.ExitEvent.Set() } catch {}
    }
    if ($null -ne $Scope.HoldEvent) {
        try { [void]$Scope.HoldEvent.Reset() } catch {}
    }

    if ($null -ne $Scope.Process) {
        try {
            if (-not $Scope.Process.HasExited) {
                if (-not $Scope.Process.WaitForExit(300)) {
                    $Scope.Process.Kill($true)
                    $Scope.Process.WaitForExit(1000) | Out-Null
                }
            }
        } catch {}
        try { $Scope.Process.Dispose() } catch {}
        $Scope.Process = $null
    }

    if ($null -ne $Scope.ReadyEvent) { try { $Scope.ReadyEvent.Dispose() } catch {}; $Scope.ReadyEvent = $null }
    if ($null -ne $Scope.ExitEvent)  { try { $Scope.ExitEvent.Dispose() } catch {};  $Scope.ExitEvent = $null }
    if ($null -ne $Scope.HoldEvent)  { try { $Scope.HoldEvent.Dispose() } catch {};  $Scope.HoldEvent = $null }
}

function Stop-AllC0WarmHandoffScopes {
    if ($null -eq $script:ActiveC0HandoffScopes -or $script:ActiveC0HandoffScopes.Count -eq 0) { return }
    $snapshot = @($script:ActiveC0HandoffScopes.ToArray())
    foreach ($sc in $snapshot) {
        try { Stop-C0WarmHandoffScope -Scope $sc } catch {}
    }
    $script:ActiveC0HandoffScopes.Clear()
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
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSec = 0
    )
    $exe = $Config.Paths.SmuCtlExe
    if (-not (Test-Path $exe)) {
        throw "SmuCtl.exe not found at '$exe'. Run scripts/Setup-Environment.ps1 or build src/SmuCtl first."
    }

    if ($TimeoutSec -le 0) {
        $TimeoutSec = 30
        if ($Arguments.Count -gt 0 -and $Arguments[0] -eq 'selftest') {
            $TimeoutSec = 90
        }
        else {
            for ($ai = 0; $ai -lt ($Arguments.Count - 1); $ai++) {
                if ($Arguments[$ai] -eq '--duration-sec') {
                    $durVal = 0
                    if ([int]::TryParse([string]$Arguments[$ai + 1], [ref]$durVal) -and $durVal -gt 0) {
                        $TimeoutSec = [Math]::Max(45, $durVal + 30)
                    }
                }
            }
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    foreach ($arg in $Arguments) {
        $psi.ArgumentList.Add([string]$arg)
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutSec * 1000)

    if (-not $exited) {
        try { $proc.Kill($true) } catch {}
        try { $proc.Dispose() } catch {}
        $msg = "SmuCtl ($($Arguments -join ' ')) timed out after ${TimeoutSec}s and was terminated."
        return [PSCustomObject]@{
            ExitCode = 124
            Json     = [PSCustomObject]@{ ok = $false; error = 'SMUCTL_TIMEOUT'; message = $msg }
            Raw      = ''
        }
    }

    $stdOut = if ($outTask.Wait(3000)) { $outTask.Result } else { '' }
    $stdErr = if ($errTask.Wait(1500)) { $errTask.Result } else { '' }
    $exitCode = [int]$proc.ExitCode
    $proc.Dispose()

    $rawText = $stdOut.Trim()
    if ([string]::IsNullOrWhiteSpace($rawText) -and (-not [string]::IsNullOrWhiteSpace($stdErr))) {
        $rawText = $stdErr.Trim()
    }

    $parsed = $null
    try {
        $parsed = $rawText | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $combinedMsg = if (-not [string]::IsNullOrWhiteSpace($stdErr)) { "$rawText`n$($stdErr.Trim())".Trim() } else { $rawText }
        $parsed = [PSCustomObject]@{
            ok      = ($exitCode -eq 0)
            error   = 'INVALID_JSON'
            message = $combinedMsg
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
        $hasNonZero = (@($s.CurrentOffsets.Values | Where-Object { [int]$_ -ne 0 }).Count -gt 0)
        $cores = for ($i = 0; $i -lt $s.CoreCount; $i++) {
            [PSCustomObject]@{
                logicalCore      = $i
                physicalSlot     = $s.PhysicalSlots[$i]
                ccd              = $s.CoreCcds[$i]
                ccx              = $s.CoreCcds[$i]
                osThreads        = @($s.CoreOsThreads[$i])
                apicIds          = @($s.CoreApicIds[$i])
                cppcPerfRank     = [Math]::Max(100, 196 - $i * 4)
                coOffset         = [int]$s.CurrentOffsets["$i"]
                reportedClockMhz = [double]$s.CurrentFmaxMhz
            }
        }
        $ccd1IdleTemp = if ($s.Ccds -gt 1) { [Math]::Round(41.0 + $s.Ccd1TempOffsetC, 2) } else { $null }
        return [PSCustomObject]@{
            ok           = $true
            timestampUtc = [DateTime]::UtcNow.ToString('O')
            cpu          = [PSCustomObject]@{
                name                = $s.CpuName
                vendor              = 'AuthenticAMD'
                codeName            = $s.CodeName
                cpuid               = if ($s.ArchGeneration -eq 'Zen5') { '0x00B40F40' } else { '0x00A70F52' }
                family              = $s.Family
                model               = if ($s.ArchGeneration -eq 'Zen5') { '0x44' } else { '0x75' }
                stepping            = 2
                smuVersion          = if ($s.ArchGeneration -eq 'Zen5') { '98.80.0' } else { '76.80.0' }
                smuType             = if ($s.CodeName -eq 'Phoenix') { 'TYPE_APU2' } else { 'TYPE_CPU4' }
                isApuSmu            = ($s.CodeName -eq 'Phoenix')
                isX3d               = [bool]$s.IsX3d
                archGeneration      = $s.ArchGeneration
                recommendedMaxTempC = [double]$s.RecommendedMaxTempC
                mbVendor            = $s.MbVendor
                mbName              = $s.MbName
                biosVersion         = '2503'
                agesaVersion        = 'ComboAm5PI 1.3.0.1'
            }
            topology = [PSCustomObject]@{
                physicalCores  = $s.CoreCount
                logicalThreads = $s.CoreCount * $s.ThreadsPerCore
                threadsPerCore = $s.ThreadsPerCore
                ccds           = $s.Ccds
                ccxs           = $s.Ccds
                coresPerCcx    = 8
                topologySource = 'smn_fuses+x2apic'
                coreDisableMap = @('0x50')
            }
            pbo = [PSCustomObject]@{
                coMin            = -50
                coMax            = 50
                fmaxMhz          = $s.CurrentFmaxMhz
                pboScalar        = $s.CurrentScalar
                ocMode           = $false
                isExpoActive     = $true
                hasNonZeroCo     = $hasNonZero
                fusedPowerLimitW = if ($s.Ccds -gt 1) { 170 } else { 88 }
                fusedLimits      = [PSCustomObject]@{
                    powerLimit       = if ($s.Ccds -gt 1) { 170 } else { 88 }
                    slowLimit        = if ($s.Ccds -gt 1) { 170 } else { 88 }
                    fastLimit        = if ($s.Ccds -gt 1) { 170 } else { 88 }
                    vrmVddTdcCurrent = if ($s.Ccds -gt 1) { 125 } else { 75 }
                }
            }
            memoryAndFabric = [PSCustomObject]@{
                fclkMhz    = 2000.0
                uclkMhz    = 3000.0
                mclkMhz    = 3000.0
                vddcrSocV  = 1.20
                uclkMode   = '1:1'
                expoActive = $true
            }
            curveShaper = (Convert-SimCurveShaperToSnapshot -SimState $s)
            clocksAndPower = [PSCustomObject]@{
                bclkMhz   = 100.0
                fclkMhz   = 2000.0
                uclkMhz   = 3000.0
                mclkMhz   = 3000.0
                vddcrSocV = 1.20
                tctlC     = 42.0
                ccd0TempC = 41.0
                ccd1TempC = $ccd1IdleTemp
            }
            cores = $cores
        }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('info')
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        throw "SmuCtl info failed (exit $($res.ExitCode)): $(Get-Prop $res.Json 'message' $res.Raw)"
    }
    return $res.Json
}

function Get-SmuCo {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        $copy = @{}
        $hasNonZero = $false
        foreach ($k in $script:SimState.CurrentOffsets.Keys) {
            $v = [int]$script:SimState.CurrentOffsets[$k]
            $copy[$k] = $v
            if ($v -ne 0) { $hasNonZero = $true }
        }
        return [PSCustomObject]@{
            ok               = $true
            hasNonZeroCo     = $hasNonZero
            offsetsByLogical = [PSCustomObject]$copy
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('get-co')
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        throw "SmuCtl get-co failed: $(Get-Prop $res.Json 'message' $res.Raw)"
    }
    return $res.Json
}

function Sync-SmuFmaxClampResult {
    param(
        $SmuResult,
        [int]$ClampFmaxMhz = 0,
        [switch]$KeepClamped
    )
    if ($null -eq $SmuResult) { return }
    $fc = Get-Prop $SmuResult 'fmaxClamp' $null
    if ($null -eq $fc) { return }

    $note = [string](Get-Prop $fc 'note' '')
    $mismatch = [bool](Get-Prop $fc 'restoreMismatch' $false)
    if ($note -in @('smu_rejected', 'skipped_dual_ccd_x3d', 'skipped_locked_7000x3d') -or $mismatch) {
        $script:FmaxHandoffState['UnsupportedCached'] = $true
    }

    $applied = [bool](Get-Prop $fc 'applied' $false)
    $restored = [bool](Get-Prop $fc 'restored' $false)
    $origFm = [int](Get-Prop $fc 'originalFmaxMhz' 0)
    $reqFm = [int](Get-Prop $fc 'requestedMhz' $ClampFmaxMhz)

    if ($KeepClamped) {
        if ($applied -or $note -eq 'already_clamped') {
            $script:FmaxHandoffState['IsClamped'] = $true
            if ($reqFm -gt 0) { $script:FmaxHandoffState['ClampMhz'] = $reqFm }
            if ([int]$script:FmaxHandoffState['OriginalFmaxMhz'] -le 0 -and $origFm -gt $reqFm) {
                $script:FmaxHandoffState['OriginalFmaxMhz'] = $origFm
            }
        }
    }
    elseif ($restored) {
        $script:FmaxHandoffState['IsClamped'] = $false
    }
}

function Set-SmuCoIsolate {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][int]$Core,
        [Parameter(Mandatory)][int]$Offset,
        [int]$ClampFmaxMhz = 0,
        [int]$RestoreFmaxMhz = 0,
        [switch]$KeepClamped,
        [switch]$ForceFmaxClamp
    )
    $effectiveRestore = if ($KeepClamped) {
        0
    } elseif ($RestoreFmaxMhz -gt 0) {
        $RestoreFmaxMhz
    } elseif ([bool]$script:FmaxHandoffState['IsClamped'] -and [int]$script:FmaxHandoffState['OriginalFmaxMhz'] -gt 0) {
        [int]$script:FmaxHandoffState['OriginalFmaxMhz']
    } else {
        0
    }
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $isDualCcdX3d = ($s.IsX3d -and ($s.Ccds -ge 2 -or $s.CoreCount -gt 8))
        $allowClamp = (-not ($s.IsX3d -and $s.ArchGeneration -ne 'Zen5')) -and ((-not $isDualCcdX3d) -or $ForceFmaxClamp)
        if ($allowClamp -and $ClampFmaxMhz -gt 0 -and $s.CurrentFmaxMhz -gt $ClampFmaxMhz) {
            $prevFm = [int]$s.CurrentFmaxMhz
            $s.FmaxClampCount++
            $s.FmaxClampEvents.Add("isolate-co:clamp:$ClampFmaxMhz")
            if ($KeepClamped) {
                $s.CurrentFmaxMhz = $ClampFmaxMhz
                $script:FmaxHandoffState['IsClamped'] = $true
                if ([int]$script:FmaxHandoffState['OriginalFmaxMhz'] -le 0) {
                    $script:FmaxHandoffState['OriginalFmaxMhz'] = $prevFm
                }
                $script:FmaxHandoffState['ClampMhz'] = $ClampFmaxMhz
            } else {
                $restoreTarget = if ($effectiveRestore -gt 0) { $effectiveRestore } else { $prevFm }
                $s.CurrentFmaxMhz = $restoreTarget
                $s.FmaxRestoreCount++
                $s.FmaxClampEvents.Add("isolate-co:restore:$restoreTarget")
                $script:FmaxHandoffState['IsClamped'] = $false
            }
        }
        elseif ($allowClamp -and (-not $KeepClamped) -and $effectiveRestore -gt 0 -and $s.CurrentFmaxMhz -lt $effectiveRestore) {
            $s.CurrentFmaxMhz = $effectiveRestore
            $s.FmaxRestoreCount++
            $s.FmaxClampEvents.Add("isolate-co:restore:$effectiveRestore")
            $script:FmaxHandoffState['IsClamped'] = $false
        }
        for ($i = 0; $i -lt $s.CoreCount; $i++) {
            $s.CurrentOffsets["$i"] = if ($i -eq $Core) { $Offset } else { 0 }
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true; core = $Core; offset = $Offset }
    }
    $argsList = [System.Collections.Generic.List[string]]::new()
    foreach ($tok in @('isolate-co', '--core', "$Core", '--offset', "$Offset")) { $argsList.Add($tok) }
    if (-not [bool]$script:FmaxHandoffState['UnsupportedCached']) {
        if ($ClampFmaxMhz -gt 0) {
            $argsList.Add('--clamp-fmax')
            $argsList.Add("$ClampFmaxMhz")
            if ($KeepClamped) { $argsList.Add('--keep-clamped') }
            if ($ForceFmaxClamp) { $argsList.Add('--force-fmax-clamp') }
        }
        if ($effectiveRestore -gt 0) {
            $argsList.Add('--restore-fmax')
            $argsList.Add("$effectiveRestore")
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList.ToArray()
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        throw "SmuCtl isolate-co (core $Core, offset $Offset) failed: $($res.Raw)"
    }
    Sync-SmuFmaxClampResult -SmuResult $res.Json -ClampFmaxMhz $ClampFmaxMhz -KeepClamped:$KeepClamped
    return $res.Json
}

function Set-SmuCoMap {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][System.Collections.IDictionary]$OffsetMap,
        [int]$ClampFmaxMhz = 0,
        [int]$RestoreFmaxMhz = 0,
        [switch]$KeepClamped,
        [switch]$ForceFmaxClamp
    )
    $effectiveRestore = if ($KeepClamped) {
        0
    } elseif ($RestoreFmaxMhz -gt 0) {
        $RestoreFmaxMhz
    } elseif ([bool]$script:FmaxHandoffState['IsClamped'] -and [int]$script:FmaxHandoffState['OriginalFmaxMhz'] -gt 0) {
        [int]$script:FmaxHandoffState['OriginalFmaxMhz']
    } else {
        0
    }
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $isDualCcdX3d = ($s.IsX3d -and ($s.Ccds -ge 2 -or $s.CoreCount -gt 8))
        $allowClamp = (-not ($s.IsX3d -and $s.ArchGeneration -ne 'Zen5')) -and ((-not $isDualCcdX3d) -or $ForceFmaxClamp)
        if ($allowClamp -and $ClampFmaxMhz -gt 0 -and $s.CurrentFmaxMhz -gt $ClampFmaxMhz) {
            $prevFm = [int]$s.CurrentFmaxMhz
            $s.FmaxClampCount++
            $s.FmaxClampEvents.Add("set-co:clamp:$ClampFmaxMhz")
            if ($KeepClamped) {
                $s.CurrentFmaxMhz = $ClampFmaxMhz
                $script:FmaxHandoffState['IsClamped'] = $true
                if ([int]$script:FmaxHandoffState['OriginalFmaxMhz'] -le 0) {
                    $script:FmaxHandoffState['OriginalFmaxMhz'] = $prevFm
                }
                $script:FmaxHandoffState['ClampMhz'] = $ClampFmaxMhz
            } else {
                $restoreTarget = if ($effectiveRestore -gt 0) { $effectiveRestore } else { $prevFm }
                $s.CurrentFmaxMhz = $restoreTarget
                $s.FmaxRestoreCount++
                $s.FmaxClampEvents.Add("set-co:restore:$restoreTarget")
                $script:FmaxHandoffState['IsClamped'] = $false
            }
        }
        elseif ($allowClamp -and (-not $KeepClamped) -and $effectiveRestore -gt 0 -and $s.CurrentFmaxMhz -lt $effectiveRestore) {
            $s.CurrentFmaxMhz = $effectiveRestore
            $s.FmaxRestoreCount++
            $s.FmaxClampEvents.Add("set-co:restore:$effectiveRestore")
            $script:FmaxHandoffState['IsClamped'] = $false
        }
        foreach ($k in $OffsetMap.Keys) {
            $s.CurrentOffsets["$k"] = [int]$OffsetMap[$k]
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true }
    }
    $pairs = ($OffsetMap.Keys | Sort-Object { [int]$_ } | ForEach-Object { "${_}:$($OffsetMap[$_])" }) -join ','
    $argsList = [System.Collections.Generic.List[string]]::new()
    foreach ($tok in @('set-co', '--map', $pairs)) { $argsList.Add($tok) }
    if (-not [bool]$script:FmaxHandoffState['UnsupportedCached']) {
        if ($ClampFmaxMhz -gt 0) {
            $argsList.Add('--clamp-fmax')
            $argsList.Add("$ClampFmaxMhz")
            if ($KeepClamped) { $argsList.Add('--keep-clamped') }
            if ($ForceFmaxClamp) { $argsList.Add('--force-fmax-clamp') }
        }
        if ($effectiveRestore -gt 0) {
            $argsList.Add('--restore-fmax')
            $argsList.Add("$effectiveRestore")
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList.ToArray()
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        throw "SmuCtl set-co ($pairs) failed: $($res.Raw)"
    }
    Sync-SmuFmaxClampResult -SmuResult $res.Json -ClampFmaxMhz $ClampFmaxMhz -KeepClamped:$KeepClamped
    return $res.Json
}

function Reset-SmuCo {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$ClampFmaxMhz = 0,
        [int]$RestoreFmaxMhz = 0,
        [switch]$ForceFmaxClamp
    )
    $effectiveRestore = if ($RestoreFmaxMhz -gt 0) {
        $RestoreFmaxMhz
    } elseif ([bool]$script:FmaxHandoffState['IsClamped'] -and [int]$script:FmaxHandoffState['OriginalFmaxMhz'] -gt 0) {
        [int]$script:FmaxHandoffState['OriginalFmaxMhz']
    } else {
        0
    }
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $isDualCcdX3d = ($s.IsX3d -and ($s.Ccds -ge 2 -or $s.CoreCount -gt 8))
        $allowClamp = (-not ($s.IsX3d -and $s.ArchGeneration -ne 'Zen5')) -and ((-not $isDualCcdX3d) -or $ForceFmaxClamp)
        if ($allowClamp -and $ClampFmaxMhz -gt 0 -and $s.CurrentFmaxMhz -gt $ClampFmaxMhz) {
            $prevFm = [int]$s.CurrentFmaxMhz
            $s.FmaxClampCount++
            $s.FmaxClampEvents.Add("reset-co:clamp:$ClampFmaxMhz")
            $restoreTarget = if ($effectiveRestore -gt 0) { $effectiveRestore } else { $prevFm }
            $s.CurrentFmaxMhz = $restoreTarget
            $s.FmaxRestoreCount++
            $s.FmaxClampEvents.Add("reset-co:restore:$restoreTarget")
            $script:FmaxHandoffState['IsClamped'] = $false
        }
        elseif ($allowClamp -and $effectiveRestore -gt 0 -and $s.CurrentFmaxMhz -lt $effectiveRestore) {
            $s.CurrentFmaxMhz = $effectiveRestore
            $s.FmaxRestoreCount++
            $s.FmaxClampEvents.Add("reset-co:restore:$effectiveRestore")
            $script:FmaxHandoffState['IsClamped'] = $false
        }
        for ($i = 0; $i -lt $s.CoreCount; $i++) {
            $s.CurrentOffsets["$i"] = 0
        }
        return [PSCustomObject]@{ ok = $true; simulated = $true }
    }
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('reset-co')
    if (-not [bool]$script:FmaxHandoffState['UnsupportedCached']) {
        if ($ClampFmaxMhz -gt 0) {
            $argsList.Add('--clamp-fmax')
            $argsList.Add("$ClampFmaxMhz")
            if ($ForceFmaxClamp) { $argsList.Add('--force-fmax-clamp') }
        }
        if ($effectiveRestore -gt 0) {
            $argsList.Add('--restore-fmax')
            $argsList.Add("$effectiveRestore")
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList.ToArray()
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        throw "SmuCtl reset-co failed: $($res.Raw)"
    }
    Sync-SmuFmaxClampResult -SmuResult $res.Json -ClampFmaxMhz $ClampFmaxMhz
    if ($effectiveRestore -gt 0) {
        $script:FmaxHandoffState['IsClamped'] = $false
    }
    return $res.Json
}

function Enter-SmuFmaxHandoffClamp {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$OriginalFmaxMhz = 0,
        [int]$ClampMhz = 3800,
        [bool]$IsX3d = $false,
        [string]$ArchGeneration = 'Zen5',
        [int]$Ccds = 1,
        [bool]$IsPboBoostActive = $false,
        [Nullable[bool]]$AllowFmaxClampWithPboBoost = $null,
        [switch]$ForceFmaxClamp
    )
    if ($ClampMhz -le 0 -or $OriginalFmaxMhz -le $ClampMhz -or $OriginalFmaxMhz -gt 8000) {
        return $false
    }
    # Zen 4 7000X3D locks SetFMax in SMU unconditionally
    if ($IsX3d -and ($ArchGeneration -ine 'Zen5')) {
        return $false
    }
    # Asymmetric Dual-CCD X3D (9900X3D/9950X3D) skips global SetFMax by default (uses C0 warm handoff instead)
    if ((-not $ForceFmaxClamp) -and $IsX3d -and $Ccds -ge 2) {
        return $false
    }
    if ((-not $ForceFmaxClamp) -and (Test-SmuSimulationActive) -and $script:SimState.IsX3d -and ($script:SimState.Ccds -ge 2 -or $script:SimState.CoreCount -gt 8)) {
        return $false
    }
    # Protect BIOS +FMax PBO boost override (+200 MHz etc.) from global SetFMax restore clobber unless explicitly opted in
    $allowBoostClamp = if ($null -ne $AllowFmaxClampWithPboBoost) {
        [bool]$AllowFmaxClampWithPboBoost
    } else {
        [bool](Get-Prop (Get-Prop $Config 'Safety' $null) 'allowFmaxClampWithPboBoost' $false)
    }
    if ((-not $ForceFmaxClamp) -and $IsPboBoostActive -and (-not $allowBoostClamp)) {
        return $false
    }
    if ([bool]$script:FmaxHandoffState['UnsupportedCached']) {
        return $false
    }
    if ([bool]$script:FmaxHandoffState['IsClamped']) {
        return $true
    }

    try {
        $r = Set-SmuPbo -Config $Config -Fmax $ClampMhz
        if ([bool](Get-Prop $r 'ok' $false)) {
            $script:FmaxHandoffState['IsClamped'] = $true
            $script:FmaxHandoffState['OriginalFmaxMhz'] = $OriginalFmaxMhz
            $script:FmaxHandoffState['ClampMhz'] = $ClampMhz
            if (Test-SmuSimulationActive) {
                $script:SimState.FmaxClampCount++
                $script:SimState.FmaxClampEvents.Add("handoff:clamp:$ClampMhz")
            }
            else {
                Start-Sleep -Milliseconds 15
            }
            return $true
        }
        else {
            if (-not (Test-SmuSimulationActive)) {
                $script:FmaxHandoffState['UnsupportedCached'] = $true
            }
            return $false
        }
    }
    catch {
        if (-not (Test-SmuSimulationActive)) {
            $script:FmaxHandoffState['UnsupportedCached'] = $true
        }
        return $false
    }
}

function Exit-SmuFmaxHandoffClamp {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$FallbackOriginalFmaxMhz = 0
    )
    $wasClamped = [bool]$script:FmaxHandoffState['IsClamped']
    $orig = [int]$script:FmaxHandoffState['OriginalFmaxMhz']
    if ($orig -le 0 -and $FallbackOriginalFmaxMhz -gt 0) {
        $orig = $FallbackOriginalFmaxMhz
    }
    if (-not $wasClamped) {
        return $false
    }
    $script:FmaxHandoffState['IsClamped'] = $false
    if ($orig -lt 3000 -or $orig -gt 8000) {
        return $false
    }
    try {
        $r = Set-SmuPbo -Config $Config -Fmax $orig
        if ([bool](Get-Prop $r 'ok' $false)) {
            if (Test-SmuSimulationActive) {
                $script:SimState.FmaxRestoreCount++
                $script:SimState.FmaxClampEvents.Add("handoff:restore:$orig")
            }
            else {
                # Verify live SMU readback did not silently cap +200 MHz boost back down to fused stock ceiling
                foreach ($ap in @(Get-Prop $r 'applied' @())) {
                    if ([string](Get-Prop $ap 'parameter' '') -eq 'fmax_mhz') {
                        $stTxt = [string](Get-Prop $ap 'status' '')
                        if ($stTxt -match 'readback=(\d+)') {
                            $rbMhz = [int]$Matches[1]
                            if ($rbMhz -gt 0 -and ($rbMhz + 25) -lt $orig) {
                                $script:FmaxHandoffState['UnsupportedCached'] = $true
                            }
                        }
                    }
                }
                Start-Sleep -Milliseconds 10
            }
            return $true
        }
    } catch {}
    return $false
}

function Get-SmuCurveShaper {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $snap = Convert-SimCurveShaperToSnapshot -SimState $s
        return [PSCustomObject]@{
            ok             = $true
            archGeneration = $s.ArchGeneration
            supported      = $snap.supported
            hasNonZero     = $snap.hasNonZero
            tiers          = $snap.tiers
            simulated      = $true
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('get-cs')
    return $res.Json
}

function Set-SmuCurveShaper {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Spec,
        [switch]$NoVerify
    )
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        if ($s.ArchGeneration -ne 'Zen5') {
            return [PSCustomObject]@{
                ok        = $false
                supported = $false
                error     = 'CURVE_SHAPER_UNSUPPORTED'
                message   = "Curve Shaper is not supported on $($s.ArchGeneration)."
                simulated = $true
            }
        }
        if ([bool](Get-Prop $s 'CurveShaperLocked' $false)) {
            $snapLocked = Convert-SimCurveShaperToSnapshot -SimState $s
            return [PSCustomObject]@{
                ok        = $false
                supported = $true
                error     = 'CURVE_SHAPER_WRITE_REJECTED'
                status    = 'CMD_REJECTED_PREREQ'
                tiers     = $snapLocked.tiers
                simulated = $true
            }
        }
        $tierLookup = @{
            '0' = 'Min'; 'min' = 'Min'; 'minimum' = 'Min'
            '1' = 'Low'; 'low' = 'Low'
            '2' = 'Med'; 'med' = 'Med'; 'medium' = 'Med'
            '3' = 'High'; 'high' = 'High'
            '4' = 'Max'; 'max' = 'Max'; 'maximum' = 'Max'
        }
        $entries = @($Spec -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($entries.Count -eq 0) {
            return [PSCustomObject]@{ ok = $false; error = 'INVALID_ARG'; message = 'Empty Curve Shaper spec.'; simulated = $true }
        }
        foreach ($entry in $entries) {
            $kv = $entry -split ':'
            if ($kv.Count -ne 2) {
                return [PSCustomObject]@{ ok = $false; error = 'INVALID_ARG'; message = "Invalid spec entry '$entry'."; simulated = $true }
            }
            $tKey = $kv[0].Trim().ToLowerInvariant()
            if (-not $tierLookup.ContainsKey($tKey)) {
                return [PSCustomObject]@{ ok = $false; error = 'INVALID_ARG'; message = "Unknown tier '$($kv[0])'."; simulated = $true }
            }
            $bands = @($kv[1] -split ',' | ForEach-Object { $_.Trim() })
            if ($bands.Count -ne 3) {
                return [PSCustomObject]@{ ok = $false; error = 'INVALID_ARG'; message = "Expected 3 bands in '$entry'."; simulated = $true }
            }
            $lo = [Math]::Max(-50, [Math]::Min(30, [int]$bands[0]))
            $md = [Math]::Max(-50, [Math]::Min(30, [int]$bands[1]))
            $hi = [Math]::Max(-50, [Math]::Min(30, [int]$bands[2]))
            $tName = $tierLookup[$tKey]
            $s.CurrentCurveShaper[$tName]['low']  = $lo
            $s.CurrentCurveShaper[$tName]['med']  = $md
            $s.CurrentCurveShaper[$tName]['high'] = $hi
        }
        $snapAfter = Convert-SimCurveShaperToSnapshot -SimState $s
        return [PSCustomObject]@{
            ok        = $true
            action    = 'set-cs'
            verified  = (-not $NoVerify)
            tiers     = $snapAfter.tiers
            simulated = $true
        }
    }

    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('set-cs')
    $argsList.Add('--spec')
    $argsList.Add($Spec)
    if ($NoVerify) { $argsList.Add('--no-verify') }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments $argsList.ToArray()
    return $res.Json
}

function Reset-SmuCurveShaper {
    param([Parameter(Mandatory)]$Config)
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        if ($s.ArchGeneration -ne 'Zen5') {
            return [PSCustomObject]@{
                ok        = $true
                action    = 'reset-cs'
                supported = $false
                skipped   = $true
                simulated = $true
            }
        }
        foreach ($tn in @('Min', 'Low', 'Med', 'High', 'Max')) {
            $s.CurrentCurveShaper[$tn]['low']  = 0
            $s.CurrentCurveShaper[$tn]['med']  = 0
            $s.CurrentCurveShaper[$tn]['high'] = 0
        }
        $snapReset = Convert-SimCurveShaperToSnapshot -SimState $s
        return [PSCustomObject]@{
            ok        = $true
            action    = 'reset-cs'
            supported = $true
            verified  = $true
            tiers     = $snapReset.tiers
            simulated = $true
        }
    }
    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('reset-cs')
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
        $avgCo /= [Math]::Max(1, $s.CoreCount)

        # Higher PPT raises temp; negative CO lowers temp
        $pptDelta = ($s.CurrentPptW - 88) * 0.28
        $coCooling = $avgCo * 0.18
        $tctl = [Math]::Round([Math]::Max(40.0, $s.BaseTempC + $pptDelta + $coCooling), 2)
        $ccd0 = [Math]::Round([Math]::Max(38.0, $tctl - 1.0), 2)
        $ccd1 = if ($s.Ccds -gt 1) { [Math]::Round([Math]::Max(38.0, $tctl + $s.Ccd1TempOffsetC), 2) } else { $null }

        $cores = for ($i = 0; $i -lt $s.CoreCount; $i++) {
            $co = [int]$s.CurrentOffsets["$i"]
            $knee = $s.ClockStretchKnees[$i]
            $reported = [Math]::Min([double]$s.CurrentFmaxMhz, 4700.0 + (-$co * 4.5))
            # If pushed past clock stretch knee, effective clock drops sharply!
            $stretch = 0.996
            if ($co -lt $knee) {
                $stretch = [Math]::Max(0.86, 0.995 - (($knee - $co) * 0.015))
            }
            $eff = [Math]::Round($reported * $stretch, 1)
            [PSCustomObject]@{
                logicalCore       = $i
                physicalSlot      = $s.PhysicalSlots[$i]
                reportedClockMhz  = [Math]::Round($reported, 1)
                effectiveClockMhz = $eff
                activeClockMhz    = $eff
                c0ResidencyPct    = 99.5
                stretchRatio      = [Math]::Round($stretch, 4)
                coOffset          = $co
            }
        }

        return [PSCustomObject]@{
            ok     = $true
            latest = [PSCustomObject]@{
                timestampUtc    = [DateTime]::UtcNow.ToString('O')
                tctlC           = $tctl
                ccd0TempC       = $ccd0
                ccd1TempC       = $ccd1
                bclkMhz         = 100.0
                vcoreVidApproxV = [Math]::Round(1.26 + ($avgCo * 0.0035), 4)
                cores           = $cores
            }
        }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('telemetry', '--samples', '1', '--interval-ms', "$IntervalMs")
    if (-not (Get-Prop $res.Json 'ok' $false)) {
        return $null
    }
    return $res.Json
}

function Invoke-SmuAllCoreBench {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$DurationSec = 8
    )
    if (Test-SmuSimulationActive) {
        $s = $script:SimState
        $pptBonusPct = [Math]::Min(0.14, [Math]::Max(-0.05, ($s.CurrentPptW - 88) * 0.0018))
        $fmaxBonusPct = [Math]::Max(-0.04, ($s.CurrentFmaxMhz - 4750) * 0.00018)
        $csAllCoreBonus = 0.0
        if ($s.ArchGeneration -eq 'Zen5' -and $null -ne (Get-Prop $s 'CurrentCurveShaper' $null)) {
            $csM = $s.CurrentCurveShaper['Med']
            $csMMin = [Math]::Min([int]$csM['med'], [int]$csM['high'])
            $trueMedLim = [int](Get-Prop $s 'TrueCurveShaperMedLimit' -12)
            if ($csMMin -lt 0 -and $csMMin -ge $trueMedLim) {
                $csAllCoreBonus += (-$csMMin) * 3.5
            }
            $csH = $s.CurrentCurveShaper['High']
            $csHMin = [Math]::Min([int]$csH['med'], [int]$csH['high'])
            if ($csHMin -lt 0 -and $csHMin -ge [int]$s.TrueCurveShaperHighLimit) {
                $csAllCoreBonus += (-$csHMin) * 4.5
            }
        }
        $perCoreOps = [System.Collections.Generic.List[double]]::new()
        $totalOps = 0.0
        for ($i = 0; $i -lt $s.CoreCount; $i++) {
            $co = [int]$s.CurrentOffsets["$i"]
            $knee = $s.ClockStretchKnees[$i]
            $coGain = [Math]::Min(-$co, -$knee) * 16.0
            $stretchPenalty = if ($co -lt $knee) { ($knee - $co) * 90.0 } else { 0.0 }
            $baseCore = 4150.0 + ($i * 8.0)
            $coreScore = [Math]::Round(($baseCore * (1.0 + $pptBonusPct + $fmaxBonusPct)) + $coGain + $csAllCoreBonus - $stretchPenalty, 2)
            $perCoreOps.Add($coreScore)
            $totalOps += $coreScore
        }
        return [PSCustomObject]@{
            ok                  = $true
            command             = 'bench'
            allCores            = $true
            coreCount           = $s.CoreCount
            elapsedSec          = [double]$DurationSec
            totalScoreOpsPerSec = [Math]::Round($totalOps, 2)
            perCoreOpsPerSec    = $perCoreOps.ToArray()
            checksumValid       = $true
            simulated           = $true
        }
    }

    $res = Invoke-SmuCtlRaw -Config $Config -Arguments @('bench', '--all-cores', '--duration-sec', "$DurationSec")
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

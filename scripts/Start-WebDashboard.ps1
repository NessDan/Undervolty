#Requires -Version 7.0
<#
.SYNOPSIS
    Zero-dependency local Web Control Center for Undervolty (AM5 Ryzen Per-Core Tuning).
.DESCRIPTION
    Starts a loopback-only (http://127.0.0.1:<Port>/) System.Net.HttpListener web server serving:
      - GET  /              : Sleek dark AM5 Ryzen Control Center SPA (live telemetry, per-core CO, Doctor, Launch/Stop)
      - GET  /api/status    : Live state.json + hardware/X3D/CCD/progress/ETA + active run detection + Silicon V/F model
      - GET  /api/predict   : Read-only Silicon V/F per-core CO & Peak FMax prediction at target BCLK (?bclk=&profile=)
      - GET  /api/events    : Last 80 entries from logs\events.jsonl
      - GET  /api/telemetry : Last 120 rows from logs\telemetry.csv (temp/clock sparklines)
      - GET  /api/doctor    : Cached/on-demand JSON output from scripts\Test-SystemDoctor.ps1 -Json
      - GET  /report        : Serves offline reports\dashboard.html if generated
      - POST /api/launch    : Launches Start-OverclockFinder.ps1 elevated (strictly allowlisted inputs)
      - POST /api/stop      : Gracefully stops active local run or returns elevation instruction if running under SYSTEM

    Security: Binds strictly to 127.0.0.1 (loopback-only) and enforces strict Origin + allowlist validation.
.EXAMPLE
    .\scripts\Start-WebDashboard.ps1
    .\scripts\Start-WebDashboard.ps1 -Port 8484 -NoBrowser
    .\scripts\Start-WebDashboard.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$Port = 8484,
    [switch]$NoBrowser,
    [switch]$NoLan,
    [switch]$SelfTest,
    [string]$SelfTestDumpBiosPath = '',
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\QrCode.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')
. (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1')
$script:SiliconIntelligenceLibPath = Join-Path $PSScriptRoot 'lib\SiliconIntelligence.ps1'
if (Test-Path -Path $script:SiliconIntelligenceLibPath) {
    . $script:SiliconIntelligenceLibPath
}
$script:HardwareAdvisorLibPath = Join-Path $PSScriptRoot 'lib\HardwareAdvisor.ps1'
if (Test-Path -Path $script:HardwareAdvisorLibPath) {
    . $script:HardwareAdvisorLibPath
}
$script:GpuTunerLibPath = Join-Path $PSScriptRoot 'lib\GpuTuner.ps1'
if (Test-Path -Path $script:GpuTunerLibPath) {
    . $script:GpuTunerLibPath
}

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride

$script:DoctorCache = $null
$script:DoctorCacheUtc = [DateTime]::MinValue
$script:RamAdvisoryCache = $null
$script:RamAdvisoryCacheUtc = [DateTime]::MinValue
$script:BaseBoardCache = $null
$script:BaseBoardCacheUtc = [DateTime]::MinValue
$script:BootAutoApplyCache = $null
$script:BootAutoApplyCacheUtc = [DateTime]::MinValue
$script:BootAutoApplyCacheKey = ''
$script:VcacheParkingCache = $null
$script:VcacheParkingCacheUtc = [DateTime]::MinValue
$script:GpuCapsCache = $null
$script:GpuCapsCacheUtc = [DateTime]::MinValue
$script:AllowedProfiles = @('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')
$script:AllowedGpuGoals = @('SweetSpot', 'Quiet', 'MaxFps')
$script:AllowedGpuProfiles = @('Quick', 'Standard', 'Overnight')

function Clear-BootAutoApplyStatusCache {
    $script:BootAutoApplyCache = $null
    $script:BootAutoApplyCacheUtc = [DateTime]::MinValue
    $script:BootAutoApplyCacheKey = ''
}

function Get-CachedBootAutoApplyStatus {
    param($LiveIdentity = $null)
    $stDir = [string]$cfg.Paths.StateDir
    $repDir = [string]$cfg.Paths.ReportsDir
    $stampParts = [System.Collections.Generic.List[string]]::new()
    $stampParts.Add($stDir)
    $stampParts.Add($repDir)
    if ($null -ne $LiveIdentity) {
        $stampParts.Add([string](Get-Prop $LiveIdentity 'CpuName' ''))
        $stampParts.Add([string](Get-Prop $LiveIdentity 'Cpuid' ''))
    }
    foreach ($fn in @('boot_auto_apply.json', 'boot_apply_guard.json', 'post_crash_alert.json')) {
        $fp = Join-Path $stDir $fn
        if (Test-Path -Path $fp) {
            try {
                $fi = [System.IO.FileInfo]::new($fp)
                $stampParts.Add("$fn`:$($fi.Length):$($fi.LastWriteTimeUtc.Ticks)")
            } catch {
                $stampParts.Add("$fn`:err")
            }
        } else {
            $stampParts.Add("$fn`:none")
        }
    }
    $cacheKey = ($stampParts -join '|')
    $ageSec = ([DateTime]::UtcNow - $script:BootAutoApplyCacheUtc).TotalSeconds
    if ($null -ne $script:BootAutoApplyCache -and $script:BootAutoApplyCacheKey -eq $cacheKey -and $ageSec -lt 300) {
        return $script:BootAutoApplyCache
    }
    $fresh = Get-BootAutoApplyStatus -Config $cfg -LiveIdentity $LiveIdentity
    $script:BootAutoApplyCache = $fresh
    $script:BootAutoApplyCacheKey = $cacheKey
    $script:BootAutoApplyCacheUtc = [DateTime]::UtcNow
    return $fresh
}

function Get-CachedMotherboardInfo {
    # Motherboard vendor, model, and BIOS version are immutable for the lifetime of a Windows boot.
    if ($null -ne $script:BaseBoardCache) {
        $hasRealBoard = (-not [string]::IsNullOrWhiteSpace([string]$script:BaseBoardCache.mbVendor)) -or ([string]$script:BaseBoardCache.mbName -ne 'AM5 Motherboard')
        $ageSec = ([DateTime]::UtcNow - $script:BaseBoardCacheUtc).TotalSeconds
        if ($hasRealBoard -or $ageSec -lt 60) {
            return $script:BaseBoardCache
        }
    }
    $vendor = ''
    $product = 'AM5 Motherboard'
    $biosVer = ''
    try {
        $bb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $bb) {
            $vendor = ([string](Get-Prop $bb 'Manufacturer' '')).Trim()
            $p = ([string](Get-Prop $bb 'Product' '')).Trim()
            if (-not [string]::IsNullOrWhiteSpace($p)) { $product = $p }
        }
    } catch {}
    try {
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $bios) {
            $biosVer = ([string](Get-Prop $bios 'SMBIOSBIOSVersion' '')).Trim()
        }
    } catch {}
    $script:BaseBoardCache = [ordered]@{
        mbVendor    = $vendor
        mbName      = $product
        biosVersion = $biosVer
    }
    $script:BaseBoardCacheUtc = [DateTime]::UtcNow
    return $script:BaseBoardCache
}

function Get-CachedRamAdvisory {
    # Physical DDR5 DIMM layout and BIOS speed are immutable for the lifetime of a Windows boot.
    if ($null -ne $script:RamAdvisoryCache) {
        $hasDimms = ([int](Get-Prop $script:RamAdvisoryCache 'dimmCount' 0)) -gt 0
        $ageSec = ([DateTime]::UtcNow - $script:RamAdvisoryCacheUtc).TotalSeconds
        if ($hasDimms -or $ageSec -lt 60) {
            return $script:RamAdvisoryCache
        }
    }
    try {
        $adv = Get-Am5RamAndBiosAdvisory
        $script:RamAdvisoryCache = [ordered]@{
            dimmCount     = $adv.DimmCount
            totalGb       = $adv.TotalGb
            perStickGb    = $adv.PerStickGb
            configuredMts = $adv.ConfiguredMts
            isDualRank    = $adv.IsDualRank
            vendor        = $adv.Vendor
            expoBiosPath  = $adv.ExpoBiosPath
            ramLevel      = $adv.RamLevel
            ramHeadline   = $adv.RamHeadline
            ramAdvice     = $adv.RamAdvice
            cpuBiosTip    = $adv.CpuBiosTip
        }
        $script:RamAdvisoryCacheUtc = [DateTime]::UtcNow
    } catch {}
    return $script:RamAdvisoryCache
}

function Get-CachedVcacheParkingStatus {
    param([switch]$ForceRefresh)
    $ageSec = ([DateTime]::UtcNow - $script:VcacheParkingCacheUtc).TotalSeconds
    if (-not $ForceRefresh -and $null -ne $script:VcacheParkingCache -and $ageSec -lt 60) {
        return $script:VcacheParkingCache
    }
    $probed = $false
    $installed = $false
    $running = $false
    $svcStatus = 'Unknown'
    $gameMode = $null
    try {
        $svc = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
        $probed = $true
        if ($null -eq $svc) {
            $installed = $false
            $running = $false
            $svcStatus = 'Missing'
        }
        elseif ([string]$svc.Status -eq 'Running') {
            $installed = $true
            $running = $true
            $svcStatus = 'Running'
        }
        else {
            $installed = $true
            $running = $false
            $svcStatus = [string]$svc.Status
        }
    }
    catch {
        $probed = $false
        $installed = $false
        $running = $false
        $svcStatus = 'Unknown'
    }
    try {
        $gbKey = 'HKCU:\Software\Microsoft\GameBar'
        if (Test-Path -Path $gbKey) {
            $gbProps = Get-ItemProperty -Path $gbKey -ErrorAction SilentlyContinue
            $autoGm = Get-Prop $gbProps 'AutoGameModeEnabled' $null
            $allowGm = Get-Prop $gbProps 'AllowAutoGameMode' $null
            if ($null -ne $autoGm) { $gameMode = ([int]$autoGm -ne 0) }
            elseif ($null -ne $allowGm) { $gameMode = ([int]$allowGm -ne 0) }
            else { $gameMode = $true }
        }
        else {
            $gameMode = $true
        }
    }
    catch {
        $gameMode = $null
    }
    $script:VcacheParkingCache = [ordered]@{
        probed          = $probed
        installed       = $installed
        running         = $running
        serviceStatus   = $svcStatus
        gameModeEnabled = $gameMode
    }
    $script:VcacheParkingCacheUtc = [DateTime]::UtcNow
    return $script:VcacheParkingCache
}

function Get-WebCompletedRunHistoryReadOnly {
    param([Parameter(Mandatory)]$Config)
    $histPath = Join-Path $Config.Paths.StateDir 'run_history.json'
    if (-not (Test-Path -Path $histPath)) {
        return @()
    }
    try {
        $parsed = Read-JsonShared -Path $histPath
        if ($null -ne $parsed) { return @($parsed) }
    } catch {}
    return @()
}

function Merge-CompletedStateIntoRunHistory {
    param(
        $RunHistory = @(),
        $State = $null
    )
    $existing = @($RunHistory)
    if ($null -eq $State) { return $existing }
    if ([string](Get-Prop $State 'status' '') -ne 'COMPLETED') { return $existing }
    if ([bool](Get-Prop $State 'simulated' $false)) { return $existing }

    $synth = Build-RunHistoryEntry -State $State
    if ($null -eq $synth) { return $existing }

    $synthId = [string](Get-Prop $synth 'id' '')
    $synthCompIso = Convert-IsoUtcString (Get-Prop $synth 'completedUtc' '')
    $synthCompDt = ConvertFrom-UtcTimestamp -Value $synthCompIso
    $synthCpu = Convert-NormalizedCpuName ([string](Get-Prop $synth 'cpuName' ''))
    $synthCoMap = ([string](Get-Prop $synth 'coMap' '')).Trim()

    foreach ($h in $existing) {
        if ($null -eq $h) { continue }
        $hId = [string](Get-Prop $h 'id' '')
        if (-not [string]::IsNullOrWhiteSpace($synthId) -and $hId -ieq $synthId) {
            return $existing
        }
        $hCompIso = Convert-IsoUtcString (Get-Prop $h 'completedUtc' '')
        if (-not [string]::IsNullOrWhiteSpace($synthCompIso) -and -not [string]::IsNullOrWhiteSpace($hCompIso)) {
            if ($hCompIso -ieq $synthCompIso) { return $existing }
            $hCompDt = ConvertFrom-UtcTimestamp -Value $hCompIso
            if ($synthCompDt -gt [DateTime]::MinValue -and $hCompDt -gt [DateTime]::MinValue -and
                [Math]::Abs(($synthCompDt - $hCompDt).TotalSeconds) -le 2.0) {
                return $existing
            }
        }
        $hCpu = Convert-NormalizedCpuName ([string](Get-Prop $h 'cpuName' ''))
        $hCoMap = ([string](Get-Prop $h 'coMap' '')).Trim()
        if (-not [string]::IsNullOrWhiteSpace($synthCpu) -and $hCpu -ieq $synthCpu -and
            -not [string]::IsNullOrWhiteSpace($synthCoMap) -and $hCoMap -ieq $synthCoMap) {
            return $existing
        }
    }

    $merged = [System.Collections.Generic.List[object]]::new()
    $merged.Add($synth)
    foreach ($h in $existing) { $merged.Add($h) }
    return $merged.ToArray()
}
$script:LanBound = $false
$script:ListenPort = $Port
$script:CachedLanIp = Get-LocalLanIPv4

function Read-TextShared {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -Path $Path)) { return $null }
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        try { return ($sr.ReadToEnd()).Replace([string][char]0, '') }
        finally { $sr.Dispose() }
    }
    finally {
        $fs.Dispose()
    }
}

function Read-TailLinesShared {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxLines = 80,
        [int]$TailBytes = 131072,
        [switch]$IncludeHeaderLine
    )
    if (-not (Test-Path -Path $Path)) {
        return [PSCustomObject]@{ Header = $null; Lines = @() }
    }
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $len = $fs.Length
        if ($len -le 0) {
            return [PSCustomObject]@{ Header = $null; Lines = @() }
        }
        $headerLine = $null
        if ($len -le $TailBytes) {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try {
                $rawAll = ($sr.ReadToEnd()).Replace([string][char]0, '')
            } finally { $sr.Dispose() }
            $allLines = @($rawAll -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($IncludeHeaderLine) {
                if ($allLines.Count -eq 0) { return [PSCustomObject]@{ Header = $null; Lines = @() } }
                $headerLine = $allLines[0]
                $data = if ($allLines.Count -gt 1) { @($allLines[1..($allLines.Count - 1)]) } else { @() }
                if ($data.Count -gt $MaxLines) { $data = @($data[($data.Count - $MaxLines)..($data.Count - 1)]) }
                return [PSCustomObject]@{ Header = $headerLine; Lines = $data }
            }
            if ($allLines.Count -gt $MaxLines) { $allLines = @($allLines[($allLines.Count - $MaxLines)..($allLines.Count - 1)]) }
            return [PSCustomObject]@{ Header = $null; Lines = $allLines }
        }

        if ($IncludeHeaderLine) {
            # Read only the first header line from byte 0 without loading the full file
            $hdrBuf = [byte[]]::new([Math]::Min(4096, [int]$len))
            $hdrRead = $fs.Read($hdrBuf, 0, $hdrBuf.Length)
            if ($hdrRead -gt 0) {
                $hdrTxt = [System.Text.Encoding]::UTF8.GetString($hdrBuf, 0, $hdrRead).TrimStart([char]0xFEFF).Replace([string][char]0, '')
                $nlIdx = $hdrTxt.IndexOf("`n")
                $headerLine = if ($nlIdx -ge 0) { $hdrTxt.Substring(0, $nlIdx).TrimEnd("`r") } else { $hdrTxt.TrimEnd("`r") }
            }
        }

        $startPos = [Math]::Max([long]0, $len - [long]$TailBytes)
        [void]$fs.Seek($startPos, [System.IO.SeekOrigin]::Begin)
        $tailBuf = [byte[]]::new([int]($len - $startPos))
        $readTotal = 0
        while ($readTotal -lt $tailBuf.Length) {
            $n = $fs.Read($tailBuf, $readTotal, $tailBuf.Length - $readTotal)
            if ($n -le 0) { break }
            $readTotal += $n
        }
        $tailTxt = [System.Text.Encoding]::UTF8.GetString($tailBuf, 0, $readTotal).Replace([string][char]0, '')
        if ($startPos -gt 0) {
            $firstNl = $tailTxt.IndexOf("`n")
            if ($firstNl -ge 0) {
                $tailTxt = $tailTxt.Substring($firstNl + 1)
            } else {
                $tailTxt = ''
            }
        }
        $tailLines = @($tailTxt -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($tailLines.Count -gt $MaxLines) {
            $tailLines = @($tailLines[($tailLines.Count - $MaxLines)..($tailLines.Count - 1)])
        }
        return [PSCustomObject]@{ Header = $headerLine; Lines = $tailLines }
    }
    finally {
        $fs.Dispose()
    }
}

function Get-ActiveOrchestratorProcesses {
    return @(Get-LiveOrchestratorWmiProcesses -Config $cfg)
}

function Get-WebVfDemandBasisCo {
    param([double]$BclkMhz = 100.0)
    $b = [double]$BclkMhz
    return (8.0 * ($b - 100.0) + 0.45 * [Math]::Pow([Math]::Max(0.0, $b - 102.5), 2.0))
}

function Get-WebSiliconFirstProp {
    param(
        $Obj,
        [Parameter(Mandatory)][string[]]$Names,
        $Default = $null
    )
    if ($null -eq $Obj) { return $Default }
    foreach ($n in $Names) {
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($n) -and $null -ne $Obj[$n]) { return $Obj[$n] }
        }
        else {
            $p = $Obj.PSObject.Properties[$n]
            if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
        }
    }
    return $Default
}

function ConvertFrom-WebCoMapString {
    param([string]$CoMap = '')
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($CoMap)) { return $map }
    foreach ($tok in ($CoMap -split ',')) {
        $t = $tok.Trim()
        if ($t -match '^(\d+)\s*:\s*(-?\d+)$') {
            $map[[int]$Matches[1]] = [int]$Matches[2]
        }
    }
    return $map
}

function Get-WebProfileSafetyBuffer {
    param([string]$ProfileName = 'Standard')
    if (-not [string]::IsNullOrWhiteSpace($ProfileName) -and $null -ne $cfg -and $null -ne $cfg.Raw) {
        $profs = Get-Prop $cfg.Raw 'profiles' $null
        $pObj = Get-Prop $profs $ProfileName $null
        if ($null -ne $pObj) {
            $bufVal = Get-Prop $pObj 'safetyBufferCo' $null
            if ($null -ne $bufVal) { return [int]$bufVal }
        }
    }
    if ($ProfileName -in @('Overnight', 'FullWeek', 'Quick')) { return 1 }
    return 2
}

function Get-WebSiliconContinuousPrediction {
    param(
        [Parameter(Mandatory)][object[]]$Knots,
        [Parameter(Mandatory)][double]$TargetBclkMhz,
        [Parameter(Mandatory)][int]$CoreCount
    )
    $m = $Knots.Count
    $roughDbl = [double[]]::new($CoreCount)
    $deepDbl  = [double[]]::new($CoreCount)
    $combDbl  = [double[]]::new($CoreCount)
    $finalDbl = [double[]]::new($CoreCount)
    $phiT = Get-WebVfDemandBasisCo -BclkMhz $TargetBclkMhz
    $confidence = 'None'
    $uncertainty = 0
    $baseBufDbl = 1.0

    if ($m -eq 1) {
        $k0 = $Knots[0]
        $dPhi = $phiT - (Get-WebVfDemandBasisCo -BclkMhz ([double]$k0.BclkMhz))
        for ($i = 0; $i -lt $CoreCount; $i++) {
            $roughDbl[$i] = [double]$k0.Rough[$i] + $dPhi
            $deepDbl[$i]  = [double]$k0.Deep[$i] + $dPhi
            $combDbl[$i]  = [double]$k0.Comb[$i] + $dPhi
            $finalDbl[$i] = [double]$k0.Final[$i] + $dPhi
        }
        $baseBufDbl = [double]$k0.SafetyBufferCo
        $dist = [Math]::Abs($TargetBclkMhz - [double]$k0.BclkMhz)
        $confidence = if ($dist -le 0.15) { 'High' } else { 'Medium' }
        $uncertainty = if ($dist -le 0.15) { 2 } else { 4 }
    }
    elseif ($m -ge 2) {
        $bracketIdx = -1
        for ($k = 0; $k -lt ($m - 1); $k++) {
            if ($TargetBclkMhz -ge [double]$Knots[$k].BclkMhz -and $TargetBclkMhz -le [double]$Knots[$k + 1].BclkMhz) {
                $bracketIdx = $k
                break
            }
        }
        if ($bracketIdx -ge 0) {
            $ka = $Knots[$bracketIdx]
            $kb = $Knots[$bracketIdx + 1]
            $phiA = Get-WebVfDemandBasisCo -BclkMhz ([double]$ka.BclkMhz)
            $phiB = Get-WebVfDemandBasisCo -BclkMhz ([double]$kb.BclkMhz)
            $t = ($phiT - $phiA) / [Math]::Max(0.01, ($phiB - $phiA))
            for ($i = 0; $i -lt $CoreCount; $i++) {
                $roughDbl[$i] = [double]$ka.Rough[$i] + $t * ([double]$kb.Rough[$i] - [double]$ka.Rough[$i])
                $deepDbl[$i]  = [double]$ka.Deep[$i]  + $t * ([double]$kb.Deep[$i]  - [double]$ka.Deep[$i])
                $combDbl[$i]  = [double]$ka.Comb[$i]  + $t * ([double]$kb.Comb[$i]  - [double]$ka.Comb[$i])
                $finalDbl[$i] = [double]$ka.Final[$i] + $t * ([double]$kb.Final[$i] - [double]$ka.Final[$i])
            }
            $baseBufDbl = [double]$ka.SafetyBufferCo + $t * ([double]$kb.SafetyBufferCo - [double]$ka.SafetyBufferCo)
            $confidence = 'High'
            $uncertainty = 2
        }
        else {
            $kFirst = $Knots[0]
            $kLast = $Knots[$m - 1]
            $phiFirst = Get-WebVfDemandBasisCo -BclkMhz ([double]$kFirst.BclkMhz)
            $phiLast = Get-WebVfDemandBasisCo -BclkMhz ([double]$kLast.BclkMhz)
            $rawAlpha = ([double]$kLast.AvgFinal - [double]$kFirst.AvgFinal) / [Math]::Max(1.0, ($phiLast - $phiFirst))
            $chipAlpha = [Math]::Max(0.65, [Math]::Min(1.45, $rawAlpha))
            $edge = if ($TargetBclkMhz -lt [double]$kFirst.BclkMhz) { $kFirst } else { $kLast }
            $dPhi = $phiT - (Get-WebVfDemandBasisCo -BclkMhz ([double]$edge.BclkMhz))
            for ($i = 0; $i -lt $CoreCount; $i++) {
                $roughDbl[$i] = [double]$edge.Rough[$i] + ($chipAlpha * $dPhi)
                $deepDbl[$i]  = [double]$edge.Deep[$i]  + ($chipAlpha * $dPhi)
                $combDbl[$i]  = [double]$edge.Comb[$i]  + ($chipAlpha * $dPhi)
                $finalDbl[$i] = [double]$edge.Final[$i] + ($chipAlpha * $dPhi)
            }
            $baseBufDbl = [double]$edge.SafetyBufferCo
            $dist = [Math]::Abs($TargetBclkMhz - [double]$edge.BclkMhz)
            $confidence = if ($dist -le 1.5) { 'Medium-High' } else { 'Medium' }
            $uncertainty = if ($dist -le 1.5) { 3 } else { 4 }
        }
    }

    return [PSCustomObject]@{
        RoughDbl      = $roughDbl
        DeepDbl       = $deepDbl
        CombDbl       = $combDbl
        FinalDbl      = $finalDbl
        BaseBufDbl    = $baseBufDbl
        Confidence    = $confidence
        UncertaintyCo = $uncertainty
    }
}

function Get-WebSiliconIntelligenceFallback {
    param(
        [Parameter(Mandatory)]$Config,
        $TargetIdentity = $null,
        [double]$TargetBclkMhz = 100.0,
        [double]$LiveBclkMhz = 100.0,
        [Nullable[int]]$TargetSafetyBufferCo = $null,
        [int]$CoMin = -40,
        [int]$CoMax = 5,
        [int]$InitialFmaxMhz = 0,
        [switch]$IncludeSimulated
    )

    $clampedTargetBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, $TargetBclkMhz)), 3)
    $clampedLiveBclk = [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, $LiveBclkMhz)), 3)
    $effectiveCoMax = if ($clampedTargetBclk -gt 100.5) { [Math]::Max($CoMax, 15) } else { $CoMax }

    $ident = if ($null -ne $TargetIdentity) { $TargetIdentity } else { Get-LiveProcessorIdentity }
    $tgtCpu = Convert-NormalizedCpuName ([string](Get-Prop $ident 'CpuName' (Get-Prop $ident 'cpuName' '')))
    $tgtCpuid = Convert-NormalizedCpuid ([string](Get-Prop $ident 'Cpuid' (Get-Prop $ident 'cpuid' '')))
    $tgtCores = [int](Get-Prop $ident 'PhysicalCores' (Get-Prop $ident 'physicalCores' 0))

    $rawObs = [System.Collections.Generic.List[object]]::new()

    $extractFromState = {
        param($stObj, [double]$bclkOverride, [string]$tsFallback)
        if ($null -eq $stObj) { return $null }
        $stStatus = [string](Get-Prop $stObj 'status' '')
        if ($stStatus -ne 'COMPLETED') { return $null }
        if ([bool](Get-Prop $stObj 'simulated' $false) -and (-not $IncludeSimulated)) { return $null }
        $hwObj = Get-Prop $stObj 'hardware' $null
        $cName = Convert-NormalizedCpuName ([string](Get-Prop $hwObj 'cpuName' ''))
        $cId = Convert-NormalizedCpuid ([string](Get-Prop $hwObj 'cpuid' ''))
        $nCores = [int](Get-Prop $hwObj 'physicalCores' 0)
        $cMap = Get-Prop $stObj 'cores' $null
        if ($nCores -le 0 -or $null -eq $cMap) { return $null }

        $bVal = if ($bclkOverride -ge 95.0 -and $bclkOverride -le 120.0) {
            [Math]::Round($bclkOverride, 3)
        } else {
            ConvertTo-SafeBclkMhz -Value (Get-Prop $hwObj 'bclkMhz' (Get-Prop $stObj 'bclkMhz' 100.0)) -Default 100.0
        }
        $pName = [string](Get-Prop $stObj 'profileName' 'Standard')
        $bufRaw = Get-Prop $stObj 'safetyBufferCo' $null
        $bufVal = if ($null -ne $bufRaw) { [int]$bufRaw } else { Get-WebProfileSafetyBuffer -ProfileName $pName }
        $defaultObsCoMax = if ($bVal -gt 100.5) { 15 } else { 5 }
        $obsCoMax = [int](Get-Prop $hwObj 'coMax' $defaultObsCoMax)

        $fmaxVal = [int](Get-Prop $hwObj 'initialFmaxMhz' 0)
        if ($fmaxVal -le 0) {
            $tpVal = [int](Get-Prop $hwObj 'truePeakFmaxMhz' 0)
            if ($tpVal -gt 0 -and $bVal -gt 0) {
                $fmaxVal = [int][Math]::Round($tpVal / ($bVal / 100.0), [System.MidpointRounding]::AwayFromZero)
            }
        }
        if ($fmaxVal -le 0) {
            $pboObj = Get-Prop $stObj 'pboEnvelope' $null
            $pfVal = [int](Get-Prop $pboObj 'fmaxMhz' 0)
            if ($pfVal -gt 0) { $fmaxVal = $pfVal }
        }

        $roughArr = [int[]]::new($nCores)
        $deepArr  = [int[]]::new($nCores)
        $combArr  = [int[]]::new($nCores)
        $finalArr = [int[]]::new($nCores)
        $coParts  = [System.Collections.Generic.List[string]]::new()
        $hasStage = $false
        $sumFin   = 0.0

        for ($i = 0; $i -lt $nCores; $i++) {
            $cs = Get-Prop $cMap "$i" $null
            if ($null -eq $cs) { return $null }
            $disc = Get-Prop $cs 'discoveredFinalCo' $null
            $finRec = Get-Prop $cs 'finalRecommendedCo' $null
            $combRaw = Get-Prop $cs 'combinedLimit' $null
            $deepRaw = Get-Prop $cs 'deepIsolatedLimit' $null
            $roughRaw = Get-Prop $cs 'roughLimit' $null

            $fVal = if ($null -ne $disc) { [int]$disc }
                    elseif ($null -ne $finRec) { [int]$finRec }
                    elseif ($null -ne $combRaw) { [Math]::Min($obsCoMax, [int]$combRaw + $bufVal) }
                    elseif ($null -ne $deepRaw) { [Math]::Min($obsCoMax, [int]$deepRaw + $bufVal) }
                    else { $null }
            if ($null -eq $fVal) { return $null }

            $cVal = if ($null -ne $combRaw) { [int]$combRaw } else { $fVal - $bufVal }
            $dVal = if ($null -ne $deepRaw) { [int]$deepRaw } else { $cVal }
            $rVal = if ($null -ne $roughRaw) { [int]$roughRaw } else { [Math]::Min($dVal, $cVal - 3) }
            if ($null -ne $roughRaw -or $null -ne $deepRaw -or $null -ne $combRaw) { $hasStage = $true }

            $roughArr[$i] = $rVal
            $deepArr[$i]  = $dVal
            $combArr[$i]  = $cVal
            $finalArr[$i] = $fVal
            $sumFin += [double]$fVal
            $coParts.Add("${i}:${fVal}")
        }

        $tsDt = ConvertFrom-UtcTimestamp -Value (Get-Prop $stObj 'completedUtc' (Get-Prop $stObj 'updatedUtc' $tsFallback))
        return [PSCustomObject]@{
            CpuName          = $cName
            Cpuid            = $cId
            PhysicalCores    = $nCores
            BclkMhz          = $bVal
            ProfileName      = $pName
            ProfileDepth     = Get-UndervoltProfileRank -ProfileName $pName
            SafetyBufferCo   = $bufVal
            HasFullStageData = $hasStage
            TimestampTicks   = $tsDt.Ticks
            InitialFmaxMhz   = $fmaxVal
            Rough            = $roughArr
            Deep             = $deepArr
            Comb             = $combArr
            Final            = $finalArr
            AvgFinal         = ($sumFin / [double]$nCores)
            CoKey            = ($coParts -join ',')
        }
    }

    # (a) Saved profiles (profiles\*.json)
    foreach ($sp in @(Get-SavedProfiles -Config $Config)) {
        $spState = Get-Prop $sp 'state' $null
        if ($null -eq $spState) { continue }
        $spBclkRaw = Get-Prop $sp 'bclkMhz' $null
        $spBclk = if ($null -ne $spBclkRaw) { ConvertTo-SafeBclkMhz -Value $spBclkRaw -Default 0.0 } else { 0.0 }
        $spSaved = [string](Get-Prop $sp 'savedUtc' '')
        $obs = & $extractFromState $spState $spBclk $spSaved
        if ($null -ne $obs) {
            if ($obs.InitialFmaxMhz -le 0) {
                $pfM = [int](Get-Prop $sp 'fmaxMhz' 0)
                if ($pfM -gt 0) { $obs.InitialFmaxMhz = $pfM }
            }
            $rawObs.Add($obs)
        }
    }

    # (b) Completed run history (state\run_history.json) - strictly read-only
    $histPath = Join-Path $Config.Paths.StateDir 'run_history.json'
    if (Test-Path -Path $histPath) {
        $histItems = Read-JsonShared -Path $histPath
        foreach ($h in @($histItems)) {
            if ($null -eq $h) { continue }
            if ([bool](Get-Prop $h 'simulated' $false) -and (-not $IncludeSimulated)) { continue }
            $hCpu = Convert-NormalizedCpuName ([string](Get-Prop $h 'cpuName' ''))
            $hCpuid = Convert-NormalizedCpuid ([string](Get-Prop $h 'cpuid' ''))
            $hCores = [int](Get-Prop $h 'physicalCores' 0)
            $coMapDict = ConvertFrom-WebCoMapString -CoMap ([string](Get-Prop $h 'coMap' ''))
            if ($hCores -le 0 -and $coMapDict.Count -gt 0) { $hCores = $coMapDict.Count }
            if ($hCores -le 0 -or $coMapDict.Count -lt $hCores) { continue }

            $validAll = $true
            for ($i = 0; $i -lt $hCores; $i++) {
                if (-not $coMapDict.ContainsKey($i)) { $validAll = $false; break }
            }
            if (-not $validAll) { continue }

            $hBclkRaw = Get-Prop $h 'bclkMhz' $null
            $hBclk = 100.0
            if ($null -ne $hBclkRaw) {
                $hBclk = ConvertTo-SafeBclkMhz -Value $hBclkRaw -Default 100.0
            }
            else {
                $tierStr = [string](Get-Prop $h 'siliconTier' '')
                if ($tierStr -match 'eCLK Overclock \(([0-9]+(?:\.[0-9]+)?)\s*MHz\)') {
                    $hBclk = ConvertTo-SafeBclkMhz -Value $Matches[1] -Default 100.0
                }
            }

            $hProf = [string](Get-Prop $h 'profileName' 'Standard')
            $hBufRaw = Get-Prop $h 'safetyBufferCo' $null
            $hBuf = if ($null -ne $hBufRaw) { [int]$hBufRaw } else { Get-WebProfileSafetyBuffer -ProfileName $hProf }

            $hFmax = [int](Get-Prop $h 'initialFmaxMhz' 0)
            if ($hFmax -le 0) {
                $hTp = [int](Get-Prop $h 'truePeakFmaxMhz' 0)
                if ($hTp -gt 0 -and $hBclk -gt 0) {
                    $hFmax = [int][Math]::Round($hTp / ($hBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
                }
            }

            $roughArr = [int[]]::new($hCores)
            $deepArr  = [int[]]::new($hCores)
            $combArr  = [int[]]::new($hCores)
            $finalArr = [int[]]::new($hCores)
            $coParts  = [System.Collections.Generic.List[string]]::new()
            $sumFin   = 0.0
            for ($i = 0; $i -lt $hCores; $i++) {
                $fVal = [int]$coMapDict[$i]
                $cVal = $fVal - $hBuf
                $finalArr[$i] = $fVal
                $combArr[$i]  = $cVal
                $deepArr[$i]  = $cVal
                $roughArr[$i] = $cVal - 3
                $sumFin += [double]$fVal
                $coParts.Add("${i}:${fVal}")
            }

            $tsDt = ConvertFrom-UtcTimestamp -Value (Get-Prop $h 'completedUtc' '')
            $rawObs.Add([PSCustomObject]@{
                CpuName          = $hCpu
                Cpuid            = $hCpuid
                PhysicalCores    = $hCores
                BclkMhz          = $hBclk
                ProfileName      = $hProf
                ProfileDepth     = Get-UndervoltProfileRank -ProfileName $hProf
                SafetyBufferCo   = $hBuf
                HasFullStageData = $false
                TimestampTicks   = $tsDt.Ticks
                InitialFmaxMhz   = $hFmax
                Rough            = $roughArr
                Deep             = $deepArr
                Comb             = $combArr
                Final            = $finalArr
                AvgFinal         = ($sumFin / [double]$hCores)
                CoKey            = ($coParts -join ',')
            })
        }
    }

    # (c) Current state\state.json if COMPLETED
    if (-not [string]::IsNullOrWhiteSpace([string]$Config.Paths.StateFile) -and (Test-Path -Path $Config.Paths.StateFile)) {
        $curSt = Read-JsonShared -Path $Config.Paths.StateFile -AsHashtable
        if ($null -ne $curSt) {
            $obs = & $extractFromState $curSt 0.0 ''
            if ($null -ne $obs) { $rawObs.Add($obs) }
        }
    }

    # Strict hardware match + deduplicate identical runs across sources
    $dedup = @{}
    foreach ($o in $rawObs) {
        if ($o.PhysicalCores -le 0) { continue }
        if (-not [string]::IsNullOrWhiteSpace($tgtCpu)) {
            if ([string]::IsNullOrWhiteSpace($o.CpuName) -or ($o.CpuName -ine $tgtCpu)) { continue }
        }
        if ((-not [string]::IsNullOrWhiteSpace($tgtCpuid)) -and (-not [string]::IsNullOrWhiteSpace($o.Cpuid)) -and ($o.Cpuid -ine $tgtCpuid)) {
            continue
        }
        if ($tgtCores -gt 0 -and $o.PhysicalCores -ne $tgtCores) { continue }

        $key = "$($o.ProfileName.ToLowerInvariant())|$([Math]::Round($o.BclkMhz, 2))|$($o.CoKey)"
        if (-not $dedup.ContainsKey($key)) {
            $dedup[$key] = $o
        }
        else {
            $prev = $dedup[$key]
            $better = ($o.HasFullStageData -and (-not $prev.HasFullStageData)) -or
                      ($o.HasFullStageData -eq $prev.HasFullStageData -and $o.TimestampTicks -gt $prev.TimestampTicks)
            if ($better) {
                if ($o.InitialFmaxMhz -le 0 -and $prev.InitialFmaxMhz -gt 0) { $o.InitialFmaxMhz = $prev.InitialFmaxMhz }
                $dedup[$key] = $o
            }
            elseif ($prev.InitialFmaxMhz -le 0 -and $o.InitialFmaxMhz -gt 0) {
                $prev.InitialFmaxMhz = $o.InitialFmaxMhz
            }
        }
    }

    $matchedObs = @($dedup.Values | Sort-Object -Property BclkMhz)
    $resolvedFmax = $InitialFmaxMhz
    if ($resolvedFmax -le 0) {
        foreach ($mo in $matchedObs) {
            if ($mo.InitialFmaxMhz -gt 0) { $resolvedFmax = [int]$mo.InitialFmaxMhz; break }
        }
    }
    $peakFmaxEmpty = if ($resolvedFmax -gt 0) {
        [int][Math]::Round($resolvedFmax * ($clampedTargetBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
    } else { 0 }

    if ($matchedObs.Count -eq 0) {
        return [ordered]@{
            hasHistory               = $false
            knotCount                = 0
            runCount                 = 0
            sourceBclks              = @()
            liveBclkMhz              = $clampedLiveBclk
            targetBclkMhz            = $clampedTargetBclk
            confidence               = 'None'
            uncertaintyCo            = 0
            effectiveCoMax           = $effectiveCoMax
            sweetSpotZeroWeakestBclk = $null
            sweetSpotZeroMeanBclk    = $null
            ceilingLimitBclk         = $null
            strongestCores           = @()
            bottleneckCores          = @()
            predictedAvgFinalCo      = $null
            predictedPeakFmaxMhz     = $peakFmaxEmpty
            exceedsCeilingCores      = 0
            predictedCores           = @()
        }
    }

    # Consolidate knots within |delta bclk| <= 0.12 MHz
    $clusters = [System.Collections.Generic.List[object]]::new()
    foreach ($mo in $matchedObs) {
        if ($clusters.Count -eq 0) {
            $cList = [System.Collections.Generic.List[object]]::new()
            $cList.Add($mo)
            $clusters.Add($cList)
        }
        else {
            $curCluster = $clusters[$clusters.Count - 1]
            $refBclk = [double]$curCluster[0].BclkMhz
            if ([Math]::Abs([double]$mo.BclkMhz - $refBclk) -le 0.12) {
                $curCluster.Add($mo)
            }
            else {
                $cList = [System.Collections.Generic.List[object]]::new()
                $cList.Add($mo)
                $clusters.Add($cList)
            }
        }
    }

    $knotsList = [System.Collections.Generic.List[object]]::new()
    foreach ($cl in $clusters) {
        $winner = $cl | Sort-Object -Property `
            @{ Expression = { if ($_.HasFullStageData) { 1 } else { 0 } }; Descending = $true }, `
            @{ Expression = { [int]$_.ProfileDepth }; Descending = $true }, `
            @{ Expression = { [long]$_.TimestampTicks }; Descending = $true } | Select-Object -First 1
        $knotsList.Add($winner)
    }
    $knots = @($knotsList | Sort-Object -Property BclkMhz)
    $nCores = [int]$knots[0].PhysicalCores
    $srcBclks = @($knots | ForEach-Object { [Math]::Round([double]$_.BclkMhz, 2) })

    # Per-core relative strength ranking across knots
    $relDeltas = [double[]]::new($nCores)
    for ($i = 0; $i -lt $nCores; $i++) {
        $dSum = 0.0
        foreach ($kn in $knots) {
            $dSum += ([double]$kn.Final[$i] - [double]$kn.AvgFinal)
        }
        $relDeltas[$i] = [Math]::Round(($dSum / [double]$knots.Count), 2, [System.MidpointRounding]::AwayFromZero)
    }
    $minRel = ($relDeltas | Measure-Object -Minimum).Minimum
    $maxRel = ($relDeltas | Measure-Object -Maximum).Maximum
    $strongest = [System.Collections.Generic.List[int]]::new()
    $bottlenecks = [System.Collections.Generic.List[int]]::new()
    if (($maxRel - $minRel) -ge 0.5) {
        $capN = [Math]::Min(2, [Math]::Max(1, [int][Math]::Floor($nCores / 2)))
        $rankedItems = [System.Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $nCores; $i++) {
            $rankedItems.Add([PSCustomObject]@{ Core = $i; Delta = $relDeltas[$i] })
        }
        $rankedAsc = @($rankedItems | Sort-Object -Property @{ Expression = { $_.Delta }; Ascending = $true }, @{ Expression = { $_.Core }; Ascending = $true })
        foreach ($r in $rankedAsc) {
            if ($r.Delta -le ($minRel + 0.35) -and $strongest.Count -lt $capN) {
                $strongest.Add([int]$r.Core)
            }
        }
        $rankedDesc = @($rankedItems | Sort-Object -Property @{ Expression = { $_.Delta }; Descending = $true }, @{ Expression = { $_.Core }; Ascending = $true })
        foreach ($r in $rankedDesc) {
            if ($r.Delta -ge ($maxRel - 0.35) -and $bottlenecks.Count -lt $capN) {
                $bottlenecks.Add([int]$r.Core)
            }
        }
    }

    # BCLK2 Zero-CO Sweet-Spot Solver (continuous double evaluation across 100.00..107.00 step 0.05)
    $bestWeakBclk = 100.0
    $bestMeanBclk = 100.0
    $bestMeanAbs = [double]::MaxValue
    $ceilBclk = $null
    for ($stepIdx = 0; $stepIdx -le 140; $stepIdx++) {
        $b = [Math]::Round(100.0 + ($stepIdx * 0.05), 2)
        $cp = Get-WebSiliconContinuousPrediction -Knots $knots -TargetBclkMhz $b -CoreCount $nCores
        $maxCoreDbl = [double]::MinValue
        $sumCoreDbl = 0.0
        for ($i = 0; $i -lt $nCores; $i++) {
            $v = [double]$cp.FinalDbl[$i]
            if ($v -gt $maxCoreDbl) { $maxCoreDbl = $v }
            $sumCoreDbl += $v
        }
        $meanCoreDbl = $sumCoreDbl / [double]$nCores
        if ($maxCoreDbl -le 0.0) { $bestWeakBclk = $b }
        $absMean = [Math]::Abs($meanCoreDbl)
        if ($absMean -lt $bestMeanAbs) {
            $bestMeanAbs = $absMean
            $bestMeanBclk = $b
        }
        if ($null -eq $ceilBclk -and $maxCoreDbl -gt 15.0) {
            $ceilBclk = $b
        }
    }
    $sweetWeak = [Math]::Round($bestWeakBclk, 1, [System.MidpointRounding]::AwayFromZero)
    $sweetMean = [Math]::Round($bestMeanBclk, 1, [System.MidpointRounding]::AwayFromZero)
    $ceilLimit = if ($null -ne $ceilBclk) { [Math]::Round([double]$ceilBclk, 1, [System.MidpointRounding]::AwayFromZero) } else { $null }

    # Final integer prediction at TargetBclkMhz
    $pred = Get-WebSiliconContinuousPrediction -Knots $knots -TargetBclkMhz $clampedTargetBclk -CoreCount $nCores
    $bufShift = if ($null -ne $TargetSafetyBufferCo) { [double]([int]$TargetSafetyBufferCo) - [double]$pred.BaseBufDbl } else { 0.0 }
    $predCores = [System.Collections.Generic.List[object]]::new()
    $exceedsCnt = 0
    $clampedSum = 0.0
    for ($i = 0; $i -lt $nCores; $i++) {
        $uRough = [int][Math]::Round($pred.RoughDbl[$i], [System.MidpointRounding]::AwayFromZero)
        $uDeep  = [int][Math]::Round($pred.DeepDbl[$i],  [System.MidpointRounding]::AwayFromZero)
        $uComb  = [int][Math]::Round($pred.CombDbl[$i],  [System.MidpointRounding]::AwayFromZero)
        $uFinal = [int][Math]::Round(([double]$pred.FinalDbl[$i] + $bufShift), [System.MidpointRounding]::AwayFromZero)
        if ($uFinal -gt $effectiveCoMax) { $exceedsCnt++ }

        $cRough = [Math]::Max($CoMin, [Math]::Min($effectiveCoMax, $uRough))
        $cDeep  = [Math]::Max($CoMin, [Math]::Min($effectiveCoMax, $uDeep))
        $cComb  = [Math]::Max($CoMin, [Math]::Min($effectiveCoMax, $uComb))
        $cFinal = [Math]::Max($CoMin, [Math]::Min($effectiveCoMax, $uFinal))
        $clampedSum += [double]$cFinal

        $predCores.Add([ordered]@{
            logicalCore    = $i
            predRough      = $cRough
            predDeep       = $cDeep
            predComb       = $cComb
            predFinal      = $cFinal
            unclampedFinal = $uFinal
            relDelta       = $relDeltas[$i]
        })
    }

    $avgPredFinal = [Math]::Round(($clampedSum / [double]$nCores), 1, [System.MidpointRounding]::AwayFromZero)
    $peakFmaxOut = if ($resolvedFmax -gt 0) {
        [int][Math]::Round($resolvedFmax * ($clampedTargetBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
    } else { 0 }

    return [ordered]@{
        hasHistory               = $true
        knotCount                = $knots.Count
        runCount                 = $matchedObs.Count
        sourceBclks              = $srcBclks
        liveBclkMhz              = $clampedLiveBclk
        targetBclkMhz            = $clampedTargetBclk
        confidence               = $pred.Confidence
        uncertaintyCo            = [int]$pred.UncertaintyCo
        effectiveCoMax           = $effectiveCoMax
        sweetSpotZeroWeakestBclk = $sweetWeak
        sweetSpotZeroMeanBclk    = $sweetMean
        ceilingLimitBclk         = $ceilLimit
        strongestCores           = $strongest.ToArray()
        bottleneckCores          = $bottlenecks.ToArray()
        predictedAvgFinalCo      = $avgPredFinal
        predictedPeakFmaxMhz     = $peakFmaxOut
        exceedsCeilingCores      = $exceedsCnt
        predictedCores           = $predCores.ToArray()
    }
}

function ConvertTo-WebSiliconIntelligenceDto {
    param(
        [Parameter(Mandatory)]$ModelObj,
        $PredictionObj = $null,
        [double]$LiveBclkMhz = 100.0,
        [double]$TargetBclkMhz = 100.0,
        [int]$CoMax = 5
    )
    $predSrc = if ($null -ne $PredictionObj) {
        $PredictionObj
    } else {
        $nested = Get-WebSiliconFirstProp $ModelObj @('prediction', 'currentPrediction') $null
        if ($null -ne $nested) { $nested } else { $ModelObj }
    }

    $hasHist = [bool](Get-WebSiliconFirstProp $ModelObj @('hasHistory') $false)
    $srcBclksRaw = Get-WebSiliconFirstProp $ModelObj @('sourceBclks') $null
    $srcBclksList = [System.Collections.Generic.List[double]]::new()
    if ($null -ne $srcBclksRaw) {
        foreach ($sb in @($srcBclksRaw)) {
            if ($null -ne $sb) { $srcBclksList.Add([Math]::Round([double]$sb, 2)) }
        }
    }
    else {
        $knotsRaw = Get-WebSiliconFirstProp $ModelObj @('knots') @()
        foreach ($kn in @($knotsRaw)) {
            $kb = Get-WebSiliconFirstProp $kn @('bclkMhz', 'bclk') $null
            if ($null -ne $kb) { $srcBclksList.Add([Math]::Round([double]$kb, 2)) }
        }
    }

    $knotCount = [int](Get-WebSiliconFirstProp $ModelObj @('knotCount') $srcBclksList.Count)
    $runCount = [int](Get-WebSiliconFirstProp $ModelObj @('runCount', 'observationCount') $knotCount)
    $defaultEffCoMax = if ($TargetBclkMhz -gt 100.5) { [Math]::Max($CoMax, 15) } else { $CoMax }
    $effCoMax = [int](Get-WebSiliconFirstProp $predSrc @('effectiveCoMax') $defaultEffCoMax)

    $strongRaw = Get-WebSiliconFirstProp $ModelObj @('strongestCores') @()
    $bottRaw   = Get-WebSiliconFirstProp $ModelObj @('bottleneckCores') @()
    $strongArr = @($strongRaw | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
    $bottArr   = @($bottRaw   | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })

    $relMap = @{}
    $relArrRaw = Get-WebSiliconFirstProp $ModelObj @('coreRelDeltas', 'coreRelDelta', 'relDeltas') $null
    if ($null -ne $relArrRaw) {
        if ($relArrRaw -is [System.Collections.IDictionary]) {
            foreach ($rk in $relArrRaw.Keys) { $relMap[[int]$rk] = [Math]::Round([double]$relArrRaw[$rk], 2) }
        }
        else {
            $rList = @($relArrRaw)
            for ($ri = 0; $ri -lt $rList.Count; $ri++) {
                if ($null -ne $rList[$ri]) { $relMap[$ri] = [Math]::Round([double]$rList[$ri], 2) }
            }
        }
    }

    $rawCores = Get-WebSiliconFirstProp $predSrc @('predictedCores', 'cores', 'perCore') $null
    if ($rawCores -is [System.Collections.IDictionary]) {
        $orderedKeys = @($rawCores.Keys | Sort-Object { $n = 0; if ([int]::TryParse([string]$_, [ref]$n)) { $n } else { 999 } })
        $rawCores = @($orderedKeys | ForEach-Object { $rawCores[$_] })
    }
    $normCores = [System.Collections.Generic.List[object]]::new()
    $clampedSum = 0.0
    $idxFallback = 0
    if ($null -ne $rawCores) {
        foreach ($rc in @($rawCores)) {
            if ($null -eq $rc) { continue }
            $lc = [int](Get-WebSiliconFirstProp $rc @('logicalCore', 'core', 'coreIndex') $idxFallback)
            $pFin = [int](Get-WebSiliconFirstProp $rc @('predFinal', 'final', 'vfPredFinal', 'finalCo') 0)
            $pComb = [int](Get-WebSiliconFirstProp $rc @('predComb', 'comb', 'vfPredComb', 'combinedLimit') $pFin)
            $pDeep = [int](Get-WebSiliconFirstProp $rc @('predDeep', 'deep', 'vfPredDeep', 'deepIsolatedLimit') $pComb)
            $pRough = [int](Get-WebSiliconFirstProp $rc @('predRough', 'rough', 'vfPredRough', 'roughLimit') $pDeep)
            $uFin = [int](Get-WebSiliconFirstProp $rc @('unclampedFinal', 'rawFinal', 'unclampedFinalCo') $pFin)
            $rDelRaw = Get-WebSiliconFirstProp $rc @('relDelta', 'coreRelDelta', 'relativeDelta') $null
            $rDel = if ($null -ne $rDelRaw) {
                [Math]::Round([double]$rDelRaw, 2)
            } elseif ($relMap.ContainsKey($lc)) {
                $relMap[$lc]
            } else {
                0.0
            }
            $clampedSum += [double]$pFin
            $normCores.Add([ordered]@{
                logicalCore    = $lc
                predRough      = $pRough
                predDeep       = $pDeep
                predComb       = $pComb
                predFinal      = $pFin
                unclampedFinal = $uFin
                relDelta       = $rDel
            })
            $idxFallback++
        }
    }
    if ($normCores.Count -eq 0 -and $hasHist) {
        $finArr = @(Get-WebSiliconFirstProp $predSrc @('predictedFinalCo', 'predFinal') @())
        $combArr = @(Get-WebSiliconFirstProp $predSrc @('predictedCombCo', 'predComb') @())
        $deepArr = @(Get-WebSiliconFirstProp $predSrc @('predictedDeepCo', 'predDeep') @())
        $roughArr = @(Get-WebSiliconFirstProp $predSrc @('predictedRoughCo', 'predRough') @())
        $unclArr = @(Get-WebSiliconFirstProp $predSrc @('unclampedFinalCo', 'unclampedFinal') @())
        for ($ci = 0; $ci -lt $finArr.Count; $ci++) {
            $pFin = [int]$finArr[$ci]
            $pComb = if ($ci -lt $combArr.Count) { [int]$combArr[$ci] } else { $pFin }
            $pDeep = if ($ci -lt $deepArr.Count) { [int]$deepArr[$ci] } else { $pComb }
            $pRough = if ($ci -lt $roughArr.Count) { [int]$roughArr[$ci] } else { $pDeep }
            $uFin = if ($ci -lt $unclArr.Count) { [int]$unclArr[$ci] } else { $pFin }
            $rDel = if ($relMap.ContainsKey($ci)) { $relMap[$ci] } else { 0.0 }
            $clampedSum += [double]$pFin
            $normCores.Add([ordered]@{
                logicalCore    = $ci
                predRough      = $pRough
                predDeep       = $pDeep
                predComb       = $pComb
                predFinal      = $pFin
                unclampedFinal = $uFin
                relDelta       = $rDel
            })
        }
    }

    $avgRaw = Get-WebSiliconFirstProp $predSrc @('predictedAvgFinalCo', 'avgFinalCo', 'avgPredictedFinalCo') $null
    $avgOut = if ($null -ne $avgRaw) {
        [Math]::Round([double]$avgRaw, 1, [System.MidpointRounding]::AwayFromZero)
    } elseif ($hasHist -and $normCores.Count -gt 0) {
        [Math]::Round(($clampedSum / [double]$normCores.Count), 1, [System.MidpointRounding]::AwayFromZero)
    } else {
        $null
    }

    $peakRaw = Get-WebSiliconFirstProp $predSrc @('predictedPeakFmaxMhz', 'peakFmaxMhz') (Get-WebSiliconFirstProp $ModelObj @('predictedPeakFmaxMhz', 'peakFmaxMhz') 0)
    $peakOut = if ($null -ne $peakRaw) { [int]$peakRaw } else { 0 }
    if ($peakOut -le 0) {
        $modelBaseFmax = [int](Get-WebSiliconFirstProp $ModelObj @('initialFmaxMhz', 'baseFmaxMhz') 0)
        if ($modelBaseFmax -gt 0) {
            $peakOut = [int][Math]::Round($modelBaseFmax * ($TargetBclkMhz / 100.0), [System.MidpointRounding]::AwayFromZero)
        }
    }

    $swWeakRaw = Get-WebSiliconFirstProp $ModelObj @('sweetSpotZeroWeakestBclk') $null
    $swMeanRaw = Get-WebSiliconFirstProp $ModelObj @('sweetSpotZeroMeanBclk') $null
    $ceilRaw   = Get-WebSiliconFirstProp $ModelObj @('ceilingLimitBclk') $null
    $swWeakOut = if ($hasHist -and $null -ne $swWeakRaw -and [double]$swWeakRaw -gt 0) { [Math]::Round([double]$swWeakRaw, 1, [System.MidpointRounding]::AwayFromZero) } else { $null }
    $swMeanOut = if ($hasHist -and $null -ne $swMeanRaw -and [double]$swMeanRaw -gt 0) { [Math]::Round([double]$swMeanRaw, 1, [System.MidpointRounding]::AwayFromZero) } else { $null }
    $ceilOut   = if ($hasHist -and $null -ne $ceilRaw -and [double]$ceilRaw -gt 0) { [Math]::Round([double]$ceilRaw, 1, [System.MidpointRounding]::AwayFromZero) } else { $null }

    $defaultConf = if ($hasHist) { 'Medium' } else { 'None' }
    $confOut = [string](Get-WebSiliconFirstProp $predSrc @('confidence') $defaultConf)
    $uncRaw = Get-WebSiliconFirstProp $predSrc @('uncertaintyCo') 0
    $uncOut = if ($null -ne $uncRaw) { [int]$uncRaw } else { 0 }
    $excOut = [int](Get-WebSiliconFirstProp $predSrc @('exceedsCeilingCores') 0)

    return [ordered]@{
        hasHistory               = $hasHist
        knotCount                = $knotCount
        runCount                 = $runCount
        sourceBclks              = $srcBclksList.ToArray()
        liveBclkMhz              = [Math]::Round($LiveBclkMhz, 3)
        targetBclkMhz            = [Math]::Round($TargetBclkMhz, 3)
        confidence               = $confOut
        uncertaintyCo            = $uncOut
        effectiveCoMax           = $effCoMax
        sweetSpotZeroWeakestBclk = $swWeakOut
        sweetSpotZeroMeanBclk    = $swMeanOut
        ceilingLimitBclk         = $ceilOut
        strongestCores           = $strongArr
        bottleneckCores          = $bottArr
        predictedAvgFinalCo      = $avgOut
        predictedPeakFmaxMhz     = $peakOut
        exceedsCeilingCores      = $excOut
        predictedCores           = $normCores.ToArray()
    }
}

function Get-WebSiliconIntelligence {
    param(
        $State = $null,
        $LiveIdentity = $null,
        [Nullable[double]]$TargetBclkOverride = $null,
        [string]$ProfileName = ''
    )

    $liveHw = if ($null -ne $LiveIdentity) { $LiveIdentity } else { Get-LiveProcessorIdentity }
    $isSimState = ($null -ne $State -and [bool](Get-Prop $State 'simulated' $false))
    $hwSt = if ($null -ne $State) { Get-Prop $State 'hardware' $null } else { $null }

    $targetIdent = $liveHw
    if ($isSimState -and $null -ne $hwSt) {
        $targetIdent = [PSCustomObject]@{
            CpuName        = Convert-NormalizedCpuName ([string](Get-Prop $hwSt 'cpuName' ''))
            Cpuid          = Convert-NormalizedCpuid ([string](Get-Prop $hwSt 'cpuid' ''))
            PhysicalCores  = [int](Get-Prop $hwSt 'physicalCores' 0)
            LogicalThreads = [int](Get-Prop $hwSt 'logicalThreads' 0)
        }
    }

    $stateBclk = if ($null -ne $State) {
        ConvertTo-SafeBclkMhz -Value (Get-Prop $hwSt 'bclkMhz' (Get-Prop $State 'bclkMhz' 100.0)) -Default 100.0
    } else { 100.0 }

    $liveBclk = if ($isSimState) {
        $stateBclk
    } else {
        ConvertTo-SafeBclkMhz -Value (Get-LiveEffectiveBclkMhz) -Default 100.0
    }

    $targetBclk = if ($null -ne $TargetBclkOverride) {
        [Math]::Round([Math]::Max(95.0, [Math]::Min(120.0, [double]$TargetBclkOverride)), 3)
    } else {
        $liveBclk
    }

    $targetBuf = $null
    if (-not [string]::IsNullOrWhiteSpace($ProfileName)) {
        $targetBuf = Get-WebProfileSafetyBuffer -ProfileName $ProfileName
    }
    $coMin = [int](Get-Prop $cfg.Safety 'coMin' -40)
    $coMax = [int](Get-Prop $cfg.Safety 'coMax' 5)

    $initFmax = 0
    if ($null -ne $hwSt) {
        $initFmax = [int](Get-Prop $hwSt 'initialFmaxMhz' 0)
        if ($initFmax -le 0) {
            $tpNow = [int](Get-Prop $hwSt 'truePeakFmaxMhz' 0)
            if ($tpNow -gt 0 -and $stateBclk -gt 0) {
                $initFmax = [int][Math]::Round($tpNow / ($stateBclk / 100.0), [System.MidpointRounding]::AwayFromZero)
            }
        }
    }
    if ($initFmax -le 0 -and $null -ne $State) {
        $pboSt = Get-Prop $State 'pboEnvelope' $null
        $pfSt = [int](Get-Prop $pboSt 'fmaxMhz' 0)
        if ($pfSt -gt 0) { $initFmax = $pfSt }
    }

    # Automatically delegate to scripts/lib/SiliconIntelligence.ps1 once present/merged
    $siModelCmd = Get-Command -Name 'Get-SiliconIntelligenceModel' -ErrorAction SilentlyContinue
    if ($null -ne $siModelCmd) {
        $modelSplat = @{}
        if ($siModelCmd.Parameters.ContainsKey('Config')) { $modelSplat['Config'] = $cfg }
        if ($siModelCmd.Parameters.ContainsKey('TargetIdentity')) { $modelSplat['TargetIdentity'] = $targetIdent }
        if ($siModelCmd.Parameters.ContainsKey('TargetBclkMhz')) { $modelSplat['TargetBclkMhz'] = $targetBclk }
        if ($null -ne $targetBuf -and $siModelCmd.Parameters.ContainsKey('TargetSafetyBufferCo')) { $modelSplat['TargetSafetyBufferCo'] = [int]$targetBuf }
        if ($siModelCmd.Parameters.ContainsKey('CoMin')) { $modelSplat['CoMin'] = $coMin }
        if ($siModelCmd.Parameters.ContainsKey('CoMax')) { $modelSplat['CoMax'] = $coMax }
        if ($siModelCmd.Parameters.ContainsKey('InitialFmaxMhz') -and $initFmax -gt 0) { $modelSplat['InitialFmaxMhz'] = $initFmax }
        if ($siModelCmd.Parameters.ContainsKey('IncludeSimulated') -and $isSimState) { $modelSplat['IncludeSimulated'] = $true }

        $rawModel = & $siModelCmd @modelSplat
        if ($null -ne $rawModel) {
            $rawPred = $null
            $siPredCmd = Get-Command -Name 'Get-SiliconCurvePrediction' -ErrorAction SilentlyContinue
            if ($null -eq $siPredCmd) {
                $siPredCmd = Get-Command -Name 'Predict-SiliconCurveAtBclk' -ErrorAction SilentlyContinue
            }
            $modelHasPredCores = (@(Get-WebSiliconFirstProp $rawModel @('predictedCores', 'cores') @()).Count -gt 0) -or
                                 ($null -ne (Get-WebSiliconFirstProp $rawModel @('prediction', 'currentPrediction') $null))
            if ($null -ne $siPredCmd -and [bool](Get-WebSiliconFirstProp $rawModel @('hasHistory') $false) -and ($null -ne $TargetBclkOverride -or (-not $modelHasPredCores))) {
                $predSplat = @{}
                if ($siPredCmd.Parameters.ContainsKey('Model')) { $predSplat['Model'] = $rawModel }
                if ($siPredCmd.Parameters.ContainsKey('TargetBclkMhz')) { $predSplat['TargetBclkMhz'] = $targetBclk }
                if ($null -ne $targetBuf -and $siPredCmd.Parameters.ContainsKey('TargetSafetyBufferCo')) { $predSplat['TargetSafetyBufferCo'] = [int]$targetBuf }
                if ($siPredCmd.Parameters.ContainsKey('CoMin')) { $predSplat['CoMin'] = $coMin }
                if ($siPredCmd.Parameters.ContainsKey('CoMax')) { $predSplat['CoMax'] = $coMax }
                $modelInitFmax = [int](Get-WebSiliconFirstProp $rawModel @('initialFmaxMhz', 'baseFmaxMhz') 0)
                $predInitFmax = if ($initFmax -gt 0) { $initFmax } else { $modelInitFmax }
                if ($siPredCmd.Parameters.ContainsKey('InitialFmaxMhz') -and $predInitFmax -gt 0) { $predSplat['InitialFmaxMhz'] = $predInitFmax }
                $rawPred = & $siPredCmd @predSplat
            }
            return (ConvertTo-WebSiliconIntelligenceDto -ModelObj $rawModel -PredictionObj $rawPred -LiveBclkMhz $liveBclk -TargetBclkMhz $targetBclk -CoMax $coMax)
        }
    }

    return (Get-WebSiliconIntelligenceFallback -Config $cfg -TargetIdentity $targetIdent `
        -TargetBclkMhz $targetBclk -LiveBclkMhz $liveBclk -TargetSafetyBufferCo $targetBuf `
        -CoMin $coMin -CoMax $coMax -InitialFmaxMhz $initFmax -IncludeSimulated:$isSimState)
}

function Invoke-PredictApi {
    param(
        [string]$BclkParam = '',
        [string]$ProfileParam = ''
    )
    if ([string]::IsNullOrWhiteSpace($BclkParam)) {
        return @{
            StatusCode = 400
            Payload    = [ordered]@{
                ok    = $false
                error = "Missing required 'bclk' query parameter (expected a number in 95.0..120.0 MHz)."
            }
        }
    }
    $parsedBclk = 0.0
    $okNum = [double]::TryParse(
        $BclkParam.Trim(),
        [System.Globalization.NumberStyles]::Float,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [ref]$parsedBclk
    )
    if (-not $okNum -or [double]::IsNaN($parsedBclk) -or [double]::IsInfinity($parsedBclk) -or $parsedBclk -lt 95.0 -or $parsedBclk -gt 120.0) {
        return @{
            StatusCode = 400
            Payload    = [ordered]@{
                ok    = $false
                error = "Invalid 'bclk' parameter '$BclkParam'. Allowed range: 95.0 to 120.0 MHz."
            }
        }
    }

    $canonicalProfile = ''
    if (-not [string]::IsNullOrWhiteSpace($ProfileParam)) {
        $pTrim = $ProfileParam.Trim()
        $matchedProf = @($script:AllowedProfiles | Where-Object { $_ -ieq $pTrim } | Select-Object -First 1)
        if ($matchedProf.Count -eq 0) {
            return @{
                StatusCode = 400
                Payload    = [ordered]@{
                    ok    = $false
                    error = "Invalid 'profile' parameter '$ProfileParam'. Allowed values: $($script:AllowedProfiles -join ', ')."
                }
            }
        }
        $canonicalProfile = [string]$matchedProf[0]
    }

    $stateObj = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$cfg.Paths.StateFile) -and (Test-Path -Path $cfg.Paths.StateFile)) {
        $stateObj = Read-JsonShared -Path $cfg.Paths.StateFile -AsHashtable
    }
    $liveHw = Get-LiveProcessorIdentity
    $si = Get-WebSiliconIntelligence -State $stateObj -LiveIdentity $liveHw -TargetBclkOverride $parsedBclk -ProfileName $canonicalProfile

    return @{
        StatusCode = 200
        Payload    = [ordered]@{
            ok                       = $true
            targetBclkMhz            = $si.targetBclkMhz
            profileName              = if ($canonicalProfile) { $canonicalProfile } else { $null }
            hasHistory               = $si.hasHistory
            knotCount                = $si.knotCount
            runCount                 = $si.runCount
            sourceBclks              = $si.sourceBclks
            liveBclkMhz              = $si.liveBclkMhz
            confidence               = $si.confidence
            uncertaintyCo            = $si.uncertaintyCo
            effectiveCoMax           = $si.effectiveCoMax
            sweetSpotZeroWeakestBclk = $si.sweetSpotZeroWeakestBclk
            sweetSpotZeroMeanBclk    = $si.sweetSpotZeroMeanBclk
            ceilingLimitBclk         = $si.ceilingLimitBclk
            strongestCores           = $si.strongestCores
            bottleneckCores          = $si.bottleneckCores
            predictedAvgFinalCo      = $si.predictedAvgFinalCo
            predictedPeakFmaxMhz     = $si.predictedPeakFmaxMhz
            exceedsCeilingCores      = $si.exceedsCeilingCores
            predictedCores           = $si.predictedCores
        }
    }
}

function Get-WebBiosChecklistSteps {
    param(
        [string]$CpuName = '',
        [bool]$IsX3d = $false,
        [int]$Ccds = 1,
        [string]$Vendor = 'Generic AM5',
        $RamAdvisory = $null,
        [bool]$HasNonZeroInitialCo = $false,
        $AdvisorObj = $null
    )
    $v = if ([string]::IsNullOrWhiteSpace($Vendor)) { 'Generic AM5' } else { $Vendor.Trim() }
    $expoCrumbs = switch ($v) {
        'ASUS'     { @('Ai Tweaker', 'Ai Overclock Tuner') }
        'MSI'      { @('OC', 'EXPO / A-XMP') }
        'Gigabyte' { @('Tweaker', 'Extreme Memory Profile') }
        'ASRock'   { @('OC Tweaker', 'DRAM Profile Configuration') }
        default    { @('BIOS Memory', 'EXPO / XMP') }
    }
    $pboCrumbs = switch ($v) {
        'ASUS'     { @('Ai Tweaker', 'Precision Boost Overdrive') }
        'MSI'      { @('OC', 'AMD Overclocking', 'PBO') }
        'Gigabyte' { @('Tweaker', 'AMD Overclocking', 'PBO') }
        'ASRock'   { @('OC Tweaker', 'AMD Overclocking', 'PBO') }
        default    { @('Advanced', 'AMD Overclocking', 'PBO') }
    }
    $coCrumbs = @($pboCrumbs + @('Curve Optimizer'))

    $dimms = if ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'dimmCount' 0) } else { 0 }
    $mts = if ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'configuredMts' 0) } else { 0 }
    $isDualRank = if ($null -ne $RamAdvisory) { [bool](Get-Prop $RamAdvisory 'isDualRank' $false) } else { $false }
    $is8000Apu = ($CpuName -imatch '8\d{3}[GF]')
    $is7000X3d = ($CpuName -imatch '7\d{3}X3D')
    $isDualCcdX3d = ($IsX3d -and $Ccds -ge 2) -or ($CpuName -imatch '7900X3D|7950X3D|9900X3D|9950X3D')

    $ramTarget = 'EXPO I • 6000 MT/s (1:1)'
    $ramStatus = 'ActionNeeded'
    $ramStatusTxt = 'Set in BIOS'
    $ramWhy = 'Enable EXPO before tuning so RAM is stable.'

    if ($dimms -ge 4) {
        if ($mts -ge 5600) {
            $ramTarget = 'EXPO + 5200-5400 MT/s'
            $ramStatus = 'ActionNeeded'
            $ramStatusTxt = 'Check Speed'
            $ramWhy = '4 sticks strain AM5 IMC above 5400 MT/s.'
        } elseif ($mts -gt 0) {
            $ramTarget = "4-DIMM • ${mts} MT/s"
            $ramStatus = 'Verified'
            $ramStatusTxt = 'Ready'
            $ramWhy = 'Sensible 4-stick speed for AM5 IMC stability.'
        }
    } elseif ($isDualRank -and $dimms -gt 0) {
        if ($mts -gt 0 -and $mts -le 4800) {
            $ramTarget = 'EXPO II • 5600-6000 MT/s'
            $ramStatus = 'ActionNeeded'
            $ramStatusTxt = 'Set in BIOS'
            $ramWhy = 'Enable EXPO before tuning; drop to 5600 if unstable.'
        } elseif ($mts -ge 6000) {
            $ramTarget = "Dual-Rank ${mts} MT/s (1:1)"
            $ramStatus = 'Info'
            $ramStatusTxt = 'Watch IMC'
            $ramWhy = 'Near Dual-Rank limit; lower to 5600 if errors occur.'
        } elseif ($mts -ge 5000) {
            $ramTarget = "EXPO Active • ${mts} MT/s"
            $ramStatus = 'Verified'
            $ramStatusTxt = 'Ready'
            $ramWhy = 'Ideal Dual-Rank DDR5 speed for AM5 stability.'
        }
    } elseif ($dimms -gt 0) {
        if ($mts -gt 0 -and $mts -le 4800) {
            $ramTarget = 'EXPO I • 6000 MT/s (1:1)'
            $ramStatus = 'ActionNeeded'
            $ramStatusTxt = 'Set in BIOS'
            $ramWhy = 'Currently at JEDEC 4800; turn on EXPO first.'
        } elseif ($mts -gt 6200 -and (-not $is8000Apu)) {
            $ramTarget = 'DDR5-6000 (UCLK=MEMCLK 1:1)'
            $ramStatus = 'ActionNeeded'
            $ramStatusTxt = 'Check 1:1'
            $ramWhy = 'Above 6200 often drops to slower 1:2 gear.'
        } elseif ($mts -gt 4800) {
            $ramTarget = "EXPO Active • ${mts} MT/s"
            $ramStatus = 'Verified'
            $ramStatusTxt = 'Ready'
            $ramWhy = 'Memory speed is in the AM5 1:1 sweet spot.'
        }
    }

    $steps = [System.Collections.Generic.List[object]]::new()
    $steps.Add([ordered]@{
        stepNumber       = 1
        id               = 'ram_expo'
        title            = 'Enable EXPO / RAM Speed'
        plainTitle       = 'Memory Speed'
        plainStatusText  = if ($ramStatus -eq 'Verified') { 'Full speed active' } else { 'Turn on EXPO in BIOS' }
        needsBiosChange  = ($ramStatus -ne 'Verified')
        breadcrumbPills  = $expoCrumbs
        targetValuePill  = $ramTarget
        whyShort         = $ramWhy
        liveVerifyStatus = $ramStatus
        liveVerifyText   = $ramStatusTxt
    })

    $pboTarget = if ($is7000X3d) { 'Motherboard Limits' } else { 'Enabled • +200 MHz' }
    $pboWhy = if ($is7000X3d) { '7000X3D locks max boost; undervolting still helps.' } else { 'Lets your CPU boost higher before undervolting.' }
    $steps.Add([ordered]@{
        stepNumber       = 2
        id               = 'pbo_boost'
        title            = if ($is7000X3d) { 'Enable PBO (Motherboard)' } else { 'Enable PBO & Boost' }
        plainTitle       = 'AMD Boost'
        plainStatusText  = if ($is7000X3d) { 'Ready (auto boost active)' } else { 'Turn on in BIOS for extra boost' }
        needsBiosChange  = (-not $is7000X3d)
        breadcrumbPills  = $pboCrumbs
        targetValuePill  = $pboTarget
        whyShort         = $pboWhy
        liveVerifyStatus = if ($is7000X3d) { 'Verified' } else { 'ActionNeeded' }
        liveVerifyText   = if ($is7000X3d) { 'Auto Boost' } else { 'Enable in BIOS' }
    })

    $coStatus = if ($HasNonZeroInitialCo) { 'ActionNeeded' } else { 'Verified' }
    $coStatusTxt = if ($HasNonZeroInitialCo) { 'Reset to 0' } else { 'Ready (CO = 0)' }
    $steps.Add([ordered]@{
        stepNumber       = 3
        id               = 'reset_co'
        title            = 'Reset Curve Optimizer to 0'
        plainTitle       = 'Starting Curve'
        plainStatusText  = if ($HasNonZeroInitialCo) { 'Reset old undervolt to 0 first' } else { 'Clean (at stock 0)' }
        needsBiosChange  = [bool]$HasNonZeroInitialCo
        breadcrumbPills  = $coCrumbs
        targetValuePill  = 'Disabled / 0'
        whyShort         = 'Starts from zero so each core tests cleanly.'
        liveVerifyStatus = $coStatus
        liveVerifyText   = $coStatusTxt
    })

    if ($isDualCcdX3d) {
        $x3dProbed = $false
        $x3dInstalled = $null
        $x3dRunning = $null
        $x3dGameMode = $null
        $x3dSvcSt = 'Unknown'
        if ($null -ne $AdvisorObj) {
            $x3dObj = Get-Prop $AdvisorObj 'x3dDualCcdParking' $null
            if ($null -ne $x3dObj) {
                $x3dSvcSt = [string](Get-Prop $x3dObj 'vcacheServiceStatus' 'Unknown')
                $x3dRunning = Get-Prop $x3dObj 'vcacheServiceRunning' (Get-Prop $x3dObj 'serviceRunning' $null)
                $x3dInstalled = Get-Prop $x3dObj 'vcacheServiceInstalled' $null
                $x3dGameMode = Get-Prop $x3dObj 'gameModeEnabled' $null
                $x3dProbed = [bool](Get-Prop $x3dObj 'vcacheServiceProbed' (($x3dSvcSt -notin @('Unknown', 'NotApplicable', '')) -or ($null -ne $x3dRunning)))
                if ($null -eq $x3dInstalled -and $x3dProbed) {
                    $x3dInstalled = ($x3dSvcSt -ne 'Missing')
                }
            }
        }
        $x3dStepTitle = '3D V-Cache Game Parking'
        $x3dCrumbs = switch ($Vendor) {
            'MSI'      { @('OC', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
            'Gigabyte' { @('Settings', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
            default    { @('Advanced', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
        }
        $x3dTarget = 'Auto / Driver'
        $x3dWhy = 'Keeps games running on your fast V-Cache cores.'
        if ($x3dProbed -and ($x3dSvcSt -eq 'Missing' -or $x3dInstalled -eq $false)) {
            $x3dStepTitle = '3D V-Cache Chipset Driver'
            $x3dCrumbs = @('Windows', 'AMD Chipset Driver')
            $x3dTarget = 'AMD Chipset Driver'
            $x3dWhy = 'Installs AMD 3D V-Cache service (BIOS Auto works automatically).'
            $x3dStatus = 'Info'
            $x3dTxt = 'Install in Windows'
            $x3dPlain = 'Install AMD Chipset Driver in Windows'
            $x3dNeedsBios = $false
        } elseif ($x3dProbed -and $x3dInstalled -eq $true -and $x3dRunning -eq $false) {
            $x3dTarget = 'Auto (or Driver)'
            $x3dStatus = 'ActionNeeded'
            $x3dTxt = 'Set Auto / Driver'
            $x3dPlain = 'Set CPPC to Auto (or Driver) in BIOS'
            $x3dNeedsBios = $true
        } elseif ($x3dProbed -and $x3dRunning -eq $true -and $x3dGameMode -eq $false) {
            $x3dCrumbs = @('Windows Settings', 'Gaming', 'Game Mode')
            $x3dTarget = 'Game Mode On'
            $x3dStatus = 'Info'
            $x3dTxt = 'Enable Game Mode'
            $x3dPlain = 'Turn on Windows Game Mode'
            $x3dNeedsBios = $false
        } elseif ($x3dProbed -and $x3dRunning -eq $true) {
            $x3dStatus = 'Verified'
            $x3dTxt = '✓ V-Cache Active'
            $x3dPlain = 'Active'
            $x3dNeedsBios = $false
        } else {
            $x3dStatus = 'Info'
            $x3dTxt = 'Auto + AMD Driver'
            $x3dPlain = 'Keep BIOS Auto + AMD Chipset Driver'
            $x3dNeedsBios = $false
        }
        $steps.Add([ordered]@{
            stepNumber       = 4
            id               = 'cppc_driver'
            title            = $x3dStepTitle
            plainTitle       = '3D V-Cache Gaming'
            plainStatusText  = $x3dPlain
            needsBiosChange  = [bool]$x3dNeedsBios
            breadcrumbPills  = $x3dCrumbs
            targetValuePill  = $x3dTarget
            whyShort         = $x3dWhy
            liveVerifyStatus = $x3dStatus
            liveVerifyText   = $x3dTxt
        })
    }

    return ,$steps.ToArray()
}

function Get-WebBiosEntryHelpers {
    param([string]$Vendor = 'Generic AM5')
    switch ($Vendor) {
        'ASUS'     { return [ordered]@{ biosEntryKey = 'Del or F2'; biosAdvancedHint = 'Press F7 for Advanced Mode'; biosSaveKey = 'F10' } }
        'MSI'      { return [ordered]@{ biosEntryKey = 'Del';       biosAdvancedHint = 'Press F7 for Advanced Mode'; biosSaveKey = 'F10' } }
        'Gigabyte' { return [ordered]@{ biosEntryKey = 'Del';       biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
        'ASRock'   { return [ordered]@{ biosEntryKey = 'F2';        biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
        default    { return [ordered]@{ biosEntryKey = 'Del or F2'; biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
    }
}

function Get-PocketFriendlyStepTitle {
    param($StepObj)
    $sid = [string](Get-Prop $StepObj 'id' '')
    switch ($sid) {
        'ram_expo'    { return 'Turn On Memory Speed (EXPO)' }
        'pbo_boost'   { return 'Turn On AMD Boost (PBO)' }
        'reset_co'    { return 'Set Curve Optimizer to 0' }
        'cppc_driver' {
            $t = [string](Get-Prop $StepObj 'title' '')
            if ($t -eq '3D V-Cache Chipset Driver') { return '3D V-Cache Chipset Driver' }
            return '3D V-Cache (Auto / Driver)'
        }
        default {
            $t = [string](Get-Prop $StepObj 'title' '')
            if (-not [string]::IsNullOrWhiteSpace($t)) { return $t }
            return [string](Get-Prop $StepObj 'plainTitle' 'BIOS Step')
        }
    }
}

function Get-WebHardwareAdvisor {
    param(
        $State = $null,
        $LiveIdentity = $null,
        $RamAdvisory = $null,
        $BiosGuide = $null,
        $BoardInfo = $null
    )
    $isSimState = ($null -ne $State -and [bool](Get-Prop $State 'simulated' $false))
    $isCpuMismatch = (-not $isSimState) -and ($null -ne $State -and $null -ne $LiveIdentity -and (Test-StateMatchesHardware -State $State -LiveIdentity $LiveIdentity).IsCpuMismatch)
    $stateForAdvisor = if ($isCpuMismatch) { $null } else { $State }
    $hwSt = if ($null -ne $stateForAdvisor) { Get-Prop $stateForAdvisor 'hardware' $null } else { $null }
    $pboSt = if ($null -ne $stateForAdvisor) { Get-Prop $stateForAdvisor 'pboEnvelope' $null } else { $null }
    $cpuName = [string](Get-Prop $hwSt 'cpuName' '')
    if ([string]::IsNullOrWhiteSpace($cpuName) -and $null -ne $LiveIdentity) {
        $cpuName = [string](Get-Prop $LiveIdentity 'CpuName' (Get-Prop $LiveIdentity 'cpuName' 'AMD Ryzen AM5'))
    }
    $mbVendor = [string](Get-Prop $hwSt 'mbVendor' '')
    $mbName = [string](Get-Prop $hwSt 'mbName' '')
    if ([string]::IsNullOrWhiteSpace($mbVendor) -and [string]::IsNullOrWhiteSpace($mbName) -and $null -ne $BoardInfo) {
        $mbVendor = [string](Get-Prop $BoardInfo 'mbVendor' '')
        $mbName = [string](Get-Prop $BoardInfo 'mbName' 'AM5 Motherboard')
    }
    if ([string]::IsNullOrWhiteSpace($mbName)) { $mbName = 'AM5 Motherboard' }
    $vendor = if ($null -ne $BiosGuide -and -not [string]::IsNullOrWhiteSpace([string]$BiosGuide.Vendor)) {
        [string]$BiosGuide.Vendor
    } elseif ($null -ne $RamAdvisory -and -not [string]::IsNullOrWhiteSpace([string]$RamAdvisory['vendor'])) {
        [string]$RamAdvisory['vendor']
    } else {
        'Generic AM5'
    }

    $isX3d = [bool](Get-Prop $hwSt 'isX3d' ($cpuName -imatch 'X3D'))
    $physCores = [int](Get-Prop $hwSt 'physicalCores' 0)
    if ($physCores -le 0 -and $null -ne $LiveIdentity) {
        $physCores = [int](Get-Prop $LiveIdentity 'PhysicalCores' 0)
    }
    $ccds = [int](Get-Prop $hwSt 'ccds' 0)
    if ($ccds -le 0) {
        $ccds = if ($physCores -gt 8 -or $cpuName -imatch '9900|9950|7900|7950') { 2 } else { 1 }
    }
    $bclkMhz = if ($isCpuMismatch) {
        ConvertTo-SafeBclkMhz -Value (Get-LiveEffectiveBclkMhz) -Default 100.0
    } else {
        ConvertTo-SafeBclkMhz -Value (Get-Prop $hwSt 'bclkMhz' (Get-Prop $stateForAdvisor 'bclkMhz' 100.0)) -Default 100.0
    }
    $archGenSt = [string](Get-Prop $hwSt 'archGeneration' '')
    $isZen5 = ($archGenSt -ieq 'Zen5') -or ($cpuName -imatch 'Ryzen\s+[579]\s+9\d{3}')
    $hasNonZeroCoRaw = if ($isCpuMismatch) { $null } else { Get-Prop $hwSt 'hasNonZeroInitialCo' $null }
    $hasNonZeroCo = ($null -ne $hasNonZeroCoRaw -and [bool]$hasNonZeroCoRaw)

    $pboMode = [string](Get-Prop $pboSt 'selectedName' '')
    $hasThermalPptCap = ($pboMode -like 'ThermalStepped_*')
    $thermalPptCapW = if ($hasThermalPptCap) { Get-Prop $pboSt 'ppt' $null } else { $null }

    $rawAdv = $null
    $advCmd = Get-Command -Name 'Get-Am5HardwareAdvisorReport' -ErrorAction SilentlyContinue
    if ($null -ne $advCmd) {
        try {
            $splat = @{}
            if ($advCmd.Parameters.ContainsKey('Config')) { $splat['Config'] = $cfg }
            if ($advCmd.Parameters.ContainsKey('State') -and $null -ne $stateForAdvisor) { $splat['State'] = $stateForAdvisor }
            if ($advCmd.Parameters.ContainsKey('Hardware') -and $null -ne $hwSt) { $splat['Hardware'] = $hwSt }
            if ($advCmd.Parameters.ContainsKey('LiveIdentity') -and $null -ne $LiveIdentity) { $splat['LiveIdentity'] = $LiveIdentity }
            if ($advCmd.Parameters.ContainsKey('RamAdvisory') -and $null -ne $RamAdvisory) { $splat['RamAdvisory'] = $RamAdvisory }
            if ($advCmd.Parameters.ContainsKey('CpuName') -and -not [string]::IsNullOrWhiteSpace($cpuName)) { $splat['CpuName'] = $cpuName }
            if ($advCmd.Parameters.ContainsKey('ArchGeneration') -and -not [string]::IsNullOrWhiteSpace($archGenSt)) { $splat['ArchGeneration'] = $archGenSt }
            if ($advCmd.Parameters.ContainsKey('MbVendor') -and -not [string]::IsNullOrWhiteSpace($mbVendor)) { $splat['MbVendor'] = $mbVendor }
            if ($advCmd.Parameters.ContainsKey('MbName') -and -not [string]::IsNullOrWhiteSpace($mbName)) { $splat['MbName'] = $mbName }
            if ($advCmd.Parameters.ContainsKey('BclkMhz')) { $splat['BclkMhz'] = $bclkMhz }
            if ($advCmd.Parameters.ContainsKey('PhysicalCores') -and $physCores -gt 0) { $splat['PhysicalCores'] = $physCores }
            if ($advCmd.Parameters.ContainsKey('Ccds') -and $ccds -gt 0) { $splat['Ccds'] = $ccds }
            if ($advCmd.Parameters.ContainsKey('IsX3d')) { $splat['IsX3d'] = $isX3d }
            if ($advCmd.Parameters.ContainsKey('HasNonZeroCo') -and $null -ne $hasNonZeroCoRaw) { $splat['HasNonZeroCo'] = [bool]$hasNonZeroCoRaw }
            $liveHostCpuName = if ($null -ne $LiveIdentity) {
                [string](Get-Prop $LiveIdentity 'CpuName' (Get-Prop $LiveIdentity 'cpuName' ''))
            } else { '' }
            $matchesHostCpu = (-not $isSimState) -and (-not [string]::IsNullOrWhiteSpace($liveHostCpuName)) -and (
                [string]::IsNullOrWhiteSpace($cpuName) -or
                ($cpuName.Trim() -ieq $liveHostCpuName.Trim())
            )
            $isDualCcdCand = $isX3d -and ($ccds -ge 2 -or $cpuName -imatch '\b(7900|7950|9900|9950)X3D')
            if ($matchesHostCpu -and $isDualCcdCand) {
                $vcCache = Get-CachedVcacheParkingStatus
                if ($null -ne $vcCache -and [bool]$vcCache['probed']) {
                    if ($advCmd.Parameters.ContainsKey('MockVcacheServiceInstalled')) { $splat['MockVcacheServiceInstalled'] = [bool]$vcCache['installed'] }
                    if ($advCmd.Parameters.ContainsKey('MockVcacheServiceRunning')) { $splat['MockVcacheServiceRunning'] = [bool]$vcCache['running'] }
                    if ($advCmd.Parameters.ContainsKey('MockGameModeEnabled') -and $null -ne $vcCache['gameModeEnabled']) { $splat['MockGameModeEnabled'] = [bool]$vcCache['gameModeEnabled'] }
                }
            }
            if ($advCmd.Parameters.ContainsKey('SkipLiveSystemQueries')) { $splat['SkipLiveSystemQueries'] = $true }
            $rawAdv = & $advCmd @splat
        } catch {
            $rawAdv = $null
        }
    }

    $resolvedVendor = if ($null -ne $rawAdv -and -not [string]::IsNullOrWhiteSpace([string](Get-Prop $rawAdv 'vendor' ''))) {
        [string](Get-Prop $rawAdv 'vendor' $vendor)
    } else {
        $vendor
    }
    $fallbackHelpers = Get-WebBiosEntryHelpers -Vendor $resolvedVendor
    $isDualCcdX3d = if ($null -ne $rawAdv) {
        [bool](Get-Prop $rawAdv 'isDualCcdX3d' $false)
    } else {
        ($isX3d -and $ccds -ge 2) -or ($cpuName -imatch '7900X3D|7950X3D|9900X3D|9950X3D')
    }
    $hasAsyncEclk = if ($null -ne $rawAdv) {
        [bool](Get-Prop $rawAdv 'hasAsyncEclk' $false)
    } else {
        ($mbName -imatch 'CROSSHAIR\s+X[68]70E|STRIX\s+(B650E|X670E|X870E)-E|\bTAICHI\b|AORUS\s+MASTER|AORUS\s+TACHYON|MEG\s+X[68]70E\s+(ACE|GODLIKE)') -or ($bclkMhz -ge 101.0)
    }
    $isEclkActive = if ($null -ne $rawAdv) { [bool](Get-Prop $rawAdv 'isEclkActive' ($bclkMhz -ge 101.0)) } else { ($bclkMhz -ge 101.0) }

    $unlocksOut = @()
    if ($null -ne $rawAdv) {
        $unlocksOut = @(Get-Prop $rawAdv 'unlocks' @())
    } else {
        # Fallback with strict Blissful Ignorance filtering (matches HardwareAdvisor.ps1)
        $is7000X3d = ($cpuName -imatch '7\d{3}X3D')
        $mtsVal = if ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'configuredMts' 0) } else { 0 }
        $unlocksList = [System.Collections.Generic.List[object]]::new()
        if ($hasAsyncEclk) {
            $unlocksList.Add([ordered]@{
                id           = 'async_eclk'
                title        = 'Async eCLK / BCLK2'
                badgeText    = if ($isEclkActive) { "Active (${bclkMhz} MHz)" } else { 'Free Boost' }
                status       = if ($isEclkActive) { 'Active' } else { 'Opportunity' }
                isActionable = (-not $isEclkActive)
                shortSummary = if ($isEclkActive) { 'Async eCLK active; PCIe & NVMe stay at 100.' } else { 'Board supports safe +2-5% external clock boost.' }
            })
        }
        $unlocksList.Add([ordered]@{
            id           = 'ddr5_uclk_fclk'
            title        = 'DDR5 1:1 UCLK & FCLK'
            badgeText    = if ($mtsVal -ge 5000 -and $mtsVal -le 6200) { "Active (${mtsVal})" } elseif ($mtsVal -gt 0 -and $mtsVal -le 4800) { 'Enable EXPO' } else { 'Check EXPO' }
            status       = if ($mtsVal -ge 5000 -and $mtsVal -le 6200) { 'Active' } elseif ($mtsVal -gt 0 -and $mtsVal -le 4800) { 'Opportunity' } else { 'SafeInfo' }
            isActionable = ($mtsVal -gt 0 -and $mtsVal -le 4800)
            shortSummary = if ($mtsVal -ge 5000 -and $mtsVal -le 6200) { 'Memory running fast in 1:1 sweet spot.' } elseif ($mtsVal -gt 0 -and $mtsVal -le 4800) { 'Running slow stock speed; turn on EXPO.' } else { 'Turn on EXPO in BIOS for full speed.' }
        })
        if ($isDualCcdX3d) {
            $unlocksList.Add([ordered]@{
                id           = 'x3d_dual_ccd_parking'
                title        = 'Dual-CCD 3D V-Cache Parking'
                badgeText    = '★ X3D Parking'
                status       = 'Opportunity'
                isActionable = $true
                shortSummary = 'Keep BIOS CPPC on Auto (or Driver) + AMD Chipset Driver.'
            })
        }
        if ($isZen5) {
            $unlocksList.Add([ordered]@{
                id           = 'zen5_curve_shaper'
                title        = 'Zen 5 Curve Shaper'
                badgeText    = 'Zen 5 Bonus'
                status       = 'Opportunity'
                isActionable = $true
                shortSummary = 'Zen 5 bonus for extra voltage headroom.'
            })
        }
        $unlocksList.Add([ordered]@{
            id           = 'pbo_power_envelope'
            title        = 'PBO Boost & Power Mode'
            badgeText    = if ($hasThermalPptCap) { "${thermalPptCapW}W Cap" } elseif ($is7000X3d) { 'Locked FMax' } else { '+200 MHz' }
            status       = if ($hasThermalPptCap) { 'Warning' } elseif ($is7000X3d) { 'SafeInfo' } else { 'Opportunity' }
            isActionable = ($hasThermalPptCap -or (-not $is7000X3d))
            shortSummary = if ($hasThermalPptCap) { 'Power capped; unlock Auto if temps stay cool.' } elseif ($is7000X3d) { '7000X3D locks boost; undervolting still adds speed.' } else { 'Turn on AMD Boost for extra speed.' }
        })
        $unlocksOut = $unlocksList.ToArray()
    }

    $checklist = @()
    if ($null -ne $rawAdv) {
        $checklist = @(Get-Prop $rawAdv 'biosChecklist' @())
    }
    if ($checklist.Count -eq 0) {
        $checklist = Get-WebBiosChecklistSteps -CpuName $cpuName -IsX3d $isX3d -Ccds $ccds -Vendor $resolvedVendor `
            -RamAdvisory $RamAdvisory -HasNonZeroInitialCo $hasNonZeroCo -AdvisorObj $rawAdv
    }

    $biosEntryKey = if ($null -ne $rawAdv -and -not [string]::IsNullOrWhiteSpace([string](Get-Prop $rawAdv 'biosEntryKey' ''))) {
        [string](Get-Prop $rawAdv 'biosEntryKey' $fallbackHelpers.biosEntryKey)
    } else {
        $fallbackHelpers.biosEntryKey
    }
    $biosAdvancedHint = if ($null -ne $rawAdv -and $null -ne $rawAdv['biosAdvancedHint']) {
        [string]$rawAdv['biosAdvancedHint']
    } else {
        $fallbackHelpers.biosAdvancedHint
    }
    $biosSaveKey = if ($null -ne $rawAdv -and -not [string]::IsNullOrWhiteSpace([string](Get-Prop $rawAdv 'biosSaveKey' ''))) {
        [string](Get-Prop $rawAdv 'biosSaveKey' $fallbackHelpers.biosSaveKey)
    } else {
        $fallbackHelpers.biosSaveKey
    }

    $needsBiosCount = 0
    $readyCount = 0
    $actionCount = 0
    foreach ($cStep in $checklist) {
        if ([bool](Get-Prop $cStep 'needsBiosChange' $false)) { $needsBiosCount++ }
        $stS = [string](Get-Prop $cStep 'liveVerifyStatus' '')
        if ($stS -ieq 'Verified') { $readyCount++ }
        elseif ($stS -ieq 'ActionNeeded') { $actionCount++ }
    }

    $wdGuidance = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'watchdogTimerGuidance' $null } else { $null }
    if ($null -eq $wdGuidance) {
        $wdPathFallback = if (Get-Command Resolve-Am5WatchdogTimerBiosPath -ErrorAction SilentlyContinue) {
            Resolve-Am5WatchdogTimerBiosPath -Vendor $resolvedVendor
        } else {
            switch ($resolvedVendor) {
                'ASUS'     { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable & NBIO / DF Watchdog Timer' }
                'MSI'      { 'Settings -> Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
                'Gigabyte' { 'Settings -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
                'ASRock'   { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
                default    { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
            }
        }
        $wdGuidance = [ordered]@{
            recommendedSetting = 'Core Watchdog Timer = 2.68s (Enabled) & DF Watchdog Timer = Auto/Short'
            biosPath           = $wdPathFallback
            summary            = 'Optional unattended crash-recovery tip: setting Core Watchdog Timer = 2.68s turns silent hard-hangs into automatic hardware resets so Undervolty recovers unattended (zero performance overhead).'
        }
    }

    return [ordered]@{
        vendor                = $resolvedVendor
        mbName                = $mbName
        cpuName               = $cpuName
        isX3d                 = $isX3d
        isDualCcdX3d          = $isDualCcdX3d
        ccds                  = $ccds
        isZen5                = $isZen5
        hasAsyncEclk          = $hasAsyncEclk
        isEclkActive          = $isEclkActive
        hasThermalPptCap      = $hasThermalPptCap
        thermalPptCapW        = $thermalPptCapW
        biosEntryKey          = $biosEntryKey
        biosAdvancedHint      = $biosAdvancedHint
        biosSaveKey           = $biosSaveKey
        needsAnyBiosChange    = ($needsBiosCount -gt 0)
        needsBiosChangeCount  = $needsBiosCount
        readyStepCount        = $readyCount
        actionNeededStepCount = $actionCount
        totalStepCount        = $checklist.Count
        readinessBadgeText    = if ($null -ne $rawAdv -and -not [string]::IsNullOrWhiteSpace([string](Get-Prop $rawAdv 'readinessBadgeText' ''))) { [string](Get-Prop $rawAdv 'readinessBadgeText' '') } else { "${readyCount}/$($checklist.Count) Ready" }
        asyncEclk             = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'asyncEclk' $null } else { $null }
        memoryAndFabric       = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'memoryAndFabric' $null } else { $null }
        x3dDualCcdParking     = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'x3dDualCcdParking' $null } else { $null }
        zen5CurveShaper       = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'zen5CurveShaper' $null } else { $null }
        pboAndPower           = if ($null -ne $rawAdv) { Get-Prop $rawAdv 'pboAndPower' $null } else { $null }
        watchdogTimerGuidance = $wdGuidance
        unlocks               = $unlocksOut
        biosChecklist         = $checklist
    }
}

function Format-BiosPocketHtml {
    param(
        [Parameter(Mandatory)][string]$BaseHtml,
        [Parameter(Mandatory)]$StatusPayload
    )
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $adv = Get-Prop $StatusPayload 'advisor' $null
    $bg  = Get-Prop $StatusPayload 'biosGuide' $null
    $hw  = Get-Prop $StatusPayload 'hardware' $null
    $isCpuMisTop = [bool](Get-Prop $StatusPayload 'cpuMismatchWithSavedState' $false)
    $liveCpuTop = [string](Get-Prop $StatusPayload 'liveCpuName' '')
    $cpuNameRaw = if ($isCpuMisTop -and (-not [string]::IsNullOrWhiteSpace($liveCpuTop))) {
        $liveCpuTop
    } else {
        [string](Get-Prop $hw 'cpuName' (Get-Prop $StatusPayload 'liveCpuName' 'AMD Ryzen AM5'))
    }
    $cpuName = (($cpuNameRaw -replace '\s+\d+-Core\s+Processor\s*$', '') -replace '\s+Processor\s*$', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cpuName)) { $cpuName = $cpuNameRaw }
    $mbName  = [string](Get-Prop $hw 'mbName' (Get-Prop $StatusPayload 'liveMbName' (Get-Prop $adv 'mbName' 'AM5 Motherboard')))
    $biosVer = [string](Get-Prop $hw 'biosVersion' (Get-Prop $StatusPayload 'liveBiosVersion' ''))
    $mbLine  = if (-not [string]::IsNullOrWhiteSpace($biosVer)) { "$mbName • BIOS $biosVer" } else { $mbName }
    $vendor  = [string](Get-Prop $adv 'vendor' (Get-Prop $bg 'vendor' 'AM5'))
    $helpers = Get-WebBiosEntryHelpers -Vendor $vendor
    $entryKey = [string](Get-Prop $adv 'biosEntryKey' '')
    if ([string]::IsNullOrWhiteSpace($entryKey)) { $entryKey = $helpers.biosEntryKey }
    $advHint = [string](Get-Prop $adv 'biosAdvancedHint' '')
    if ($null -eq $adv -or $null -eq $adv['biosAdvancedHint']) { $advHint = $helpers.biosAdvancedHint }
    $saveKey = [string](Get-Prop $adv 'biosSaveKey' (Get-Prop $bg 'saveKey' $helpers.biosSaveKey))
    if ([string]::IsNullOrWhiteSpace($saveKey)) { $saveKey = 'F10' }

    $sbEnter = [System.Text.StringBuilder]::new()
    [void]$sbEnter.AppendLine('<div class="bp-enter-pill"><span class="bp-enter-num">1</span><span class="bp-enter-txt">Restart PC</span></div>')
    [void]$sbEnter.AppendLine("<div class=`"bp-enter-pill`"><span class=`"bp-enter-num`">2</span><span class=`"bp-enter-txt`">Tap <kbd class=`"bp-kbd`">$(& $enc $entryKey)</kbd> repeatedly</span></div>")
    if (-not [string]::IsNullOrWhiteSpace($advHint)) {
        [void]$sbEnter.AppendLine('<div class="bp-enter-pill"><span class="bp-enter-num">3</span><span class="bp-enter-txt">Press <kbd class="bp-kbd">F7</kbd> (Advanced Mode)</span></div>')
    }

    $steps = @(Get-Prop $adv 'biosChecklist' @())
    $sbSteps = [System.Text.StringBuilder]::new()
    foreach ($stItem in $steps) {
        $num = [int](Get-Prop $stItem 'stepNumber' 1)
        $title = & $enc (Get-PocketFriendlyStepTitle -StepObj $stItem)
        $tgt = & $enc (Get-Prop $stItem 'targetValuePill' '')
        $plainSt = [string](Get-Prop $stItem 'plainStatusText' '')
        $whyRaw = if (-not [string]::IsNullOrWhiteSpace($plainSt)) { $plainSt } else { [string](Get-Prop $stItem 'whyShort' '') }
        $why = & $enc $whyRaw
        $stCode = [string](Get-Prop $stItem 'liveVerifyStatus' 'Info')
        $needsChg = [bool](Get-Prop $stItem 'needsBiosChange' ($stCode -eq 'ActionNeeded'))
        $stCls = if ($stCode -eq 'Verified') { 'ok' } elseif ($needsChg -or $stCode -eq 'ActionNeeded') { 'warn' } else { 'info' }
        $stTxtRaw = if ($stCode -eq 'Verified') { 'Already OK' } elseif ($needsChg -or $stCode -eq 'ActionNeeded') { 'Set in BIOS' } else { 'Verify' }
        $stTxt = & $enc $stTxtRaw
        $crumbs = @(Get-Prop $stItem 'breadcrumbPills' @())
        $crumbHtml = (@($crumbs | ForEach-Object { "<span class=`"bp-crumb`">$(& $enc $_)</span>" }) -join '<span class="bp-sep">&rsaquo;</span>')
        [void]$sbSteps.AppendLine("<div class=`"bp-step`" role=`"checkbox`" aria-checked=`"false`" tabindex=`"0`" data-step-key=`"step-$num`" data-step-num=`"$num`" data-orig-status-text=`"$stTxt`" data-orig-status-cls=`"$stCls`" onclick=`"togglePocketCheck('step-$num')`" onkeydown=`"onPocketCardKey(event, 'step-$num')`"><div class=`"bp-step-top`"><div class=`"bp-step-title`"><span class=`"bp-num`">$num</span><span>$title</span></div><span class=`"bp-status $stCls`">$stTxt</span></div><div class=`"bp-crumbs`">$crumbHtml</div><div class=`"bp-target`">$tgt</div><div class=`"bp-why`">$why</div></div>")
    }

    $hwBarHtml = "<div class=`"bp-hw-cpu`">$(& $enc $cpuName)</div><div class=`"bp-hw-mb`">$(& $enc $mbLine)</div>"

    $coPathRaw = [string](Get-Prop $bg 'curveOptimizerPath' 'Precision Boost Overdrive -> Curve Optimizer')
    $coPathSegs = @($coPathRaw -split '\s*(?:->|→|›)\s*' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($coPathSegs.Count -eq 0) { $coPathSegs = @('Precision Boost Overdrive', 'Curve Optimizer') }
    $coPathHtml = ((@($coPathSegs | ForEach-Object { "<span class=`"bp-crumb`">$(& $enc $_)</span>" }) -join '<span class="bp-sep">&rsaquo;</span>') + '<span class="bp-sep">&rsaquo;</span><span class="bp-crumb bp-crumb-end">Per Core</span>')

    $stCode = [string](Get-Prop $StatusPayload 'status' 'IDLE')
    $cpuMis = [bool](Get-Prop $StatusPayload 'cpuMismatchWithSavedState' $false)
    $coresArr = @(Get-Prop $StatusPayload 'cores' @())
    $verCores = @($coresArr | Where-Object { $null -ne (Get-Prop $_ 'finalCo' $null) })
    $hasFinalCores = ($stCode -eq 'COMPLETED' -and (-not $cpuMis) -and $verCores.Count -gt 0)
    $sbCo = [System.Text.StringBuilder]::new()
    if ($hasFinalCores) {
        foreach ($c in $verCores) {
            $lc = [int](Get-Prop $c 'logicalCore' 0)
            $fc = [int](Get-Prop $c 'finalCo' 0)
            $isPos = ($fc -gt 0)
            $valTxt = "$(if ($isPos) { 'Positive' } else { 'Negative' }) $([Math]::Abs($fc))"
            $posCls = if ($isPos) { ' pos' } else { '' }
            [void]$sbCo.AppendLine("<div class=`"bp-co-card`" role=`"checkbox`" aria-checked=`"false`" tabindex=`"0`" data-core-key=`"core-$lc`" onclick=`"togglePocketCheck('core-$lc')`" onkeydown=`"onPocketCardKey(event, 'core-$lc')`"><div class=`"bp-co-top`"><span class=`"bp-co-core`">Core $lc</span><span class=`"bp-co-chk`" aria-hidden=`"true`">&#x2713;</span></div><div class=`"bp-co-val$posCls`">$valTxt</div></div>")
        }
    }

    $pboMetaHtml = ''
    if ($hasFinalCores) {
        $pboSsr = Get-Prop $StatusPayload 'pboEnvelope' $null
        $effTempSsr = [int][Math]::Round([double](Get-Prop $hw 'effectiveMaxTempC' 92))
        $pptSsr = Get-Prop $pboSsr 'ppt' $null
        $pboMetaHtml = if ($null -ne $pptSsr -and [int]$pptSsr -gt 0) {
            "Power Limit: <strong>$([int]$pptSsr)W</strong> &bull; Thermal Limit: <strong>${effTempSsr}&deg;C</strong>"
        } else {
            "Thermal Limit: <strong>${effTempSsr}&deg;C</strong> &bull; Leave PBO Limits on <strong>Motherboard / Auto</strong>"
        }
        $csSsr = Get-Prop $StatusPayload 'curveShaper' $null
        $csSpecSsr = if ($null -ne $csSsr -and [bool](Get-Prop $csSsr 'tuned' $false)) { [string](Get-Prop $csSsr 'spec' '') } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($csSpecSsr)) {
            $pboMetaHtml += "<br>Zen 5 Curve Shaper: <strong>$(& $enc $csSpecSsr)</strong> (Low Temp = 0)"
        }
    }

    $prepCounterTxt = "0 of $($steps.Count) Done"
    $finalCounterTxt = if ($hasFinalCores) { "0 of $($verCores.Count) Cores Entered" } else { '0 of 0 Cores Entered' }
    $saveKeyEnc = & $enc $saveKey
    $finishCalmHtml = "When finished, press <kbd class=`"bp-kbd`">$saveKeyEnc</kbd> to Save &amp; Restart"
    $initialMode = if ($hasFinalCores) { 'final' } else { 'prep' }

    $out = $BaseHtml.Replace('<body data-initial-view="dashboard">', '<body class="view-bios" data-initial-view="bios">')
    $out = $out.Replace('<section id="biosPocketView" data-bp-mode="prep" data-save-key="F10" aria-label="BIOS Pocket Guide">', "<section id=`"biosPocketView`" data-bp-mode=`"$initialMode`" data-save-key=`"$saveKeyEnc`" aria-label=`"BIOS Pocket Guide`">")
    if ($hasFinalCores) {
        $out = $out.Replace('<span class="badge warn" id="bpReadinessBadge">Before Tuning</span>', '<span class="badge ok" id="bpReadinessBadge">Final Tune Ready</span>')
        $out = $out.Replace('<button class="bp-mode-btn active" id="bpModePrepBtn" type="button" role="tab" aria-selected="true" data-bp-mode="prep"', '<button class="bp-mode-btn" id="bpModePrepBtn" type="button" role="tab" aria-selected="false" data-bp-mode="prep"')
        $out = $out.Replace('<button class="bp-mode-btn" id="bpModeFinalBtn" type="button" role="tab" aria-selected="false" data-bp-mode="final"', '<button class="bp-mode-btn active" id="bpModeFinalBtn" type="button" role="tab" aria-selected="true" data-bp-mode="final"')
        $out = $out.Replace('<span class="bp-mode-sub" id="bpModeFinalSub">After Tune</span>', "<span class=`"bp-mode-sub`" id=`"bpModeFinalSub`">$($verCores.Count) Cores Ready</span>")
        $out = $out.Replace('<div class="bp-panel bp-no-final" id="bpFinalPanel"', '<div class="bp-panel" id="bpFinalPanel"')
    }
    $out = $out.Replace('<!--BIOS_POCKET_HW_SLOT-->', $hwBarHtml)
    $out = $out.Replace('<!--BIOS_POCKET_VENDOR_SLOT-->', (& $enc $vendor))
    $out = $out.Replace('<!--BIOS_POCKET_ENTER_SLOT-->', $sbEnter.ToString())
    $wdObjSsr = Get-Prop $adv 'watchdogTimerGuidance' $null
    $wdPathSsr = [string](Get-Prop $wdObjSsr 'biosPath' '')
    if ([string]::IsNullOrWhiteSpace($wdPathSsr)) {
        $wdPathSsr = switch ($vendor) {
            'ASUS'     { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable & NBIO / DF Watchdog Timer' }
            'MSI'      { 'Settings -> Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
            'Gigabyte' { 'Settings -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
            'ASRock'   { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
            default    { 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable' }
        }
    }
    $wdHtmlSsr = "<div class=`"bp-tip-hdr`"><span class=`"bp-tip-title`">Core Watchdog Timer = 2.68s</span><span class=`"bp-tip-pill`">Optional Safety Tip</span></div><div class=`"bp-tip-path`">$(& $enc $wdPathSsr)</div><div class=`"bp-tip-desc`">Turns silent hard-hangs into automatic resets for unattended crash recovery; zero performance overhead.</div>"

    $out = $out.Replace('<!--BIOS_POCKET_PREP_COUNTER_SLOT-->', $prepCounterTxt)
    $out = $out.Replace('<!--BIOS_POCKET_STEPS_SLOT-->', $sbSteps.ToString())
    $out = $out.Replace('<!--BIOS_POCKET_WATCHDOG_SLOT-->', $wdHtmlSsr)
    $out = $out.Replace('<!--BIOS_POCKET_PREP_FINISH_SLOT-->', $finishCalmHtml)
    $out = $out.Replace('<!--BIOS_POCKET_CO_PATH_SLOT-->', $coPathHtml)
    if ($hasFinalCores -and (-not [string]::IsNullOrWhiteSpace($pboMetaHtml))) {
        $out = $out.Replace('<div class="bp-path-meta" id="bpPboLine" style="display:none;"></div>', "<div class=`"bp-path-meta`" id=`"bpPboLine`" style=`"display:block;`">$pboMetaHtml</div>")
    }
    $out = $out.Replace('<!--BIOS_POCKET_FINAL_COUNTER_SLOT-->', $finalCounterTxt)
    $out = $out.Replace('<!--BIOS_POCKET_CO_SLOT-->', $sbCo.ToString())
    $out = $out.Replace('<!--BIOS_POCKET_FINAL_FINISH_SLOT-->', $finishCalmHtml)
    return $out
}

function Format-WebEstimateRange {
    param([double]$Minutes)
    $lo = $Minutes * 0.88
    $hi = $Minutes * 1.12
    if ($hi -lt 75.0) {
        $loM = [Math]::Max(15, [int]([Math]::Round($lo / 5.0) * 5))
        $hiM = [Math]::Max($loM + 5, [int]([Math]::Round($hi / 5.0) * 5))
        return "~$loM-$hiM min"
    }
    if ($Minutes -lt 1440.0) {
        $loH = $lo / 60.0
        $hiH = $hi / 60.0
        if ($Minutes -lt 360.0) {
            return ('~{0:0.0}-{1:0.0} hrs' -f [Math]::Round($loH, 1), [Math]::Round($hiH, 1))
        }
        $loHi = [Math]::Max(1, [int][Math]::Floor($loH))
        $hiHi = [Math]::Max($loHi + 1, [int][Math]::Ceiling($hiH))
        return "~$loHi-$hiHi hrs"
    }
    $fmtHalf = {
        param([double]$v)
        $h = [Math]::Round($v * 2.0) / 2.0
        if ([Math]::Abs($h - [Math]::Round($h)) -lt 0.01) { return "$([int][Math]::Round($h))" }
        return ('{0:0.0}' -f $h)
    }
    $loD = & $fmtHalf ($lo / 1440.0)
    $hiD = & $fmtHalf ([Math]::Max(([double]$loD) + 0.5, $hi / 1440.0))
    return "~$loD-$hiD days"
}

function Get-WebProfileEstimates {
    param(
        [int]$PhysicalCores = 6,
        [bool]$CurveShaperSupported = $false
    )
    $n = if ($PhysicalCores -gt 0) { $PhysicalCores } else { 6 }
    $csAdd = if ($CurveShaperSupported) { 1.0 } else { 0.0 }
    $expMin = (1.2 + ($n * 3.6)) + (5.0 + ($n * 1.65) + ($csAdd * 0.8))
    $stdDisc = 2.0 + ($n * 7.8)
    $stdVal  = 38.0 + ($n * 7.6) + ($csAdd * 1.8)
    $ovDisc  = 3.5 + ($n * 24.0)
    $ovVal   = 212.0 + ($n * 35.0) + ($csAdd * 3.8)
    $fwDisc  = 6.0 + ($n * 48.0)
    $fwVal   = 2760.0 + ($n * 225.0) + ($csAdd * 9.0)
    return [ordered]@{
        physicalCores = $n
        fresh = [ordered]@{
            Express   = Format-WebEstimateRange -Minutes $expMin
            Standard  = Format-WebEstimateRange -Minutes ($stdDisc + $stdVal)
            Overnight = Format-WebEstimateRange -Minutes ($ovDisc + $ovVal)
            FullWeek  = Format-WebEstimateRange -Minutes ($fwDisc + $fwVal)
        }
        deepen = [ordered]@{
            Express   = Format-WebEstimateRange -Minutes $expMin
            Standard  = Format-WebEstimateRange -Minutes $stdVal
            Overnight = Format-WebEstimateRange -Minutes $ovVal
            FullWeek  = Format-WebEstimateRange -Minutes $fwVal
        }
    }
}

function Get-StatusApiPayload {
    $statePath = $cfg.Paths.StateFile
    $dashPath = Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
    $mdPath = Join-Path $cfg.Paths.ReportsDir 'FINAL_REPORT.md'
    $applyPath = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
    $activeInfo = Get-ActiveRunInfo -Config $cfg
    $isRunActive = [bool]$activeInfo.IsActive
    $activePidsList = @($activeInfo.Pids)

    $liveHw = Get-LiveProcessorIdentity
    $bootStatus = Get-CachedBootAutoApplyStatus -LiveIdentity $liveHw
    $bootAutoEnabled = [bool]$bootStatus.isActive
    $bootMetaObj = $bootStatus.meta
    $runHistoryList = @(Get-WebCompletedRunHistoryReadOnly -Config $cfg)

    $lanUrlVal = if ($script:LanBound -and -not [string]::IsNullOrWhiteSpace($script:CachedLanIp)) {
        "http://$($script:CachedLanIp):$($script:ListenPort)"
    } else { '' }
    $consent = Get-TelemetryConsent -Config $cfg
    $ramAdvNow = Get-CachedRamAdvisory
    $boardInfoNow = Get-CachedMotherboardInfo

    if (-not (Test-Path -Path $statePath)) {
        $initStatus = if ($isRunActive) { 'RUNNING' } else { 'IDLE' }
        $initProf   = if ($isRunActive -and $activeInfo.ProfileName) { $activeInfo.ProfileName } else { '' }
        $initStage  = if ($isRunActive -and $activeInfo.Stage) { $activeInfo.Stage } else { 'Ready to start' }
        $siNoState  = Get-WebSiliconIntelligence -State $null -LiveIdentity $liveHw
        $liveBiosGuide = Get-VendorBiosGuide -MbVendor $boardInfoNow.mbVendor -MbName $boardInfoNow.mbName
        $advNoState = Get-WebHardwareAdvisor -State $null -LiveIdentity $liveHw -RamAdvisory $ramAdvNow -BiosGuide $liveBiosGuide -BoardInfo $boardInfoNow
        $estNoState = Get-WebProfileEstimates -PhysicalCores ([int]$liveHw.PhysicalCores) -CurveShaperSupported ([bool](Get-Prop $advNoState 'curveShaperSupported' $false))
        return [ordered]@{
            ok                        = $true
            hasState                  = $false
            status                    = $initStatus
            currentPhase              = if ($isRunActive) { 'Initializing' } else { 'Idle' }
            profileName               = $initProf
            upgradedFromProfile       = ''
            upgradableTargets         = @()
            completedSourceProfile    = ''
            profileEstimates          = $estNoState
            elapsedSeconds            = 0.0
            allCoreHardCrashes        = 0
            liveCpuName               = $liveHw.CpuName
            livePhysicalCores         = $liveHw.PhysicalCores
            liveLogicalThreads        = $liveHw.LogicalThreads
            liveMbName                = $boardInfoNow.mbName
            liveBiosVersion           = $boardInfoNow.biosVersion
            cpuMismatchWithSavedState = $false
            cpuMismatchReason         = ''
            userSafetyAddCo           = 0
            lanBound                  = [bool]$script:LanBound
            lanUrl                    = $lanUrlVal
            activeProcessRunning      = $isRunActive
            activePids                = $activePidsList
            activeRunUpdatedUtc       = ''
            staticReportAvailable     = (Test-Path -Path $dashPath)
            finalReportAvailable      = (Test-Path -Path $mdPath)
            applyScriptAvailable      = (Test-Path -Path $applyPath)
            bootAutoApplyEnabled      = $bootAutoEnabled
            bootAutoApplyStatus       = $bootStatus
            bootAutoApplyMeta         = $bootMetaObj
            postCrashAlert            = $bootStatus.postCrashAlert
            runHistory                = $runHistoryList
            telemetryConsent          = [ordered]@{ hasDecision = $consent.HasDecision; optedIn = $consent.OptedIn; decidedUtc = $consent.DecidedUtc }
            siliconLottery            = $null
            siliconIntelligence       = $siNoState
            canSubmitTelemetry        = $false
            publicStatsUrl            = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
            ramAdvisory               = $ramAdvNow
            advisor                   = $advNoState
            biosGuide                 = [ordered]@{
                vendor             = $liveBiosGuide.Vendor
                entryKey           = $liveBiosGuide.EntryKey
                pboPath            = $liveBiosGuide.PboPath
                curveOptimizerPath = $liveBiosGuide.CurveOptimizerPath
                menuNote           = $liveBiosGuide.MenuNote
                saveKey            = $liveBiosGuide.SaveKey
            }
            biosCheatSheetText        = ''
            biosCheatSheetQrUrl       = ''
            biosCheatSheetQrSvg       = ''
            timestampUtc              = [DateTime]::UtcNow.ToString('O')
            progress                  = [ordered]@{
                phaseIndex            = 0
                totalPhases           = 8
                percentComplete       = 0
                estimatedRemainingMin = $null
                etaText               = if ($isRunActive) { 'Starting...' } else { 'Ready' }
                activeStageLabel      = $initStage
            }
            hardware                  = $null
            cores                     = @()
            activeTest                = $null
            hardCrashes               = 0
            softErrors                = 0
            totalStabilityEvents      = 0
            pboEnvelope               = $null
            soak                      = $null
            baseline                  = $null
            finalBench                = $null
            crashHistory              = @()
            abortReason               = ''
        }
    }

    $rawJson = Read-TextShared -Path $statePath
    $state = $null
    if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
        try { $state = $rawJson | ConvertFrom-Json -AsHashtable } catch { $state = $null }
    }
    if ($null -eq $state) {
        # Brief retry in case an atomic state swap was mid-move on Windows NTFS
        Start-Sleep -Milliseconds 40
        $rawJson = Read-TextShared -Path $statePath
        if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
            try { $state = $rawJson | ConvertFrom-Json -AsHashtable } catch { $state = $null }
        }
    }
    if ($null -eq $state) {
        $siUnreadable = Get-WebSiliconIntelligence -State $null -LiveIdentity $liveHw
        $liveBiosGuide2 = Get-VendorBiosGuide -MbVendor $boardInfoNow.mbVendor -MbName $boardInfoNow.mbName
        $advUnreadable = Get-WebHardwareAdvisor -State $null -LiveIdentity $liveHw -RamAdvisory $ramAdvNow -BiosGuide $liveBiosGuide2 -BoardInfo $boardInfoNow
        $estUnreadable = Get-WebProfileEstimates -PhysicalCores ([int]$liveHw.PhysicalCores) -CurveShaperSupported ([bool](Get-Prop $advUnreadable 'curveShaperSupported' $false))
        return [ordered]@{
            ok                        = $true
            hasState                  = $false
            status                    = if ($isRunActive) { 'RUNNING' } else { 'IDLE' }
            currentPhase              = if ($isRunActive) { 'Updating' } else { 'Idle' }
            profileName               = if ($isRunActive -and $activeInfo.ProfileName) { $activeInfo.ProfileName } else { '' }
            upgradedFromProfile       = ''
            upgradableTargets         = @()
            completedSourceProfile    = ''
            profileEstimates          = $estUnreadable
            elapsedSeconds            = 0.0
            allCoreHardCrashes        = 0
            liveCpuName               = $liveHw.CpuName
            livePhysicalCores         = $liveHw.PhysicalCores
            liveLogicalThreads        = $liveHw.LogicalThreads
            liveMbName                = $boardInfoNow.mbName
            liveBiosVersion           = $boardInfoNow.biosVersion
            cpuMismatchWithSavedState = $false
            cpuMismatchReason         = ''
            userSafetyAddCo           = 0
            lanBound                  = [bool]$script:LanBound
            lanUrl                    = $lanUrlVal
            activeProcessRunning      = $isRunActive
            activePids                = $activePidsList
            activeRunUpdatedUtc       = ''
            staticReportAvailable     = (Test-Path -Path $dashPath)
            finalReportAvailable      = (Test-Path -Path $mdPath)
            applyScriptAvailable      = (Test-Path -Path $applyPath)
            bootAutoApplyEnabled      = $bootAutoEnabled
            bootAutoApplyStatus       = $bootStatus
            bootAutoApplyMeta         = $bootMetaObj
            postCrashAlert            = $bootStatus.postCrashAlert
            runHistory                = $runHistoryList
            telemetryConsent          = [ordered]@{ hasDecision = $consent.HasDecision; optedIn = $consent.OptedIn; decidedUtc = $consent.DecidedUtc }
            siliconLottery            = $null
            siliconIntelligence       = $siUnreadable
            canSubmitTelemetry        = $false
            publicStatsUrl            = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
            ramAdvisory               = $ramAdvNow
            advisor                   = $advUnreadable
            biosGuide                 = [ordered]@{
                vendor             = $liveBiosGuide2.Vendor
                entryKey           = $liveBiosGuide2.EntryKey
                pboPath            = $liveBiosGuide2.PboPath
                curveOptimizerPath = $liveBiosGuide2.CurveOptimizerPath
                menuNote           = $liveBiosGuide2.MenuNote
                saveKey            = $liveBiosGuide2.SaveKey
            }
            biosCheatSheetText        = ''
            biosCheatSheetQrUrl       = ''
            biosCheatSheetQrSvg       = ''
            timestampUtc              = [DateTime]::UtcNow.ToString('O')
            progress                  = [ordered]@{
                phaseIndex            = 0
                totalPhases           = 8
                percentComplete       = 0
                estimatedRemainingMin = $null
                etaText               = if ($isRunActive) { 'Updating...' } else { 'Ready' }
                activeStageLabel      = if ($isRunActive) { 'Syncing state...' } else { 'Ready to start' }
            }
            hardware                  = $null
            cores                     = @()
            activeTest                = $null
            hardCrashes               = 0
            softErrors                = 0
            totalStabilityEvents      = 0
            pboEnvelope               = $null
            soak                      = $null
            baseline                  = $null
            finalBench                = $null
            crashHistory              = @()
            abortReason               = ''
        }
    }
    $hw = Get-Prop $state 'hardware' $null
    $isSimSt = [bool](Get-Prop $state 'simulated' $false)
    $hwMatch = Test-StateMatchesHardware -State $state -LiveIdentity $liveHw
    $cpuMismatch = (-not $isSimSt) -and [bool]$hwMatch.IsCpuMismatch
    $cpuName = [string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')
    $isX3d = [bool](Get-Prop $hw 'isX3d' ($cpuName -match 'X3D'))
    $archGen = [string](Get-Prop $hw 'archGeneration' '')
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $state 'cores' $null

    $ccds = [int](Get-Prop $hw 'ccds' 0)
    if ($ccds -le 0) {
        $distinctCcds = [System.Collections.Generic.HashSet[int]]::new()
        for ($i = 0; $i -lt $physCores; $i++) {
            [void]$distinctCcds.Add([int](Get-Prop (Get-Prop $coresMap "$i" $null) 'ccd' 0))
        }
        $ccds = [Math]::Max(1, $distinctCcds.Count)
    }

    $cfgMaxTemp = [double](Get-Prop $cfg.Safety 'maxTempC' 92.0)
    $recMaxTemp = [double](Get-Prop $hw 'recommendedMaxTempC' 0)
    $effMaxTemp = [double](Get-Prop $hw 'effectiveMaxTempC' 0)
    if ($effMaxTemp -le 0) {
        $effMaxTemp = if ($recMaxTemp -gt 0) { [Math]::Min($cfgMaxTemp, $recMaxTemp) } else { $cfgMaxTemp }
    }

    $bufRaw = Get-Prop $state 'safetyBufferCo' $null
    if ($null -eq $bufRaw) { $bufRaw = Get-Prop $cfg.Safety 'safetyBufferCo' 1 }
    $buf = [int]$bufRaw
    $userSafetyAdd = [int](Get-Prop $state 'userSafetyAddCo' 0)
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $cfg.Safety 'coMax' 5))

    $stCodeNow = [string](Get-Prop $state 'status' 'RUNNING')
    $isAbortedSt = ($stCodeNow -like 'ABORTED*')
    $bclkMhzNow = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $state 'bclkMhz' 100.0))
    if ($bclkMhzNow -lt 95.0 -or $bclkMhzNow -gt 120.0) { $bclkMhzNow = 100.0 }
    $initFmaxNow = [int](Get-Prop $hw 'initialFmaxMhz' 0)
    $truePeakFmaxNow = [int](Get-Prop $hw 'truePeakFmaxMhz' 0)
    if ($truePeakFmaxNow -le 0 -and $initFmaxNow -gt 0) {
        $truePeakFmaxNow = [int][Math]::Round($initFmaxNow * ($bclkMhzNow / 100.0))
    }

    $coreList = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        $ccdNum = [int](Get-Prop $cs 'ccd' 0)
        $ccdLabel = if ($ccds -gt 1 -and $isX3d -and $ccdNum -eq 0) { 'CCD 0 (V-Cache)' }
                    elseif ($ccds -gt 1 -and $isX3d) { "CCD $ccdNum (Freq)" }
                    elseif ($isX3d -and $ccdNum -eq 0) { 'CCD 0 (V-Cache)' }
                    else { "CCD $ccdNum" }

        $finalRec = Get-Prop $cs 'finalRecommendedCo' $null
        $combLim = Get-Prop $cs 'combinedLimit' $null
        $deepLim = Get-Prop $cs 'deepIsolatedLimit' $null
        $roughLim = Get-Prop $cs 'roughLimit' $null
        $finalCo = if ($isAbortedSt) { $null }
                   elseif ($null -ne $finalRec) { [int]$finalRec }
                   elseif ($null -ne $combLim) { [Math]::Min($coMax, [int]$combLim + $buf) }
                   elseif ($null -ne $deepLim) { [Math]::Min($coMax, [int]$deepLim + $buf) }
                   else { $null }
        $discFinal = if ($null -ne $finalCo) { [int](Get-Prop $cs 'discoveredFinalCo' $finalCo) } else { $null }
        $userAdj = [int](Get-Prop $cs 'userAdjustCo' 0)

        $coreList.Add([ordered]@{
            logicalCore       = $i
            ccd               = $ccdNum
            ccdLabel          = $ccdLabel
            physicalSlot      = [int](Get-Prop $cs 'physicalSlot' $i)
            cppcPerfRank      = [int](Get-Prop $cs 'cppcPerfRank' 0)
            roughLimit        = $roughLim
            roughCandidate    = Get-Prop $cs 'roughCandidate' $null
            perfKnee          = Get-Prop $cs 'perfKnee' $null
            deepIsolatedLimit = $deepLim
            deepCandidate     = Get-Prop $cs 'deepCandidate' $null
            combinedLimit     = $combLim
            combinedCandidate = Get-Prop $cs 'combinedCandidate' $null
            discoveredFinalCo = $discFinal
            userAdjustCo      = $userAdj
            finalCo           = $finalCo
            biosSign          = if ($null -eq $finalCo) { 'Unverified' } elseif ($finalCo -le 0) { 'Negative' } else { 'Positive' }
            biosMagnitude     = if ($null -eq $finalCo) { $null } else { [Math]::Abs($finalCo) }
            hardCrashes       = [int](Get-Prop $cs 'hardCrashes' 0)
            softErrors        = [int](Get-Prop $cs 'softErrors' 0)
        })
    }

    $sumHardCrashes = 0
    $sumSoftErrors = 0
    foreach ($cItem in $coreList) {
        $sumHardCrashes += [int]$cItem['hardCrashes']
        $sumSoftErrors += [int]$cItem['softErrors']
    }

    $prog = Get-RunProgressSummary -State $state
    $mbVendor = [string](Get-Prop $hw 'mbVendor' '')
    $mbName = [string](Get-Prop $hw 'mbName' 'AM5 Motherboard')
    $biosGuide = Get-VendorBiosGuide -MbVendor $mbVendor -MbName $mbName

    $crashesAll = @(Get-Prop $state 'crashHistory' @())
    $recentCrashes = if ($crashesAll.Count -gt 20) { @($crashesAll[($crashesAll.Count - 20)..($crashesAll.Count - 1)]) } else { $crashesAll }
    $histHardCrashes = 0
    $allCoreHardCrashes = 0
    $histSoftErrors = 0
    foreach ($ch in $crashesAll) {
        if ($null -eq $ch) { continue }
        $chType = [string](Get-Prop $ch 'type' '')
        if ([string]::IsNullOrWhiteSpace($chType)) { continue }
        if ($chType -ieq 'HARD_CRASH') {
            $histHardCrashes++
            $chCore = Get-Prop $ch 'core' $null
            if ($null -eq $chCore) { $allCoreHardCrashes++ }
        }
        else { $histSoftErrors++ }
    }
    $totalHardCrashes = [Math]::Max($sumHardCrashes + $allCoreHardCrashes, $histHardCrashes)
    $totalSoftErrors  = [Math]::Max($sumSoftErrors, $histSoftErrors)

    $elapsedSecWeb = [double](Get-Prop $state 'elapsedSeconds' 0.0)
    $stStartedIso = Convert-IsoUtcString (Get-Prop $state 'startedUtc' '')
    $stCompletedIso = Convert-IsoUtcString (Get-Prop $state 'completedUtc' '')
    $stUpdatedIso = Convert-IsoUtcString (Get-Prop $state 'updatedUtc' '')
    if ($elapsedSecWeb -le 0.0 -and -not [string]::IsNullOrWhiteSpace($stStartedIso)) {
        $endIsoWeb = if (-not [string]::IsNullOrWhiteSpace($stCompletedIso)) { $stCompletedIso } else { $stUpdatedIso }
        try {
            if (-not [string]::IsNullOrWhiteSpace($endIsoWeb)) {
                $sDtW = [DateTime]::Parse($stStartedIso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $eDtW = [DateTime]::Parse($endIsoWeb, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $dSecW = ($eDtW - $sDtW).TotalSeconds
                if ($dSecW -gt 0.0) { $elapsedSecWeb = [Math]::Round($dSecW, 1) }
            }
        } catch {}
    }
    $webAdvNow = Get-WebHardwareAdvisor -State $state -LiveIdentity $liveHw -RamAdvisory $ramAdvNow -BiosGuide $biosGuide -BoardInfo $boardInfoNow
    $estCoresWeb = if ([int]$liveHw.PhysicalCores -gt 0) { [int]$liveHw.PhysicalCores } elseif ($physCores -gt 0) { $physCores } else { 6 }
    $estWeb = Get-WebProfileEstimates -PhysicalCores $estCoresWeb -CurveShaperSupported ([bool](Get-Prop $webAdvNow 'curveShaperSupported' $false))

    $upgTargets = [System.Collections.Generic.List[string]]::new()
    $upgSrcProf = ''
    foreach ($candProf in @('Standard', 'Overnight', 'FullWeek')) {
        $uc = Test-CanUpgradeStateToProfile -State $state -TargetProfile $candProf -LiveIdentity $liveHw
        if ($uc.CanUpgrade) {
            $upgTargets.Add($candProf)
            if ([string]::IsNullOrWhiteSpace($upgSrcProf)) { $upgSrcProf = $uc.SourceProfile }
        }
    }
    $canSubmitTelem = ($stCodeNow -eq 'COMPLETED' -and (-not [bool](Get-Prop $state 'simulated' $false)) -and (-not $cpuMismatch))
    $pboNow = Get-Prop $state 'pboEnvelope' $null
    $cheatText = ''
    $cheatQrUrl = ''
    $cheatQrSvg = ''
    $allCoresVerifiedWeb = ($coreList.Count -gt 0 -and @($coreList | Where-Object { $null -ne $_['finalCo'] }).Count -eq $coreList.Count)
    if ($stCodeNow -eq 'COMPLETED' -and $allCoresVerifiedWeb) {
        try {
            $coArr = [int[]]@($coreList | ForEach-Object { [int]$_['finalCo'] })
            $csNowWeb = Get-Prop $state 'curveShaper' $null
            $csQrWeb = if ($null -ne $csNowWeb -and [bool](Get-Prop $csNowWeb 'tuned' $false)) { [string](Get-Prop $csNowWeb 'spec' '') } else { '' }
            $cheatText = Get-BiosCheatSheetQrPayload -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pboNow 'ppt' $null) -ThermalCapC ([int]$effMaxTemp)
            $cheatQrUrl = Get-BiosCheatSheetQrUrl -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pboNow 'ppt' $null) -ThermalCapC ([int]$effMaxTemp) -CurveShaperSpec $csQrWeb -CpuName $cpuName -BclkMhz $bclkMhzNow
            $cheatQrSvg = Get-QrCodeSvg -Text $cheatQrUrl -QuietZone 2
        } catch {}
    }

    $runHistoryList = @(Merge-CompletedStateIntoRunHistory -RunHistory $runHistoryList -State $state)

    return [ordered]@{
        ok                        = $true
        hasState                  = $true
        status                    = $stCodeNow
        currentPhase              = [string](Get-Prop $state 'currentPhase' '')
        profileName               = [string](Get-Prop $state 'profileName' '')
        upgradedFromProfile       = [string](Get-Prop $state 'upgradedFromProfile' '')
        upgradableTargets         = $upgTargets.ToArray()
        completedSourceProfile    = $upgSrcProf
        profileEstimates          = $estWeb
        elapsedSeconds            = $elapsedSecWeb
        allCoreHardCrashes        = $allCoreHardCrashes
        liveCpuName               = $liveHw.CpuName
        livePhysicalCores         = $liveHw.PhysicalCores
        liveLogicalThreads        = $liveHw.LogicalThreads
        liveMbName                = $boardInfoNow.mbName
        liveBiosVersion           = $boardInfoNow.biosVersion
        cpuMismatchWithSavedState = $cpuMismatch
        cpuMismatchReason         = if ($cpuMismatch) { $hwMatch.Reason } else { '' }
        startedUtc                = Convert-IsoUtcString (Get-Prop $state 'startedUtc' '')
        attemptStartedUtc         = Convert-IsoUtcString (Get-Prop $state 'attemptStartedUtc' (Get-Prop $state 'startedUtc' ''))
        updatedUtc                = Convert-IsoUtcString (Get-Prop $state 'updatedUtc' '')
        abortReason               = [string](Get-Prop $state 'abortReason' '')
        abortCategory             = [string](Get-Prop $state 'abortCategory' '')
        pauseReason               = [string](Get-Prop $state 'pauseReason' '')
        safetyBufferCo            = $buf
        userSafetyAddCo           = $userSafetyAdd
        lanBound                  = [bool]$script:LanBound
        lanUrl                    = $lanUrlVal
        activeProcessRunning      = $isRunActive
        activePids                = $activePidsList
        activeRunStage            = [string](Get-Prop $activeInfo 'Stage' '')
        activeRunSessionId        = [int](Get-Prop $activeInfo 'SessionId' -1)
        activeRunPrincipal        = [string](Get-Prop $activeInfo 'Principal' '')
        activeRunUpdatedUtc       = Convert-IsoUtcString ([string](Get-Prop $activeInfo 'UpdatedUtc' ''))
        staticReportAvailable     = (Test-Path -Path $dashPath)
        finalReportAvailable      = (Test-Path -Path $mdPath)
        applyScriptAvailable      = ($stCodeNow -eq 'COMPLETED' -and (Test-Path -Path $applyPath))
        bootAutoApplyEnabled      = $bootAutoEnabled
        bootAutoApplyStatus       = $bootStatus
        bootAutoApplyMeta         = $bootMetaObj
        postCrashAlert            = $bootStatus.postCrashAlert
        runHistory                = $runHistoryList
        telemetryConsent          = [ordered]@{ hasDecision = $consent.HasDecision; optedIn = $consent.OptedIn; decidedUtc = $consent.DecidedUtc }
        siliconLottery            = Get-Prop $state 'siliconLottery' $null
        siliconIntelligence       = Get-WebSiliconIntelligence -State $state -LiveIdentity $liveHw
        canSubmitTelemetry        = $canSubmitTelem
        publicStatsUrl            = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
        ramAdvisory               = $ramAdvNow
        advisor                   = $webAdvNow
        biosGuide                 = [ordered]@{
            vendor             = $biosGuide.Vendor
            entryKey           = $biosGuide.EntryKey
            pboPath            = $biosGuide.PboPath
            curveOptimizerPath = $biosGuide.CurveOptimizerPath
            menuNote           = $biosGuide.MenuNote
            saveKey            = $biosGuide.SaveKey
        }
        biosCheatSheetText        = $cheatText
        biosCheatSheetQrUrl       = $cheatQrUrl
        biosCheatSheetQrSvg       = $cheatQrSvg
        timestampUtc              = [DateTime]::UtcNow.ToString('O')
        progress                  = [ordered]@{
            phaseIndex            = $prog.PhaseIndex
            totalPhases           = $prog.TotalPhases
            percentComplete       = $prog.PercentComplete
            estimatedRemainingMin = $prog.EstimatedRemainingMin
            etaText               = $prog.EtaText
            activeStageLabel      = $prog.ActiveStageLabel
        }
        hardware                  = [ordered]@{
            cpuName           = $cpuName
            codeName          = [string](Get-Prop $hw 'codeName' '')
            archGeneration    = $archGen
            isX3d             = $isX3d
            bclkMhz           = $bclkMhzNow
            truePeakFmaxMhz   = $truePeakFmaxNow
            ccds              = $ccds
            physicalCores     = $physCores
            logicalThreads    = [int](Get-Prop $hw 'logicalThreads' ($physCores * 2))
            mbVendor          = $mbVendor
            mbName            = $mbName
            biosVersion       = $( $bv = [string](Get-Prop $hw 'biosVersion' ''); if (-not [string]::IsNullOrWhiteSpace($bv)) { $bv } else { [string]$boardInfoNow.biosVersion } )
            agesaVersion      = [string](Get-Prop $hw 'agesaVersion' '')
            effectiveMaxTempC = $effMaxTemp
            biosGuideVendor   = $biosGuide.Vendor
            biosGuidePath     = $biosGuide.PboPath
        }
        cores                     = $coreList.ToArray()
        activeTest                = Get-Prop $state 'activeTest' $null
        hardCrashes               = $totalHardCrashes
        softErrors                = $totalSoftErrors
        totalStabilityEvents      = [Math]::Max(($totalHardCrashes + $totalSoftErrors), $crashesAll.Count)
        pboEnvelope               = Get-Prop $state 'pboEnvelope' $null
        curveShaper               = Get-Prop $state 'curveShaper' $null
        abSummary                 = Get-Prop $state 'abSummary' $null
        soak                      = Get-Prop $state 'soak' $null
        baseline                  = Get-Prop $state 'baseline' $null
        finalBench                = Get-Prop $state 'finalBench' $null
        crashHistory              = @($recentCrashes)
    }
}

function Get-DashboardSnapshot {
    return (Get-StatusApiPayload)
}

function Get-EventsApiPayload {
    $path = $cfg.Paths.EventsLog
    if (-not (Test-Path -Path $path)) {
        return [ordered]@{ ok = $true; count = 0; events = @() }
    }
    $tailRes = Read-TailLinesShared -Path $path -MaxLines 80 -TailBytes 131072
    $tail = @($tailRes.Lines)
    if ($tail.Count -eq 0) {
        return [ordered]@{ ok = $true; count = 0; events = @() }
    }
    $parsed = [System.Collections.Generic.List[object]]::new()
    foreach ($ln in $tail) {
        try {
            $parsed.Add(($ln | ConvertFrom-Json))
        } catch {}
    }
    return [ordered]@{
        ok     = $true
        count  = $parsed.Count
        events = $parsed.ToArray()
    }
}

function Get-TelemetryApiPayload {
    $path = $cfg.Paths.TelemetryCsv
    if (-not (Test-Path -Path $path)) {
        return [ordered]@{ ok = $true; count = 0; rows = @() }
    }
    $tailRes = Read-TailLinesShared -Path $path -MaxLines 240 -TailBytes 196608 -IncludeHeaderLine
    $header = $tailRes.Header
    $dataLines = @($tailRes.Lines)
    if ([string]::IsNullOrWhiteSpace($header) -or $dataLines.Count -eq 0) {
        return [ordered]@{ ok = $true; count = 0; rows = @() }
    }

    $cutoffUtc = [DateTime]::MinValue
    if (Test-Path -Path $cfg.Paths.StateFile) {
        $stTmp = Read-JsonShared -Path $cfg.Paths.StateFile
        if ($null -ne $stTmp) {
            $sinceVal = Get-Prop $stTmp 'attemptStartedUtc' (Get-Prop $stTmp 'startedUtc' $null)
            $cutoffUtc = ConvertFrom-UtcTimestamp -Value $sinceVal
        }
    }

    $csvSubset = (@($header) + $dataLines) -join "`n"
    $rows = @($csvSubset | ConvertFrom-Csv)
    if ($cutoffUtc -gt [DateTime]::MinValue -and $rows.Count -gt 0) {
        $rows = @($rows | Where-Object {
            $dt = ConvertFrom-UtcTimestamp -Value (Get-Prop $_ 'TimestampUtc' $null)
            ($dt -eq [DateTime]::MinValue) -or ($dt -ge $cutoffUtc)
        })
    }
    if ($rows.Count -gt 120) {
        $rows = @($rows[($rows.Count - 120)..($rows.Count - 1)])
    }
    return [ordered]@{
        ok    = $true
        count = $rows.Count
        rows  = $rows
    }
}

function Get-DoctorApiPayload {
    param([switch]$ForceRefresh)
    $ageSec = ([DateTime]::UtcNow - $script:DoctorCacheUtc).TotalSeconds
    if (-not $ForceRefresh -and $null -ne $script:DoctorCache -and $ageSec -lt 30) {
        return $script:DoctorCache
    }
    if ($ForceRefresh) {
        $script:VcacheParkingCache = $null
        $script:VcacheParkingCacheUtc = [DateTime]::MinValue
    }
    $doctorScript = Join-Path $PSScriptRoot 'Test-SystemDoctor.ps1'
    if (-not (Test-Path -Path $doctorScript)) {
        return [ordered]@{ ok = $false; score = 0; error = 'Test-SystemDoctor.ps1 not found'; checks = @() }
    }
    $raw = (& $doctorScript -Json | Out-String).Trim()
    $parsed = $raw | ConvertFrom-Json
    $script:DoctorCache = $parsed
    $script:DoctorCacheUtc = [DateTime]::UtcNow
    return $parsed
}

function Test-AllowedHost {
    param([Parameter(Mandatory)]$Request)
    $hostHdr = [string]$Request.Headers['Host']
    if ([string]::IsNullOrWhiteSpace($hostHdr)) { return $false }
    if ($hostHdr -imatch '^(127\.0\.0\.1|localhost|\[::1\])(:\d+)?$') { return $true }
    if ($script:LanBound) {
        # Strictly allow private RFC1918 IPv4 literals only — arbitrary DNS hostnames still return HTTP 403 (anti-DNS-rebinding)
        if ($hostHdr -match '^(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[0-1])\.\d{1,3}\.\d{1,3})(:\d+)?$') {
            return $true
        }
    }
    return $false
}

function Test-IsLoopbackClient {
    param([Parameter(Mandatory)]$Request)
    $ep = $Request.RemoteEndPoint
    if ($null -eq $ep -or $null -eq $ep.Address) { return $true }
    return [System.Net.IPAddress]::IsLoopback($ep.Address)
}

function Test-PostCsrfSafe {
    param([Parameter(Mandatory)]$Request)
    $origin = [string]$Request.Headers['Origin']
    $hasValidOrigin = $false
    if (-not [string]::IsNullOrWhiteSpace($origin)) {
        $isLoopOrigin = ($origin -imatch '^https?://(127\.0\.0\.1|localhost|\[::1\])(:\d+)?$')
        $isLanOrigin  = ($script:LanBound -and ($origin -match '^https?://(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[0-1])\.\d{1,3}\.\d{1,3})(:\d+)?$'))
        if (-not $isLoopOrigin -and -not $isLanOrigin) {
            return $false
        }
        $hasValidOrigin = $true
    }
    $secFetchSite = [string]$Request.Headers['Sec-Fetch-Site']
    if (-not [string]::IsNullOrWhiteSpace($secFetchSite)) {
        if ($secFetchSite -ieq 'cross-site') {
            return $false
        }
    }
    $uiHeader = [string]$Request.Headers['X-Undervolty-UI']
    if ([string]::IsNullOrWhiteSpace($uiHeader)) {
        $uiHeader = [string]$Request.Headers['X-UndervoltFinder-UI']
    }
    if ($uiHeader -ne '1' -and (-not $hasValidOrigin)) {
        return $false
    }
    return $true
}

function Get-LaunchArgumentsList {
    param(
        [Parameter(Mandatory)][string]$OrchestratorScriptPath,
        [Parameter(Mandatory)][string]$ProfileName,
        [bool]$Fresh = $false,
        [bool]$UpgradeFromPrevious = $false,
        [bool]$IncludeCinebench = $false,
        [bool]$StartFromCurrentCo = $false,
        [bool]$UseSmartVfSeed = $true
    )
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('-NoProfile')
    $argsList.Add('-ExecutionPolicy')
    $argsList.Add('Bypass')
    $argsList.Add('-NoExit')
    $argsList.Add('-File')
    $argsList.Add("`"$OrchestratorScriptPath`"")
    $argsList.Add('-Profile')
    $argsList.Add($ProfileName)
    $argsList.Add('-SkipBootGrace')
    if ($Fresh) { $argsList.Add('-Fresh') }
    elseif ($UpgradeFromPrevious) { $argsList.Add('-UpgradeFromPrevious') }
    if ($IncludeCinebench) { $argsList.Add('-IncludeCinebench') }
    if ($StartFromCurrentCo -and (-not $UpgradeFromPrevious)) { $argsList.Add('-StartFromCurrentCo') }
    if (-not $UseSmartVfSeed) { $argsList.Add('-IgnoreSiliconHistory') }
    return ,$argsList.ToArray()
}

function Invoke-LaunchApi {
    param([Parameter(Mandatory)][string]$BodyText)
    if ([string]::IsNullOrWhiteSpace($BodyText)) {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Request body is required.' } }
    }
    $req = $null
    try {
        $req = $BodyText | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid JSON request body.' } }
    }

    $profile = [string](Get-Prop $req 'profile' '')
    if ($script:AllowedProfiles -notcontains $profile) {
        return @{
            StatusCode = 400
            Payload    = [ordered]@{
                ok    = $false
                error = "Invalid profile '$profile'. Allowed values: $($script:AllowedProfiles -join ', ')."
            }
        }
    }

    $fresh = [bool](Get-Prop $req 'fresh' $false)
    $upgradeFromPrev = [bool](Get-Prop $req 'upgradeFromPrevious' $false)
    $includeCb = [bool](Get-Prop $req 'includeCinebench' $false)
    $startFromCo = [bool](Get-Prop $req 'startFromCurrentCo' $false)
    $useSmartVfSeed = $true
    $smartVfProp = $req.PSObject.Properties['useSmartVfSeed']
    if ($null -ne $smartVfProp -and $null -ne $smartVfProp.Value) {
        if ($smartVfProp.Value -isnot [bool]) {
            return @{
                StatusCode = 400
                Payload    = [ordered]@{
                    ok    = $false
                    error = "Invalid 'useSmartVfSeed' value. Expected boolean true or false."
                }
            }
        }
        $useSmartVfSeed = [bool]$smartVfProp.Value
    }

    $active = @(Get-ActiveOrchestratorProcesses)
    $activeRunCheck = Get-ActiveRunInfo -Config $cfg
    if ($active.Count -gt 0 -or [bool]$activeRunCheck.IsActive) {
        $pidsStr = if ($active.Count -gt 0) {
            ($active | ForEach-Object { $_.ProcessId }) -join ', '
        } elseif (@($activeRunCheck.Pids).Count -gt 0) {
            ($activeRunCheck.Pids) -join ', '
        } else {
            'elevated/SYSTEM'
        }
        return @{
            StatusCode = 409
            Payload    = [ordered]@{
                ok    = $false
                error = "An Undervolty run is already active (PID: $pidsStr)."
            }
        }
    }

    $pwshPath = Resolve-PwshExecutable
    $orchScript = Join-Path $PSScriptRoot 'Start-OverclockFinder.ps1'
    $argsList = Get-LaunchArgumentsList -OrchestratorScriptPath $orchScript -ProfileName $profile `
        -Fresh $fresh -UpgradeFromPrevious $upgradeFromPrev -IncludeCinebench $includeCb `
        -StartFromCurrentCo $startFromCo -UseSmartVfSeed $useSmartVfSeed

    # Clear any stale stop sentinel before starting a fresh/resumed run
    $staleStop = Join-Path $cfg.Paths.StateDir 'stop.requested'
    if (Test-Path -Path $staleStop) {
        Remove-Item -Path $staleStop -Force -ErrorAction SilentlyContinue
    }

    try {
        Start-Process -FilePath $pwshPath -Verb RunAs -ArgumentList ($argsList -join ' ') | Out-Null
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok             = $true
                profile        = $profile
                fresh          = $fresh
                useSmartVfSeed = $useSmartVfSeed
                message        = "Launched elevated $profile run! Approve the Windows UAC prompt if shown."
            }
        }
    }
    catch {
        return @{
            StatusCode = 500
            Payload    = [ordered]@{
                ok    = $false
                error = "Failed to launch elevated process (UAC may have been cancelled): $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-StopApi {
    # Always write graceful cross-elevation stop sentinel first so elevated & NT AUTHORITY\SYSTEM runs
    # cleanly abort the active stress worker, reset SMU CO to 0, mark PAUSED, and disable auto-resume!
    $stopPath = Join-Path $cfg.Paths.StateDir 'stop.requested'
    $sentinelPayload = [ordered]@{
        requestedUtc = [DateTime]::UtcNow.ToString('O')
        source       = 'WebControlCenter'
    }
    Save-JsonAtomic -Path $stopPath -Data $sentinelPayload

    $active = @(Get-ActiveOrchestratorProcesses)
    $stateRunning = $false
    if (Test-Path -Path $cfg.Paths.StateFile) {
        try {
            $stRaw = Read-TextShared -Path $cfg.Paths.StateFile
            $stObj = $stRaw | ConvertFrom-Json
            if ([string](Get-Prop $stObj 'status' '') -eq 'RUNNING') { $stateRunning = $true }
        } catch {}
    }

    $pids = @($active | ForEach-Object { [int]$_.ProcessId })
    if ($active.Count -gt 0 -or $stateRunning) {
        $pidSuffix = if ($pids.Count -gt 0) { " (PID: $($pids -join ', '))" } else { ' (elevated/SYSTEM run)' }
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok            = $true
                stopRequested = $true
                sentinelPath  = $stopPath
                pids          = $pids
                message       = "Pause signal written to state\stop.requested for active run$pidSuffix. Undervolty will finish halting the active workload, reset SMU CO to 0, save all progress as PAUSED (resumable anytime), and disable auto-resume within a few seconds."
            }
        }
    }

    return @{
        StatusCode = 200
        Payload    = [ordered]@{
            ok            = $true
            stopRequested = $true
            sentinelPath  = $stopPath
            pids          = @()
            message       = 'Pause signal written (state\stop.requested). No active local run detected; if a background SYSTEM run is active it will pause safely with progress preserved.'
        }
    }
}

function Invoke-TelemetryPreviewApi {
    if (-not (Test-Path -Path $cfg.Paths.StateFile)) {
        return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; hasState = $false; payload = $null; endpointUrl = $cfg.Telemetry.endpointUrl } }
    }
    $raw = Read-TextShared -Path $cfg.Paths.StateFile
    $st = $raw | ConvertFrom-Json -AsHashtable
    $payload = Build-AnonymousTelemetryPayload -Config $cfg -State $st
    return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; hasState = $true; payload = $payload; endpointUrl = $cfg.Telemetry.endpointUrl } }
}

function Invoke-TelemetryConsentApi {
    param([Parameter(Mandatory)][string]$BodyText)
    try { $req = $BodyText | ConvertFrom-Json -ErrorAction Stop }
    catch { return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid JSON request body.' } } }
    $optInVal = [bool](Get-Prop $req 'optedIn' $false)
    $res = Set-TelemetryConsent -Config $cfg -OptedIn $optInVal -Source 'WebControlCenter'
    $msg = if ($optInVal) { 'Opted in to 100% anonymous AM5 community stats & Silicon Lottery Ranking.' } else { 'Opted out. Undervolty will not transmit any telemetry.' }
    return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; optedIn = $res.OptedIn; decidedUtc = $res.DecidedUtc; message = $msg } }
}

function Invoke-TelemetrySubmitApi {
    param([string]$BodyText = '')
    $req = $null
    if (-not [string]::IsNullOrWhiteSpace($BodyText)) {
        try { $req = $BodyText | ConvertFrom-Json -ErrorAction Stop } catch {}
    }
    if ($null -ne $req -and [bool](Get-Prop $req 'optIn' $false)) {
        Set-TelemetryConsent -Config $cfg -OptedIn $true -Source 'WebControlCenter' | Out-Null
    }
    $consent = Get-TelemetryConsent -Config $cfg
    if (-not $consent.OptedIn) {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Opt-in consent is required before submitting anonymous telemetry.' } }
    }
    if (-not (Test-Path -Path $cfg.Paths.StateFile)) {
        return @{ StatusCode = 404; Payload = [ordered]@{ ok = $false; error = 'No completed tuning run state found yet.' } }
    }
    $raw = Read-TextShared -Path $cfg.Paths.StateFile
    $st = $raw | ConvertFrom-Json -AsHashtable
    if ([string](Get-Prop $st 'status' '') -ne 'COMPLETED') {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Complete a tuning run before submitting to the Silicon Lottery leaderboard.' } }
    }
    $dryRun = ($null -ne $req -and [bool](Get-Prop $req 'dryRun' $false))
    $res = Send-UndervoltyTelemetry -Config $cfg -State $st -DryRun:$dryRun
    if ($res.Ok) {
        if (-not $dryRun) {
            try { Export-FinalArtifacts -Config $cfg -State $st | Out-Null } catch {}
        }
        $slResp = $res.SiliconLottery
        $slIsEclk = [bool](Get-Prop $slResp 'isEclkOverclock' $false)
        $slMsg = if ($slIsEclk) {
            $vfT = [string](Get-Prop $slResp 'vfTier' '')
            $vfSuffix = if (-not [string]::IsNullOrWhiteSpace($vfT)) { " — $vfT (Top $($slResp['topPercent'])% V/F)" } else { '' }
            "eCLK Overclock recorded: $($slResp['tier'])$vfSuffix!"
        } else {
            "Silicon Lottery Rank unlocked: $($slResp['tier']) — Top $($slResp['topPercent'])%!"
        }
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok             = $true
                siliconLottery = $slResp
                message        = $slMsg
            }
        }
    }
    return @{ StatusCode = 502; Payload = [ordered]@{ ok = $false; error = "Telemetry submission did not succeed: $($res.Reason)" } }
}

function Invoke-BootProfileApi {
    param([Parameter(Mandatory)][string]$BodyText)
    try { $req = $BodyText | ConvertFrom-Json -ErrorAction Stop }
    catch { return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid JSON request body.' } } }

    $action = ([string](Get-Prop $req 'action' '')).Trim().ToLowerInvariant()
    if ($action -notin @('install', 'uninstall')) {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid action '$action'. Allowed values: install, uninstall." } }
    }

    $applyPath = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
    if ($action -eq 'install') {
        $stNow = Read-JsonShared -Path $cfg.Paths.StateFile
        $stStatusNow = if ($null -ne $stNow) { [string](Get-Prop $stNow 'status' '') } else { '' }
        if ($stStatusNow -ne 'COMPLETED') {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Cannot enable Boot Auto-Apply while state status is '$(if ($stStatusNow) { $stStatusNow } else { 'MISSING' })' (must be COMPLETED). Finish a tuning run or activate a verified saved profile first." } }
        }
        if (-not (Test-Path -Path $applyPath)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'No completed reports\Apply-FinalOverclock.ps1 script found yet. Finish a tuning run first.' } }
        }
    }

    $bootScript = Join-Path $PSScriptRoot 'Install-BootOverclock.ps1'
    if (-not (Test-Path -Path $bootScript)) {
        return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Install-BootOverclock.ps1 not found.' } }
    }

    $pwshPath = Resolve-PwshExecutable
    $currentSid = try { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { '' }
    $argParts = [System.Collections.Generic.List[string]]::new()
    $argParts.Add('-NoProfile')
    $argParts.Add('-ExecutionPolicy')
    $argParts.Add('Bypass')
    $argParts.Add('-File')
    $argParts.Add("`"$bootScript`"")
    if ($action -eq 'install') {
        $argParts.Add('-Install')
        if (-not [string]::IsNullOrWhiteSpace($currentSid)) {
            $argParts.Add('-OwnerUserSid')
            $argParts.Add($currentSid)
        }
        if ([bool](Get-Prop $req 'registerTrayStartup' $false)) { $argParts.Add('-RegisterTrayStartup') }
        if ([bool](Get-Prop $req 'applyImmediately' $false)) { $argParts.Add('-ApplyImmediately') }
    }
    else {
        $argParts.Add('-Uninstall')
        if ([bool](Get-Prop $req 'keepLiveSmu' $false)) { $argParts.Add('-KeepLiveSmu') }
        if ([bool](Get-Prop $req 'removeTrayStartup' $false)) { $argParts.Add('-RemoveTrayStartup') }
    }

    try {
        $isAdm = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
        $proc = if ($isAdm) {
            Start-Process -FilePath $pwshPath -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
        } else {
            Start-Process -FilePath $pwshPath -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
        }
        $procExit = if ($null -ne $proc) { [int]$proc.ExitCode } else { 1 }
        Clear-BootAutoApplyStatusCache
        $afterSt = Get-CachedBootAutoApplyStatus -LiveIdentity (Get-LiveProcessorIdentity)

        $okRes = if ($action -eq 'install') {
            ($procExit -eq 0 -and ($afterSt.installed -or $afterSt.isActive))
        } else {
            ($procExit -eq 0 -and (-not $afterSt.installed))
        }
        $msg = if ($action -eq 'install') {
            if ($okRes) { "Boot Auto-Apply ENABLED ($($afterSt.statusLabel))! Your verified per-core CO & thermal cap will apply silently on Windows startup with post-crash & 3m anti-bootloop protection." }
            else { "Elevated setup exited (code $procExit) without activating Undervolty-ApplyBootProfile ($($afterSt.detail))." }
        } else {
            if ($okRes) { 'Boot Auto-Apply DISABLED & removed cleanly (live SMU CO reset to stock 0).' }
            else { "Removal exited (code $procExit); task status is $($afterSt.statusLabel)." }
        }
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok                   = $okRes
                bootAutoApplyEnabled = [bool]$afterSt.isActive
                bootAutoApplyStatus  = $afterSt
                message              = $msg
            }
        }
    }
    catch {
        return @{
            StatusCode = 500
            Payload    = [ordered]@{
                ok    = $false
                error = "Failed to run Install-BootOverclock.ps1 (UAC may have been cancelled): $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-SafetyDialApi {
    param([Parameter(Mandatory)][string]$BodyText)
    try { $req = $BodyText | ConvertFrom-Json -ErrorAction Stop }
    catch { return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid JSON request body.' } } }

    $action = ([string](Get-Prop $req 'action' 'set')).Trim().ToLowerInvariant()
    if ($action -notin @('set', 'pause-stock', 'dismiss-crash')) {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid safety-dial action '$action'. Allowed: set, pause-stock, dismiss-crash." } }
    }

    $bootScript = Join-Path $PSScriptRoot 'Install-BootOverclock.ps1'
    if (-not (Test-Path -Path $bootScript)) {
        return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Install-BootOverclock.ps1 not found.' } }
    }

    $noLive = [bool](Get-Prop $req 'noLiveApply' $false)
    $reArm = [bool](Get-Prop $req 'reArmBoot' $true)

    if ($action -eq 'set') {
        $rawAdd = Get-Prop $req 'userSafetyAddCo' $null
        if ($null -eq $rawAdd) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'userSafetyAddCo (integer 0..15) is required.' } }
        }
        $addVal = 0
        if (-not [int]::TryParse([string]$rawAdd, [ref]$addVal) -or $addVal -lt 0 -or $addVal -gt 15) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "userSafetyAddCo must be an integer between 0 and 15 (got '$rawAdd')." } }
        }
        $coreAdjMap = ([string](Get-Prop $req 'coreAdjustMap' '')).Trim()
        if (-not [string]::IsNullOrWhiteSpace($coreAdjMap) -and $coreAdjMap -notmatch '^\d+:-?\d+(,\d+:-?\d+)*$') {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid coreAdjustMap format '$coreAdjMap'. Expected e.g. '3:2' or '0:1,3:2'." } }
        }
        $dialStNow = Read-JsonShared -Path $cfg.Paths.StateFile
        $dialStatusNow = if ($null -ne $dialStNow) { [string](Get-Prop $dialStNow 'status' '') } else { '' }
        if ($dialStatusNow -ne 'COMPLETED') {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Cannot apply Safety Margin Dial while state status is '$(if ($dialStatusNow) { $dialStatusNow } else { 'MISSING' })' (must be COMPLETED)." } }
        }
        $resetPerCore = [bool](Get-Prop $req 'resetPerCoreAdjustments' $false)

        if ($noLive) {
            try {
                $dialRes = Set-SafetyMarginDial -Config $cfg -UserSafetyAddCo $addVal -CoreAdjustMap $coreAdjMap -ResetPerCoreAdjustments:$resetPerCore
                Export-FinalArtifacts -Config $cfg -State $dialRes.State | Out-Null
                [void](Set-PostCrashAlertAcknowledged -StateDirPath $cfg.Paths.StateDir)
                $guardFile = Join-Path $cfg.Paths.StateDir 'boot_apply_guard.json'
                if (Test-Path -Path $guardFile) { Remove-Item -Path $guardFile -Force -ErrorAction SilentlyContinue }
                return @{
                    StatusCode = 200
                    Payload    = [ordered]@{
                        ok              = $true
                        userSafetyAddCo = $addVal
                        coMap           = $dialRes.CoMap
                        appliedLive     = $false
                        message         = "Safety Margin Dial updated to +$addVal (CO Map: $($dialRes.CoMap))."
                    }
                }
            }
            catch {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = $_.Exception.Message } }
            }
        }

        $argParts = [System.Collections.Generic.List[string]]::new()
        $argParts.Add('-NoProfile'); $argParts.Add('-ExecutionPolicy'); $argParts.Add('Bypass')
        $argParts.Add('-File'); $argParts.Add("`"$bootScript`"")
        $argParts.Add('-SetSafetyMargin'); $argParts.Add("$addVal")
        if (-not [string]::IsNullOrWhiteSpace($coreAdjMap)) { $argParts.Add('-CoreAdjustMap'); $argParts.Add("`"$coreAdjMap`"") }
        if ($resetPerCore) { $argParts.Add('-ResetPerCoreAdjustments') }
        if ($reArm) { $argParts.Add('-ReArmBoot') }

        try {
            $pwshPath = Resolve-PwshExecutable
            $isAdm = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            $proc = if ($isAdm) {
                Start-Process -FilePath $pwshPath -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
            } else {
                Start-Process -FilePath $pwshPath -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
            }
            if ($null -eq $proc -or $proc.ExitCode -ne 0) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Safety Margin Dial update failed (exit $(if ($proc) { $proc.ExitCode } else { 'unknown' }))." } }
            }
            return @{
                StatusCode = 200
                Payload    = [ordered]@{
                    ok              = $true
                    userSafetyAddCo = $addVal
                    appliedLive     = $true
                    message         = "Safety Margin Dial set to +$addVal and applied live to Ryzen SMU!"
                }
            }
        }
        catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevated Safety Dial update cancelled or failed: $($_.Exception.Message)" } }
        }
    }

    if ($action -eq 'pause-stock') {
        $argStr = "-NoProfile -ExecutionPolicy Bypass -File `"$bootScript`" -PauseAtStockNow"
        try {
            $pwshPath = Resolve-PwshExecutable
            $isAdm = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            $proc = if ($isAdm) {
                Start-Process -FilePath $pwshPath -Wait -PassThru -WindowStyle Hidden -ArgumentList $argStr
            } else {
                Start-Process -FilePath $pwshPath -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList $argStr
            }
            if ($null -eq $proc -or $proc.ExitCode -ne 0) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Failed to pause at stock CO=0.' } }
            }
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = 'Live SMU Curve Optimizer reset to stock CO=0 (your saved tune is safely preserved).' } }
        }
        catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Pause at stock cancelled or failed: $($_.Exception.Message)" } }
        }
    }

    # action == 'dismiss-crash'
    $reApply = [bool](Get-Prop $req 'reApplyAfterDismiss' $false)
    if (-not $reApply -and (-not $reArm -or $noLive)) {
        [void](Set-PostCrashAlertAcknowledged -StateDirPath $cfg.Paths.StateDir)
        $guardFile = Join-Path $cfg.Paths.StateDir 'boot_apply_guard.json'
        if (Test-Path -Path $guardFile) { Remove-Item -Path $guardFile -Force -ErrorAction SilentlyContinue }
        return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = 'Post-crash alert dismissed and safety hold cleared.' } }
    }
    $argParts = [System.Collections.Generic.List[string]]::new()
    $argParts.Add('-NoProfile'); $argParts.Add('-ExecutionPolicy'); $argParts.Add('Bypass')
    $argParts.Add('-File'); $argParts.Add("`"$bootScript`"")
    $argParts.Add('-DismissCrashAlert')
    if ($reArm) { $argParts.Add('-ReArmBoot') }
    if ($reApply) { $argParts.Add('-ReApplyAfterDismiss') }
    try {
        $pwshPath = Resolve-PwshExecutable
        $isAdm = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $proc = if ($isAdm) {
            Start-Process -FilePath $pwshPath -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
        } else {
            Start-Process -FilePath $pwshPath -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList ($argParts -join ' ')
        }
        if ($null -eq $proc -or $proc.ExitCode -ne 0) {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Failed to dismiss crash alert.' } }
        }
        return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = $(if ($reApply) { 'Crash alert cleared and previous CO profile re-applied live!' } else { 'Post-crash alert dismissed and safety hold cleared.' }) } }
    }
    catch {
        return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Dismiss action cancelled or failed: $($_.Exception.Message)" } }
    }
}

function Get-CachedGpuCapabilities {
    param([switch]$ForceRefresh)
    $now = [DateTime]::UtcNow
    if (-not $ForceRefresh -and $null -ne $script:GpuCapsCache -and ($now - $script:GpuCapsCacheUtc).TotalSeconds -lt 2.0) {
        return $script:GpuCapsCache
    }
    if (Get-Command Get-GpuCapabilities -ErrorAction SilentlyContinue) {
        try {
            $script:GpuCapsCache = Get-GpuCapabilities
            $script:GpuCapsCacheUtc = $now
            return $script:GpuCapsCache
        } catch {}
    }
    return [ordered]@{ ok = $false; detected = $false; vfUndervoltSupported = $false; gpuName = ''; error = 'GPU probe unavailable' }
}

function Get-SafeGpuBaseFileName {
    param(
        [string]$RawPath = '',
        [switch]$RequireLeafOnly
    )
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return '' }
    $trimmed = $RawPath.Trim()
    if ($trimmed -match '[\x00-\x1F]') { return '' }
    if ($RequireLeafOnly) {
        if ($trimmed -match '[\\/:*?"<>|]' -or $trimmed -eq '.' -or $trimmed -eq '..' -or $trimmed -match '\.\.') { return '' }
        return $trimmed
    }
    if ($trimmed.EndsWith('\') -or $trimmed.EndsWith('/') -or $trimmed -match '^[A-Za-z]:$') { return '' }
    try {
        $leaf = [System.IO.Path]::GetFileName($trimmed)
    } catch {
        return ''
    }
    if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -match '[\\/:*?"<>|\x00-\x1F]' -or $leaf -eq '.' -or $leaf -eq '..') {
        return ''
    }
    return $leaf
}

function ConvertTo-SanitizedGpuApiText {
    param([string]$Text = '')
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    $clean = $Text
    # 1. Quoted local paths (handles arbitrary spaces inside single or double quotes)
    $clean = $clean -replace "'(?:file://|(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|/(?!/))|\\\\|/(?:Users|home|tmp|var|mnt|root|etc|opt|private|Volumes)/)[^'\r\n]*'", "'[path]'"
    $clean = $clean -replace '"(?:file://|(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|/(?!/))|\\\\|/(?:Users|home|tmp|var|mnt|root|etc|opt|private|Volumes)/)[^"\r\n]*"', '"[path]"'
    # 2. Unquoted file:// URIs
    $clean = $clean -replace 'file://(?:[^\s"''<>|)\]},;.]|\.(?=[A-Za-z0-9_]))+', '[path]'

    $bsDirs = '(?:[^\s"''<>|,;:\\/]+(?: [^\s"''<>|,;:\\/]+){0,3}\\(?!\\))*'
    $fsDirsNoSpace = '(?:[^\s"''<>|,;:\\/]+/(?!/))*'
    $leafSpacedFile = '[^\s"''<>|()\[\]{},;:\\/.]+(?: [^\s"''<>|()\[\]{},;:\\/.]+){1,3}(?:\.[A-Za-z0-9_]+)*\.[A-Za-z][A-Za-z0-9]{0,7}'
    $leafToken = '(?:[^\s"''<>|)\]},;.]|\.(?=[A-Za-z0-9_]))*'
    $leafAny = "(?:$leafSpacedFile|$leafToken)"

    # 3. Unquoted Win32 device/extended paths (\\?\..., \\.\...) and UNC paths (\\server\share\...)
    $clean = $clean -replace ("\\\\(?:[?.]\\(?:[A-Za-z]:\\)?)?" + $bsDirs + $leafAny), '[path]'
    # 4. Unquoted Windows drive-letter backslash paths (including spaced dirs/files & bare C:\)
    $clean = $clean -replace ("(?<![A-Za-z0-9_])[A-Za-z]:\\(?!\\)" + $bsDirs + $leafAny), '[path]'
    # 5. Unquoted Windows drive-letter forward-slash paths (excluding https:// etc.; avoids eating prose like Phase 1/4)
    $clean = $clean -replace ("(?<![A-Za-z0-9_])[A-Za-z]:/(?!/)" + $fsDirsNoSpace + $leafToken), '[path]'
    # 6. Unquoted POSIX local root paths (preserving URL paths via negative lookbehind)
    $clean = $clean -replace ("(?<![A-Za-z0-9_:/])/(?:Users|home|tmp|var|mnt|root|etc|opt|private|Volumes)/" + $fsDirsNoSpace + $leafToken), '[path]'
    return $clean
}

function Copy-GpuSanitizedApiValue {
    param(
        $Value,
        [int]$Depth = 0
    )
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return (ConvertTo-SanitizedGpuApiText -Text $Value) }
    if ($Value -is [ValueType]) { return $Value }
    if ($Depth -ge 12) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        return (Copy-GpuSanitizedApiObject -Source $Value -Depth ($Depth + 1))
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) {
            $items.Add((Copy-GpuSanitizedApiValue -Value $item -Depth ($Depth + 1)))
        }
        return ,($items.ToArray())
    }
    if ($Value -is [PSCustomObject]) {
        return (Copy-GpuSanitizedApiObject -Source $Value -Depth ($Depth + 1))
    }
    return $Value
}

function Copy-GpuSanitizedApiObject {
    param(
        $Source,
        [switch]$KeepFileName,
        [int]$Depth = 0
    )
    if ($null -eq $Source) { return $null }
    if ($Depth -ge 12) { return [ordered]@{} }
    $out = [ordered]@{}
    $rawFilePath = ''
    $rawFileName = ''

    $entries = [System.Collections.Generic.List[object]]::new()
    if ($Source -is [System.Collections.IDictionary]) {
        foreach ($k in $Source.Keys) {
            $entries.Add([PSCustomObject]@{ Key = [string]$k; Value = $Source[$k] })
        }
    } else {
        foreach ($p in $Source.PSObject.Properties) {
            $entries.Add([PSCustomObject]@{ Key = [string]$p.Name; Value = $p.Value })
        }
    }

    foreach ($e in $entries) {
        $k = $e.Key
        $v = $e.Value
        if ($k -imatch '(?:^|_)path$' -or $k -imatch 'Path$' -or $k -imatch '(?:^|_)dir$' -or $k -imatch 'Dir$' -or $k -imatch 'Directory$') {
            if ($KeepFileName -and $k -ieq 'filePath' -and $null -ne $v) {
                $rawFilePath = [string]$v
            }
            continue
        }
        if ($k -ieq 'fileName') {
            if ($KeepFileName -and $null -ne $v) {
                $rawFileName = [string]$v
            }
            continue
        }
        $out[$k] = Copy-GpuSanitizedApiValue -Value $v -Depth ($Depth + 1)
    }

    if ($KeepFileName) {
        $leaf = ''
        if (-not [string]::IsNullOrWhiteSpace($rawFilePath)) {
            # Authoritative disk filePath always takes precedence over any untrusted fileName key in JSON
            $leaf = Get-SafeGpuBaseFileName -RawPath $rawFilePath
        } elseif (-not [string]::IsNullOrWhiteSpace($rawFileName)) {
            # Untrusted JSON fileName is only accepted if already a clean basename (no separators or traversal)
            $leaf = Get-SafeGpuBaseFileName -RawPath $rawFileName -RequireLeafOnly
        }
        if (-not [string]::IsNullOrWhiteSpace($leaf)) {
            $out['fileName'] = $leaf
        }
    }
    return $out
}

function Get-GpuStatusApiPayload {
    param([bool]$IsLoopback = $true)
    $capsRaw = Get-CachedGpuCapabilities
    $discRaw = if (Get-Command Get-GpuDiscoveryState -ErrorAction SilentlyContinue) { Get-GpuDiscoveryState -Config $cfg } else { [ordered]@{ status = 'IDLE'; phaseIndex = 0; totalPhases = 5; percentComplete = 0; steps = @() } }
    $bootRaw = if (Get-Command Get-GpuBootAutoApplyStatus -ErrorAction SilentlyContinue) { Get-GpuBootAutoApplyStatus -Config $cfg } else { [ordered]@{ exists = $false; enabled = $false; status = 'NOT_INSTALLED' } }
    $profsRaw = if (Get-Command Get-SavedGpuProfiles -ErrorAction SilentlyContinue) { @(Get-SavedGpuProfiles -Config $cfg) } else { @() }
    $smartRaw = if (Get-Command Get-GpuSmartSwitcherState -ErrorAction SilentlyContinue) { Get-GpuSmartSwitcherState -Config $cfg } else { [ordered]@{ enabled = $false; daemonAlive = $false; status = 'DISABLED'; appRules = @(); recentEvents = @() } }

    $caps = Copy-GpuSanitizedApiObject -Source $capsRaw
    $disc = Copy-GpuSanitizedApiObject -Source $discRaw
    $boot = Copy-GpuSanitizedApiObject -Source $bootRaw
    $smart = Copy-GpuSanitizedApiObject -Source $smartRaw
    $profs = [System.Collections.Generic.List[object]]::new()
    foreach ($pr in $profsRaw) {
        if ($null -ne $pr) { $profs.Add((Copy-GpuSanitizedApiObject -Source $pr -KeepFileName)) }
    }

    return [ordered]@{
        ok            = $true
        canMutate     = $IsLoopback
        capabilities  = $caps
        discovery     = $disc
        bootStartup   = $boot
        smartSwitcher = $smart
        profiles      = $profs.ToArray()
        timestampUtc  = [DateTime]::UtcNow.ToString('O')
    }
}

function Invoke-GpuActionApi {
    param(
        [Parameter(Mandatory)][string]$Action,
        [string]$BodyText = ''
    )
    $body = @{}
    if (-not [string]::IsNullOrWhiteSpace($BodyText)) {
        try {
            $parsed = $BodyText | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($parsed -is [System.Collections.IDictionary]) { $body = $parsed }
        } catch {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid JSON body.' } }
        }
    }

    if ($Action -eq 'stop') {
        $stDir = [string]$cfg.Paths.StateDir
        if (-not (Test-Path -Path $stDir)) { New-Item -ItemType Directory -Force -Path $stDir | Out-Null }
        $flagPath = Join-Path $stDir 'gpu_stop.flag'
        [System.IO.File]::WriteAllText($flagPath, [DateTime]::UtcNow.ToString('O'), [System.Text.UTF8Encoding]::new($false))
        return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = 'GPU stop signal sent — resetting GPU to stock cleanly.' } }
    }

    if ($Action -eq 'smart') {
        $subAct = [string]($body['action'] ?? '')
        $stDir = ([string]$cfg.Paths.StateDir).TrimEnd('\', '/')
        $prDir = ([string]$cfg.Paths.ProfilesDir).TrimEnd('\', '/')
        if ($subAct -eq 'saveConfig') {
            $quietId = ([string]($body['quietProfileId'] ?? '')).Trim()
            $sweetId = ([string]($body['sweetSpotProfileId'] ?? '')).Trim()
            $maxId = ([string]($body['maxFpsProfileId'] ?? '')).Trim()
            foreach ($pidVal in @($quietId, $sweetId, $maxId)) {
                if ($pidVal.Length -gt 96 -or ($pidVal.Length -gt 0 -and $pidVal -notmatch '^[A-Za-z0-9._\-]+$') -or $pidVal -match '\.\.') {
                    return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid profile ID in Smart Auto-Pilot tier mapping.' } }
                }
            }
            $allowedTiers = @('Quiet', 'SweetSpot', 'MaxFps', 'Stock')
            $cleanRules = [System.Collections.Generic.List[object]]::new()
            $seenExes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            if ($null -ne $body['appRules']) {
                if (-not ($body['appRules'] -is [System.Collections.IEnumerable]) -or ($body['appRules'] -is [string])) {
                    return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'appRules must be a JSON array.' } }
                }
                foreach ($rule in $body['appRules']) {
                    if (-not ($rule -is [System.Collections.IDictionary])) {
                        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Each appRule must be an object with exeName and targetTier.' } }
                    }
                    $exeRaw = ([string]($rule['exeName'] ?? '')).Trim()
                    if ([string]::IsNullOrWhiteSpace($exeRaw) -or
                        $exeRaw -match '[\\/:]' -or
                        $exeRaw -match '\.\.' -or
                        $exeRaw -notmatch '^[A-Za-z0-9._\- ()]{1,80}\.exe$') {
                        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Invalid exeName: use a clean leaf filename ending in .exe (e.g. cs2.exe), with no folder paths.' } }
                    }
                    $tierRaw = ([string]($rule['targetTier'] ?? 'SweetSpot')).Trim()
                    if ($allowedTiers -notcontains $tierRaw) {
                        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid targetTier '$tierRaw'. Allowed: Quiet, SweetSpot, MaxFps, Stock." } }
                    }
                    if ($cleanRules.Count -lt 48 -and $seenExes.Add($exeRaw)) {
                        $cleanRules.Add([ordered]@{ exeName = $exeRaw; targetTier = $tierRaw })
                    }
                }
            }

            $cfgPath = Join-Path $stDir 'gpu_smart_switcher_config.json'
            $existing = if (Get-Command Read-GpuJsonShared -ErrorAction SilentlyContinue) { Read-GpuJsonShared -Path $cfgPath } else { $null }
            $exOk = ($null -ne $existing -and ($existing -is [System.Collections.IDictionary]))
            $newDoc = [ordered]@{
                schemaVersion        = 1
                enabled              = if ($exOk -and $null -ne $existing['enabled']) { [bool]$existing['enabled'] } else { $false }
                taskInstalled        = if ($exOk -and $null -ne $existing['taskInstalled']) { [bool]$existing['taskInstalled'] } else { $false }
                pollIntervalMs       = if ($exOk -and $null -ne $existing['pollIntervalMs']) { [int]$existing['pollIntervalMs'] } else { 2000 }
                quietProfileId       = $quietId
                sweetSpotProfileId   = $sweetId
                maxFpsProfileId      = $maxId
                upshiftHoldSeconds   = if ($exOk -and $null -ne $existing['upshiftHoldSeconds']) { [int]$existing['upshiftHoldSeconds'] } else { 8 }
                downshiftHoldSeconds = if ($exOk -and $null -ne $existing['downshiftHoldSeconds']) { [int]$existing['downshiftHoldSeconds'] } else { 40 }
                appRules             = $cleanRules.ToArray()
            }
            Save-GpuJsonAtomic -Path $cfgPath -Data $newDoc
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = 'Smart Auto-Pilot tier mappings & app rules saved (zero UAC).' } }
        }

        if ($subAct -eq 'toggle') {
            $exePath = if (Get-Command Resolve-UndervoltyGpuExePath -ErrorAction SilentlyContinue) { Resolve-UndervoltyGpuExePath -RepoRoot $cfg.RepoRoot } else { '' }
            if ([string]::IsNullOrWhiteSpace($exePath) -or (-not (Test-Path -Path $exePath))) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Undervolty.exe binary not found. Run scripts/Build-UndervoltyApp.ps1 first.' } }
            }
            $enable = [bool]($body['enable'] ?? $false)
            $argStr = if ($enable) {
                "--gpu-smart-enable --state-dir `"$stDir`" --profiles-dir `"$prDir`""
            } else {
                "--gpu-smart-disable --state-dir `"$stDir`""
            }
            try {
                $p = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $cfg.RepoRoot -Verb RunAs -WindowStyle Hidden -Wait -PassThru
                if ($null -eq $p -or $p.ExitCode -ne 0) {
                    return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "GPU Smart Auto-Pilot toggle failed (exit $($p.ExitCode))." } }
                }
                return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; enabled = $enable; message = $(if ($enable) { 'GPU Smart Auto-Pilot enabled (silent daemon + AtLogOn task).' } else { 'GPU Smart Auto-Pilot disabled.' }) } }
            } catch {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevation cancelled or toggle failed: $($_.Exception.Message)" } }
            }
        }

        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid smart action '$subAct'. Allowed: toggle, saveConfig." } }
    }

    if ($Action -eq 'save') {
        $caps = Get-CachedGpuCapabilities -ForceRefresh
        if ([bool]($body['stockZero'] ?? $false)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Select a tuned margin (+0 / -15 / -30) before saving a .uvgpu.json profile.' } }
        }
        $coreOff = [int]($body['coreClockOffsetMhz'] ?? 0)
        $memOff = [int]($body['memClockOffsetMhz'] ?? 0)
        $capRaw = $body['maxLockedClockMhz']
        $capVal = if ($null -ne $capRaw -and [int]$capRaw -gt 0) { [int]$capRaw } else { $null }
        $pwrRaw = $body['powerLimitWatts']
        $pwrVal = if ($null -ne $pwrRaw -and [double]$pwrRaw -gt 0) { [double]$pwrRaw } else { $null }
        $goal = [string]($body['goalPreset'] ?? 'SweetSpot')
        if (-not ($script:AllowedGpuGoals -contains $goal)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid GPU goal '$goal'. Allowed: SweetSpot, Quiet, MaxFps." } }
        }
        if ($coreOff -lt -1000 -or $coreOff -gt 1000) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'coreClockOffsetMhz out of range [-1000..1000].' } }
        }
        if ($memOff -lt -2000 -or $memOff -gt 6000) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'memClockOffsetMhz out of range [-2000..6000].' } }
        }
        if ($null -ne $capVal -and ($capVal -lt 300 -or $capVal -gt 4500)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'maxLockedClockMhz must be 0 (unlocked) or [300..4500].' } }
        }
        if ($null -ne $pwrVal -and ($pwrVal -lt 50 -or $pwrVal -gt 1000)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'powerLimitWatts out of range [50..1000].' } }
        }
        $defPwrW = if ($null -ne $caps) { $caps.powerLimitDefaultW } else { $null }
        $isStockNoOp = ($coreOff -eq 0 -and $memOff -eq 0 -and $null -eq $capVal -and ($null -eq $pwrVal -or ($null -ne $defPwrW -and [double]$defPwrW -gt 0 -and [Math]::Abs($pwrVal - [double]$defPwrW) -lt 1.0)))
        if ($isStockNoOp) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Refusing to save a stock 0 MHz / unlocked / default-power profile. Select a tuned margin or non-default setting first.' } }
        }
        $safetyCore = [int]($body['safetyMarginCoreMhz'] ?? -15)
        if ($safetyCore -lt -60 -or $safetyCore -gt 0) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'safetyMarginCoreMhz must be in [-60..0].' } }
        }
        $safetyMem = if ($safetyCore -eq 0) { 0 } elseif ($safetyCore -le -30) { -500 } else { -250 }
        $shortGpu = (([string]$caps.gpuName) -replace '^NVIDIA GeForce\s+', '' -replace '^NVIDIA\s+', '').Trim()
        if ([string]::IsNullOrWhiteSpace($shortGpu)) { $shortGpu = 'GPU' }
        $profName = if (-not [string]::IsNullOrWhiteSpace([string]$body['name'])) { [string]$body['name'] } else { "$shortGpu $goal ($coreOff MHz)" }
        $disc = Get-GpuDiscoveryState -Config $cfg
        $exp = Export-GpuProfile -Name $profName -CoreClockOffsetMhz $coreOff -MaxLockedClockMhz $capVal -MemClockOffsetMhz $memOff -PowerLimitWatts $pwrVal -GoalPreset $goal -SafetyMarginCoreMhz $safetyCore -SafetyMarginMemMhz $safetyMem -Capabilities $caps -Baseline $disc['baseline'] -Tuned $disc['tuned'] -Config $cfg -Notes 'Saved from Undervolty Web Control Center'
        $savedLeaf = Get-SafeGpuBaseFileName -RawPath ([string]$exp.Path)
        return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; id = $exp.Id; fileName = $savedLeaf; message = "Saved $($exp.Id).uvgpu.json" } }
    }

    $exePath = if (Get-Command Resolve-UndervoltyGpuExePath -ErrorAction SilentlyContinue) { Resolve-UndervoltyGpuExePath -RepoRoot $cfg.RepoRoot } else { '' }
    if ([string]::IsNullOrWhiteSpace($exePath) -or (-not (Test-Path -Path $exePath))) {
        return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Undervolty.exe binary not found. Run scripts/Build-UndervoltyApp.ps1 first.' } }
    }

    $stDir = ([string]$cfg.Paths.StateDir).TrimEnd('\', '/')
    $prDir = ([string]$cfg.Paths.ProfilesDir).TrimEnd('\', '/')
    $lgDir = ([string]$cfg.Paths.LogsDir).TrimEnd('\', '/')

    if ($Action -eq 'start') {
        $goal = [string]($body['goal'] ?? 'SweetSpot')
        $prof = [string]($body['profile'] ?? 'Standard')
        $safetyCore = [int]($body['safetyMarginCoreMhz'] ?? -15)
        if (-not ($script:AllowedGpuGoals -contains $goal)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid GPU goal '$goal'. Allowed: SweetSpot, Quiet, MaxFps." } }
        }
        if (-not ($script:AllowedGpuProfiles -contains $prof)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid GPU profile '$prof'. Allowed: Quick, Standard, Overnight." } }
        }
        if ($safetyCore -lt -60 -or $safetyCore -gt 0) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'safetyMarginCoreMhz must be in [-60..0].' } }
        }
        $safetyMem = if ($safetyCore -eq 0) { 0 } elseif ($safetyCore -le -30) { -500 } else { -250 }
        $argStr = "--gpu-finder --goal $goal --profile $prof --safety-core $safetyCore --safety-mem $safetyMem --state-dir `"$stDir`" --profiles-dir `"$prDir`" --logs-dir `"$lgDir`""
        try {
            Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $cfg.RepoRoot -Verb RunAs -WindowStyle Hidden | Out-Null
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = "Launched 5-Phase GPU Undervolt Finder ($goal / $prof)." } }
        } catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevation cancelled or launch failed: $($_.Exception.Message)" } }
        }
    }

    if ($Action -eq 'apply') {
        $coreOff = [int]($body['coreClockOffsetMhz'] ?? 0)
        $memOff = [int]($body['memClockOffsetMhz'] ?? 0)
        $capRaw = $body['maxLockedClockMhz']
        $capVal = if ($null -ne $capRaw -and [int]$capRaw -gt 0) { [int]$capRaw } else { 0 }
        $pwrRaw = $body['powerLimitWatts']
        $pwrVal = if ($null -ne $pwrRaw -and [double]$pwrRaw -gt 0) { [double]$pwrRaw } else { 0.0 }
        if ($coreOff -lt -1000 -or $coreOff -gt 1000) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'coreClockOffsetMhz out of range [-1000..1000].' } }
        }
        if ($memOff -lt -2000 -or $memOff -gt 6000) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'memClockOffsetMhz out of range [-2000..6000].' } }
        }
        if ($capVal -ne 0 -and ($capVal -lt 300 -or $capVal -gt 4500)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'maxLockedClockMhz must be 0 (unlocked) or [300..4500].' } }
        }
        if ($pwrVal -ne 0.0 -and ($pwrVal -lt 50.0 -or $pwrVal -gt 1000.0)) {
            return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'powerLimitWatts must be 0 (default) or [50..1000].' } }
        }
        $pwrFmt = $pwrVal.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
        $argStr = "--gpu-apply --core $coreOff --cap $capVal --mem $memOff --power $pwrFmt --state-dir `"$stDir`""
        try {
            $p = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $cfg.RepoRoot -Verb RunAs -WindowStyle Hidden -Wait -PassThru
            $script:GpuCapsCache = $null
            if ($null -eq $p -or $p.ExitCode -ne 0) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "GPU apply failed (exit $($p.ExitCode))." } }
            }
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = "Applied GPU V/F curve (Core $coreOff MHz, Cap $capVal, Mem $memOff MHz)." } }
        } catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevation cancelled or apply failed: $($_.Exception.Message)" } }
        }
    }

    if ($Action -eq 'reset') {
        $argStr = "--gpu-reset --state-dir `"$stDir`""
        try {
            $p = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $cfg.RepoRoot -Verb RunAs -WindowStyle Hidden -Wait -PassThru
            $script:GpuCapsCache = $null
            if ($null -eq $p -or $p.ExitCode -ne 0) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "GPU reset failed (exit $($p.ExitCode))." } }
            }
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; message = 'GPU reset to factory stock (0 / 0, unlocked clocks, default power).' } }
        } catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevation cancelled or reset failed: $($_.Exception.Message)" } }
        }
    }

    if ($Action -eq 'startup') {
        $enable = [bool]($body['enable'] ?? $false)
        if ($enable) {
            if ([bool]($body['stockZero'] ?? $false)) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Select a tuned margin (+0 / -15 / -30) before enabling GPU Startup Auto-Apply.' } }
            }
            $coreOff = [int]($body['coreClockOffsetMhz'] ?? 0)
            $memOff = [int]($body['memClockOffsetMhz'] ?? 0)
            $capRaw = $body['maxLockedClockMhz']
            $capVal = if ($null -ne $capRaw -and [int]$capRaw -gt 0) { [int]$capRaw } else { 0 }
            $pwrRaw = $body['powerLimitWatts']
            $pwrVal = if ($null -ne $pwrRaw -and [double]$pwrRaw -gt 0) { [double]$pwrRaw } else { 0.0 }
            $goal = [string]($body['goalPreset'] ?? 'SweetSpot')
            if (-not ($script:AllowedGpuGoals -contains $goal)) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Invalid GPU goal '$goal'. Allowed: SweetSpot, Quiet, MaxFps." } }
            }
            if ($coreOff -lt -1000 -or $coreOff -gt 1000) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'coreClockOffsetMhz out of range [-1000..1000].' } }
            }
            if ($memOff -lt -2000 -or $memOff -gt 6000) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'memClockOffsetMhz out of range [-2000..6000].' } }
            }
            if ($capVal -ne 0 -and ($capVal -lt 300 -or $capVal -gt 4500)) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'maxLockedClockMhz must be 0 (unlocked) or [300..4500].' } }
            }
            if ($pwrVal -ne 0.0 -and ($pwrVal -lt 50.0 -or $pwrVal -gt 1000.0)) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'powerLimitWatts must be 0 (default) or [50..1000].' } }
            }
            $caps = Get-CachedGpuCapabilities
            $defPwrW = if ($null -ne $caps) { $caps.powerLimitDefaultW } else { $null }
            $isStockNoOp = ($coreOff -eq 0 -and $memOff -eq 0 -and $capVal -eq 0 -and ($pwrVal -le 0.0 -or ($null -ne $defPwrW -and [double]$defPwrW -gt 0 -and [Math]::Abs($pwrVal - [double]$defPwrW) -lt 1.0)))
            if ($isStockNoOp) {
                return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'Refusing to install a stock 0 MHz / unlocked / default-power GPU startup task. Select a tuned margin or non-default setting first.' } }
            }
            $disc = Get-GpuDiscoveryState -Config $cfg
            $rawProfName = if (-not [string]::IsNullOrWhiteSpace([string]$body['name'])) { [string]$body['name'] } elseif ($null -ne $disc['activeProfileName'] -and (-not [string]::IsNullOrWhiteSpace([string]$disc['activeProfileName']))) { [string]$disc['activeProfileName'] } else { $goal }
            $profName = ($rawProfName -replace '["\\\r\n]', '').Trim()
            if ($profName.Length -gt 96) { $profName = $profName.Substring(0, 96).Trim() }
            if ([string]::IsNullOrWhiteSpace($profName)) { $profName = $goal }
            $profPath = if ($null -ne $disc['activeProfilePath'] -and (-not [string]::IsNullOrWhiteSpace([string]$disc['activeProfilePath']))) { (([string]$disc['activeProfilePath']) -replace '["\r\n]', '').TrimEnd('\', '/') } else { '' }
            $pwrFmt = $pwrVal.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
            $argStr = "--gpu-startup-install --core $coreOff --cap $capVal --mem $memOff --power $pwrFmt --goal $goal --name `"$profName`" --profile-path `"$profPath`" --state-dir `"$stDir`""
        } else {
            $argStr = "--gpu-startup-uninstall --state-dir `"$stDir`""
        }
        try {
            $p = Start-Process -FilePath $exePath -ArgumentList $argStr -WorkingDirectory $cfg.RepoRoot -Verb RunAs -WindowStyle Hidden -Wait -PassThru
            if ($null -eq $p -or $p.ExitCode -ne 0) {
                return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "GPU startup toggle failed (exit $($p.ExitCode))." } }
            }
            return @{ StatusCode = 200; Payload = [ordered]@{ ok = $true; enabled = $enable; message = $(if ($enable) { 'GPU Startup Auto-Apply installed with pre-commit crash guard.' } else { 'GPU Startup Auto-Apply disabled.' }) } }
        } catch {
            return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = "Elevation cancelled or toggle failed: $($_.Exception.Message)" } }
        }
    }

    return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = "Unknown GPU action '$Action'." } }
}

$script:SpaHtml = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'%3E%3Crect x='2' y='2' width='60' height='60' rx='15' fill='%230e1726' stroke='%2338bdf8' stroke-width='3'/%3E%3Cpolygon points='36.5,9 17.3,34.6 31.4,34.6 26.9,55 47.4,28.2 33.3,28.2' fill='%2338bdf8'/%3E%3C/svg%3E" />
<title>Undervolty — AMD Ryzen AM5 Control Center</title>
<style>
  :root {
    --bg: #080c14; --surface: #111827; --surface2: #172033; --border: #24324a;
    --text: #e6edf7; --muted: #8ea4c2; --accent: #38bdf8; --accent2: #818cf8;
    --green: #34d399; --amber: #fbbf24; --red: #f87171; --purple: #a78bfa;
  }
  * { box-sizing: border-box; }
  html, body { max-width: 100%; overflow-x: hidden; }
  body { margin: 0; font-family: 'Segoe UI', system-ui, -apple-system, sans-serif; background: radial-gradient(circle at top right, #111c33 0%, var(--bg) 52%); color: var(--text); min-height: 100vh; }
  .shell { max-width: 1380px; width: 100%; margin: 0 auto; padding: 20px 24px 40px; }
  .topbar { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 12px 14px; padding-bottom: 16px; border-bottom: 1px solid var(--border); margin-bottom: 20px; }
  .brand { display: flex; align-items: center; gap: 11px; min-width: 0; max-width: 100%; order: 1; }
  .brand > div:not(.logo) { min-width: 0; flex: 1; }
  .brand-title-row { display: flex; flex-wrap: wrap; align-items: center; gap: 5px 9px; min-width: 0; }
  .brand-chip { display: inline-flex; align-items: center; padding: 2px 8px; border-radius: 999px; font-size: 11px; font-weight: 700; letter-spacing: .02em; color: #bae6fd; background: rgba(56,189,248,.11); border: 1px solid rgba(56,189,248,.34); white-space: nowrap; }
  .logo { width: 40px; height: 40px; flex-shrink: 0; border-radius: 10px; display: grid; place-items: center; box-shadow: 0 0 20px rgba(56,189,248,.24); }
  .logo svg { width: 100%; height: 100%; display: block; }
  h1 { margin: 0; font-size: 21px; letter-spacing: -.02em; line-height: 1.15; }
  .subtitle { font-size: 12px; color: var(--muted); overflow-wrap: break-word; word-break: normal; }
  .hw-spec-bar { order: 4; flex: 1 0 100%; display: flex; flex-wrap: wrap; align-items: center; gap: 8px 16px; padding: 8px 12px; border-radius: 11px; background: rgba(17,24,39,.72); border: 1px solid var(--border); min-width: 0; max-width: 100%; }
  .hw-item { display: flex; flex-wrap: wrap; align-items: center; gap: 5px 7px; min-width: 0; max-width: 100%; }
  .hw-item + .hw-item { padding-left: 16px; border-left: 1px solid var(--border); }
  .hw-k { display: inline-flex; align-items: center; font-size: 10px; font-weight: 800; letter-spacing: .07em; text-transform: uppercase; color: var(--accent); background: rgba(56,189,248,.10); border: 1px solid rgba(56,189,248,.28); border-radius: 5px; padding: 2px 6px; flex-shrink: 0; white-space: nowrap; }
  .hw-v { font-size: 13px; font-weight: 700; color: #f1f5f9; min-width: 0; overflow-wrap: break-word; word-break: normal; }
  .hw-meta { display: inline-flex; flex-wrap: wrap; align-items: center; gap: 4px; }
  .hw-tag { display: inline-flex; align-items: center; font-size: 11px; font-weight: 600; color: #cbd5e1; background: rgba(30,41,59,.85); border: 1px solid rgba(51,65,85,.85); border-radius: 6px; padding: 1px 6px; white-space: nowrap; font-variant-numeric: tabular-nums; }
  .hw-tag.eclk { color: #fde68a; background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.42); }
  .badges { order: 3; display: flex; flex-wrap: wrap; align-items: center; gap: 8px; max-width: 100%; }
  .badge { display: inline-flex; align-items: center; gap: 6px; padding: 4px 11px; border-radius: 999px; font-size: 12px; font-weight: 600; line-height: 1.25; background: var(--surface2); border: 1px solid var(--border); max-width: 100%; overflow-wrap: break-word; word-break: normal; }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); }
  .badge.run { color: var(--accent); border-color: rgba(56,189,248,.45); }
  .badge.warn { color: var(--amber); border-color: rgba(251,191,36,.45); }
  .badge.err { color: var(--red); border-color: rgba(248,113,113,.5); }
  .badge.x3d { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.45); }
  .badge.vcache { color: var(--purple); background: rgba(167,139,250,.14); border-color: rgba(167,139,250,.4); font-size: 11px; padding: 3px 8px; white-space: nowrap; }
  .badge.ccd-freq { color: #93c5fd; background: rgba(56,189,248,.11); border-color: rgba(56,189,248,.34); font-size: 11px; padding: 3px 8px; white-space: nowrap; }
  .pulse { width: 8px; height: 8px; flex-shrink: 0; border-radius: 50%; background: var(--green); box-shadow: 0 0 10px var(--green); }
  .btn { cursor: pointer; border: 1px solid var(--border); background: var(--surface2); color: var(--text); border-radius: 8px; padding: 8px 14px; font-size: 13px; font-weight: 600; transition: all .15s; text-decoration: none; display: inline-flex; align-items: center; justify-content: center; text-align: center; flex-wrap: wrap; gap: 6px; max-width: 100%; }
  .btn:hover { border-color: var(--accent); background: #1e2c44; }
  .btn.primary { background: linear-gradient(135deg, #0ea5e9, #6366f1); border-color: transparent; color: #fff; }
  .btn.primary:hover { filter: brightness(1.1); }
  .btn.warn { background: rgba(251,191,36,.13); border-color: rgba(251,191,36,.44); color: #fde68a; }
  .btn.warn:hover { background: rgba(251,191,36,.22); border-color: rgba(251,191,36,.62); }
  .btn.danger { background: rgba(248,113,113,.15); border-color: rgba(248,113,113,.45); color: #fecaca; }
  .btn.danger:hover { background: rgba(248,113,113,.25); }
  .btn:disabled { opacity: .45; cursor: not-allowed; }
  .card { background: var(--surface); border: 1px solid var(--border); border-radius: 14px; padding: 16px 18px; min-width: 0; max-width: 100%; }
  .card h2 { margin: 0 0 12px; font-size: 15px; font-weight: 700; display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; }
  .progress-box { margin-bottom: 0; }
  .hero-top { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 10px; margin-bottom: 10px; }
  .hero-title-wrap { display: flex; flex-wrap: wrap; align-items: baseline; gap: 4px 10px; min-width: min(100%, 240px); flex: 1 1 240px; }
  .hero-title-wrap .subtitle { overflow-wrap: break-word; word-break: normal; }
  .hero-controls { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; flex-shrink: 0; max-width: 100%; }
  .progress-row { display: flex; justify-content: space-between; font-size: 13px; color: var(--muted); margin-bottom: 8px; flex-wrap: wrap; gap: 6px; font-variant-numeric: tabular-nums; }
  .bar-bg { height: 9px; background: #1c263a; border-radius: 999px; overflow: hidden; }
  .bar-fill { height: 100%; width: 0%; background: linear-gradient(90deg, var(--accent), var(--green)); border-radius: 999px; transition: width .35s ease; }
  .sync-strip { display: inline-flex; flex-wrap: nowrap; align-items: center; gap: 8px; font-size: 12px; max-width: 100%; flex-shrink: 0; }
  .sync-pill { display: inline-flex; align-items: center; justify-content: flex-start; gap: 6px; height: 32px; width: 132px; padding: 0 10px; border-radius: 999px; font-size: 11.5px; font-weight: 700; line-height: 1; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; flex-shrink: 0; background: var(--surface2); border: 1px solid var(--border); color: var(--muted); font-variant-numeric: tabular-nums; transition: border-color .16s ease-out, background-color .16s ease-out, color .16s ease-out; }
  .sync-pill #syncText { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
  .sync-pill.ok { color: #a7f3d0; border-color: rgba(52,211,153,.35); background: rgba(52,211,153,.09); }
  .sync-pill.syncing { color: #bae6fd; border-color: rgba(56,189,248,.5); background: rgba(56,189,248,.12); }
  .sync-pill.paused { color: #cbd5e1; border-color: rgba(148,163,184,.35); background: rgba(148,163,184,.08); }
  .sync-pill.warn { color: #fde68a; border-color: rgba(251,191,36,.52); background: rgba(251,191,36,.14); }
  .sync-pill.err { color: #fecaca; border-color: rgba(248,113,113,.5); background: rgba(248,113,113,.13); }
  .sync-dot { width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0; background: var(--muted); }
  .sync-pill.ok .sync-dot { background: var(--green); box-shadow: 0 0 8px rgba(52,211,153,.8); }
  .sync-pill.syncing .sync-dot { background: var(--accent); box-shadow: 0 0 10px rgba(56,189,248,.95); }
  .sync-pill.paused .sync-dot { background: #94a3b8; }
  .sync-pill.warn .sync-dot { background: var(--amber); box-shadow: 0 0 8px rgba(251,191,36,.9); }
  .sync-pill.err .sync-dot { background: var(--red); box-shadow: 0 0 8px rgba(248,113,113,.85); }
  .sync-pill.just-synced { animation: syncFlash .45s ease-out; }
  @keyframes syncFlash { 0% { box-shadow: 0 0 0 0 rgba(52,211,153,.55); } 45% { box-shadow: 0 0 0 5px rgba(52,211,153,0); } 100% { box-shadow: 0 0 0 0 rgba(52,211,153,0); } }
  .pull-ring-btn { position: relative; display: inline-flex; align-items: center; justify-content: center; gap: 5px; height: 32px; min-height: 32px; width: 62px; min-width: 62px; padding: 0 12px; border: none; border-radius: 999px; background: var(--surface2); color: #e2e8f0; font-size: 12px; font-weight: 700; white-space: nowrap; cursor: pointer; overflow: visible; transition: background-color .14s ease-out, color .14s ease-out; flex-shrink: 0; }
  .pull-ring-btn:hover { background: #1e2c44; color: #fff; }
  .pull-ring-btn:disabled { opacity: .72; cursor: not-allowed; }
  #heroStopBtn, #heroResumeBtn, #heroBiosGuideBtn { height: 32px; padding: 0 11px; font-size: 12px; white-space: nowrap; flex-shrink: 0; }
  .pull-ring-svg { position: absolute; inset: 0; width: 100%; height: 100%; pointer-events: none; overflow: visible; display: block; }
  .pull-ring-track { fill: none; stroke: rgba(56,189,248,.18); stroke-width: 2; }
  .pull-ring-prog { fill: none; stroke: var(--accent); stroke-width: 2; stroke-linecap: round; stroke-dasharray: 100; stroke-dashoffset: 100; }
  .pull-ring-prog.active { animation: pullRingSweep 2.5s linear forwards; }
  .pull-ring-prog.fetching { stroke-dashoffset: 0; stroke: #7dd3fc; filter: drop-shadow(0 0 4px rgba(56,189,248,.95)); animation: none; }
  .pull-ring-prog.paused { stroke-dashoffset: 100; stroke: #64748b; animation: none; }
  .pull-ring-prog.rebooting { stroke-dashoffset: 0; stroke: var(--amber); animation: pullRingPulse 1.1s ease-in-out infinite; }
  .pull-ring-prog.err { stroke-dashoffset: 0; stroke: var(--red); animation: none; }
  .pull-ring-label { position: relative; z-index: 1; }
  @keyframes pullRingSweep { from { stroke-dashoffset: 100; } to { stroke-dashoffset: 0; } }
  @keyframes pullRingPulse { 0%, 100% { stroke-opacity: 1; filter: drop-shadow(0 0 4px rgba(251,191,36,.9)); } 50% { stroke-opacity: .35; filter: none; } }
  .hero-vitals { display: none; grid-template-columns: repeat(auto-fit, minmax(min(100%, 135px), 1fr)); gap: 9px; margin-top: 12px; }
  .hero-vitals.show { display: grid; }
  .vital-pill { background: #0c1322; border: 1px solid var(--border); border-radius: 10px; padding: 8px 11px; min-width: 0; font-variant-numeric: tabular-nums; }
  .vital-lbl { font-size: 10.5px; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); }
  .vital-val { font-size: 15px; font-weight: 800; color: #f1f5f9; margin-top: 2px; overflow-wrap: anywhere; }
  .adaptive-stack { display: flex; flex-direction: column; gap: 16px; width: 100%; min-width: 0; }
  .adaptive-stack > .card, .adaptive-stack > .kpis, .adaptive-stack > .grid-equal, .adaptive-stack > .grid-2 { margin-bottom: 0 !important; }
  .secondary-divider { display: flex; align-items: center; gap: 12px; margin: 4px 0; color: var(--muted); font-size: 11.5px; font-weight: 700; text-transform: uppercase; letter-spacing: .08em; }
  .secondary-divider::before, .secondary-divider::after { content: ''; flex: 1; height: 1px; background: var(--border); }
  .secondary-divider span { padding: 3px 11px; border-radius: 999px; background: var(--surface); border: 1px solid var(--border); white-space: nowrap; }
  .core-pill-strip { display: flex; flex-wrap: wrap; gap: 7px; margin-bottom: 12px; min-width: 0; }
  .core-status-pill { display: inline-flex; align-items: center; gap: 5px; padding: 5px 10px; border-radius: 999px; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 12px; font-weight: 700; background: #0c1322; border: 1px solid var(--border); color: #cbd5e1; font-variant-numeric: tabular-nums; }
  .core-status-pill.done { color: #a7f3d0; background: rgba(52,211,153,.12); border-color: rgba(52,211,153,.4); }
  .core-status-pill.testing { color: #bae6fd; background: rgba(56,189,248,.16); border-color: rgba(56,189,248,.58); box-shadow: 0 0 0 1px rgba(56,189,248,.22); }
  .core-status-pill.pos { color: #fde68a; background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.44); }
  .core-status-pill.pending { color: var(--muted); }
  .launch-collapse-bar { display: none; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; padding: 6px 2px 2px; font-size: 12.5px; color: var(--muted); }
  .am5-unlocks-stack { display: flex; flex-direction: column; gap: 13px; min-width: 0; max-width: 100%; }
  .unlock-cat-group { display: flex; flex-direction: column; gap: 8px; min-width: 0; max-width: 100%; }
  .unlock-cat-hdr { display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap; font-size: 11.5px; font-weight: 800; text-transform: uppercase; letter-spacing: .06em; padding: 4px 2px 5px; border-bottom: 1px solid rgba(36,50,74,.7); min-width: 0; max-width: 100%; overflow-wrap: anywhere; }
  .unlock-cat-hdr.warn { color: #fde68a; border-bottom-color: rgba(251,191,36,.34); }
  .unlock-cat-hdr.info { color: #bae6fd; border-bottom-color: rgba(56,189,248,.34); }
  .unlock-cat-hdr.ok { color: #a7f3d0; border-bottom-color: rgba(52,211,153,.28); }
  .unlock-cat-cnt { display: inline-flex; align-items: center; justify-content: center; min-width: 20px; height: 20px; padding: 0 7px; border-radius: 999px; font-size: 11px; font-weight: 800; font-variant-numeric: tabular-nums; background: rgba(148,163,184,.12); border: 1px solid var(--border); flex-shrink: 0; }
  .unlock-cat-hdr.warn .unlock-cat-cnt { color: #fde68a; background: rgba(251,191,36,.15); border-color: rgba(251,191,36,.44); }
  .unlock-cat-hdr.info .unlock-cat-cnt { color: #bae6fd; background: rgba(56,189,248,.14); border-color: rgba(56,189,248,.42); }
  .unlock-cat-hdr.ok .unlock-cat-cnt { color: #a7f3d0; background: rgba(52,211,153,.13); border-color: rgba(52,211,153,.38); }
  .am5-unlocks-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 240px), 1fr)); gap: 9px; min-width: 0; max-width: 100%; }
  .am5-unlock-tile { display: flex; flex-direction: column; gap: 5px; padding: 10px 12px; border-radius: 10px; background: #0c1322; border: 1px solid var(--border); min-width: 0; max-width: 100%; overflow-wrap: anywhere; }
  .am5-unlock-tile.warn { border-color: rgba(251,191,36,.46); background: linear-gradient(135deg, rgba(251,191,36,.09), rgba(12,19,34,.96)); }
  .am5-unlock-tile.info { border-color: rgba(56,189,248,.4); background: linear-gradient(135deg, rgba(56,189,248,.07), rgba(12,19,34,.96)); }
  .am5-unlock-head { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 6px; min-width: 0; }
  .am5-unlock-title { font-size: 13px; font-weight: 700; color: #f1f5f9; min-width: 0; overflow-wrap: anywhere; }
  .am5-unlock-ok-list { display: flex; flex-direction: column; gap: 6px; min-width: 0; max-width: 100%; }
  .am5-unlock-ok-row { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 6px 12px; padding: 7px 11px; border-radius: 9px; background: rgba(12,19,34,.75); border: 1px solid rgba(52,211,153,.24); min-width: 0; max-width: 100%; overflow-wrap: anywhere; }
  .am5-unlock-ok-main { display: flex; flex-wrap: wrap; align-items: baseline; gap: 3px 9px; flex: 1 1 180px; min-width: 0; overflow-wrap: anywhere; }
  .am5-unlock-ok-title { font-size: 12.5px; font-weight: 700; color: #e2e8f0; min-width: 0; overflow-wrap: anywhere; }
  .am5-unlock-ok-desc { font-size: 12px; color: var(--muted); min-width: 0; overflow-wrap: anywhere; }
  .am5-unlock-tile .bp-status, .am5-unlock-ok-row .bp-status { max-width: 100%; overflow-wrap: break-word; word-break: normal; white-space: nowrap; font-size: 11.5px; padding: 3px 9px; }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 210px), 1fr)); gap: 14px; }
  .kpi-lbl { font-size: 11px; text-transform: uppercase; letter-spacing: .07em; color: var(--muted); }
  .kpi-val { font-size: 23px; font-weight: 700; margin-top: 4px; overflow-wrap: anywhere; }
  .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 2px; overflow-wrap: anywhere; }
  .grid-2 { display: grid; grid-template-columns: minmax(0, 1.25fr) minmax(0, 1fr); gap: 16px; margin-bottom: 18px; }
  .grid-equal { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 16px; margin-bottom: 18px; }
  @media (max-width: 980px) { .grid-2, .grid-equal { grid-template-columns: minmax(0, 1fr); } }
  .profiles { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 10px; margin-bottom: 14px; }
  @media (max-width: 720px) { .profiles { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
  @media (max-width: 400px) { .profiles { grid-template-columns: minmax(0, 1fr); } }
  .prof-opt { cursor: pointer; background: var(--surface2); border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; transition: all .15s; min-width: 0; max-width: 100%; }
  .prof-opt:hover { border-color: var(--accent); }
  .prof-opt.active { border-color: var(--accent); background: rgba(56,189,248,.13); box-shadow: inset 0 0 0 1px rgba(56,189,248,.35); }
  .prof-name { font-weight: 700; font-size: 14px; }
  .prof-time { font-size: 12px; color: var(--accent); margin-top: 2px; }
  .prof-desc { font-size: 11px; color: var(--muted); margin-top: 3px; }
  .toggles { display: flex; flex-wrap: wrap; gap: 16px; align-items: center; margin-bottom: 14px; font-size: 13px; color: #cbd5e1; }
  .toggles label { display: inline-flex; align-items: center; gap: 6px; cursor: pointer; max-width: 100%; }
  .actions { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
  .toast { margin-top: 10px; font-size: 13px; padding: 9px 12px; border-radius: 8px; display: none; overflow-wrap: anywhere; }
  .toast.ok { display: block; background: rgba(52,211,153,.13); border: 1px solid rgba(52,211,153,.4); color: #a7f3d0; }
  .toast.err { display: block; background: rgba(248,113,113,.13); border: 1px solid rgba(248,113,113,.45); color: #fecaca; }
  .table-scroll { width: 100%; max-width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 8px 10px; text-align: left; border-bottom: 1px solid var(--border); vertical-align: middle; }
  th { font-size: 11px; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); white-space: nowrap; }
  tr:hover td { background: rgba(56,189,248,.05); }
  table .badge, table .co-pill { white-space: nowrap; overflow-wrap: normal; word-break: normal; max-width: none; flex-shrink: 0; }
  #coreTable th, #coreTable td { white-space: nowrap; }
  #historyTable th, #historyTable td { white-space: nowrap; }
  #historyTable td.hist-comap { white-space: normal; min-width: 340px; max-width: 480px; line-height: 1.45; word-break: normal; overflow-wrap: normal; }
  #benchTable td:first-child { min-width: 165px; }
  #benchTable .num { white-space: nowrap; }
  .num { text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
  code { overflow-wrap: anywhere; word-break: break-word; }
  .co-pill { display: inline-block; padding: 2px 8px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.15); color: var(--green); white-space: nowrap; }
  .doctor-item { display: flex; align-items: flex-start; gap: 10px; padding: 8px 0; border-bottom: 1px solid rgba(36,50,74,.65); font-size: 13px; }
  .doctor-item:last-child { border-bottom: none; }
  .doctor-body { flex: 1; min-width: 0; overflow-wrap: anywhere; word-break: break-word; }
  .st-tag { flex-shrink: 0; min-width: 48px; text-align: center; height: 22px; line-height: 20px; border-radius: 6px; font-size: 11px; font-weight: 700; border: 1px solid transparent; }
  .st-PASS { color: var(--green); background: rgba(52,211,153,.12); border-color: rgba(52,211,153,.35); }
  .st-WARN { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.35); }
  .st-FAIL { color: var(--red); background: rgba(248,113,113,.12); border-color: rgba(248,113,113,.4); }
  .st-INFO { color: var(--accent); background: rgba(56,189,248,.12); border-color: rgba(56,189,248,.35); }
  .fix-line { color: var(--amber); font-size: 12px; margin-top: 2px; overflow-wrap: anywhere; word-break: break-word; }
  .event-log { max-height: 310px; max-width: 100%; overflow-y: auto; overflow-x: auto; overflow-wrap: anywhere; word-break: break-word; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; font-family: Consolas, monospace; font-size: 12px; line-height: 1.55; }
  .ev-SUCCESS { color: var(--green); }
  .ev-WARN { color: var(--amber); }
  .ev-ERROR { color: var(--red); }
  .ev-INFO { color: #cbd5e1; }
  svg { width: 100%; height: auto; display: block; }
  .alert-abort { background: rgba(248,113,113,.13); border: 1px solid rgba(248,113,113,.45); color: #fecaca; border-radius: 12px; padding: 13px 16px; margin-bottom: 16px; display: none; overflow-wrap: anywhere; word-break: break-word; }
  .prof-live-tag { display: none; margin-left: 6px; padding: 1px 7px; border-radius: 999px; font-size: 10px; font-weight: 700; letter-spacing: .04em; background: rgba(52,211,153,.18); color: var(--green); border: 1px solid rgba(52,211,153,.45); vertical-align: middle; }
  .prof-opt.is-live .prof-live-tag { display: inline-block; }
  .prof-done-tag { display: none; margin-left: 6px; padding: 1px 7px; border-radius: 999px; font-size: 10px; font-weight: 700; background: rgba(148,163,184,.16); color: #cbd5e1; border: 1px solid rgba(148,163,184,.35); vertical-align: middle; }
  .prof-next-tag { display: none; margin-left: 6px; padding: 1px 7px; border-radius: 999px; font-size: 10px; font-weight: 700; background: rgba(56,189,248,.16); color: var(--accent); border: 1px solid rgba(56,189,248,.45); vertical-align: middle; }
  .prof-opt.is-done .prof-done-tag { display: inline-block; }
  .prof-opt.is-next .prof-next-tag { display: inline-block; }
  .prof-opt.dimmed { opacity: 0.48; pointer-events: none; }
  .sl-panel { background: linear-gradient(135deg, rgba(56,189,248,.09), rgba(251,191,36,.10)); border: 1px solid rgba(251,191,36,.38); margin-bottom: 18px; }
  .sl-gauge { position: relative; height: 10px; border-radius: 999px; background: linear-gradient(90deg, #94a3b8 0%, #38bdf8 45%, #fbbf24 78%, #34d399 100%); margin: 10px 0 8px; }
  .sl-dot { position: absolute; top: -4px; width: 18px; height: 18px; border-radius: 50%; background: #fff; border: 3px solid #0b0f17; box-shadow: 0 0 10px rgba(255,255,255,.85); transform: translateX(-50%); }
  .json-preview { display: none; margin-top: 12px; max-height: 260px; max-width: 100%; overflow: auto; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; font-family: Consolas, monospace; font-size: 11px; color: #93c5fd; white-space: pre; }
  .next-card { background: linear-gradient(135deg, rgba(52,211,153,.11), rgba(56,189,248,.10)); border: 1px solid rgba(52,211,153,.45); margin-bottom: 18px; display: none; }
  .next-grid { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1.35fr); gap: 16px; }
  @media (max-width: 960px) { .next-grid { grid-template-columns: minmax(0, 1fr); } }
  .path-box { background: rgba(11,17,30,.85); border: 1px solid var(--border); border-radius: 12px; padding: 14px 16px; min-width: 0; max-width: 100%; }
  .path-box h3 { margin: 0 0 6px; font-size: 14px; color: #f8fafc; display: flex; justify-content: space-between; align-items: center; gap: 8px; flex-wrap: wrap; }
  .path-box ol { margin: 8px 0 0; padding-left: 18px; font-size: 12.5px; color: #cbd5e1; line-height: 1.55; }
  .path-box li { margin-bottom: 5px; overflow-wrap: anywhere; }
  .bios-flex { display: flex; gap: 16px; align-items: flex-start; flex-wrap: wrap; }
  .bios-qr-box { width: 132px; flex-shrink: 0; text-align: center; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 8px; }
  .bios-qr-box svg { width: 112px; height: 112px; margin: 0 auto 6px; border-radius: 6px; }
  .bios-qr-cap { font-size: 10.5px; color: var(--muted); line-height: 1.3; }
  .co-chips { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
  .co-chip { font-family: Consolas, monospace; font-size: 11.5px; padding: 2px 7px; border-radius: 6px; background: rgba(52,211,153,.14); border: 1px solid rgba(52,211,153,.35); color: #a7f3d0; }
  .ram-strip { display: none; margin-bottom: 12px; padding: 9px 12px; border-radius: 9px; font-size: 12.5px; border: 1px solid var(--border); background: #0c1322; overflow-wrap: anywhere; word-break: break-word; }
  .ram-strip.OK { border-color: rgba(52,211,153,.35); color: #a7f3d0; }
  .ram-strip.TIP { border-color: rgba(56,189,248,.4); color: #bae6fd; }
  .ram-strip.WARN { border-color: rgba(251,191,36,.45); color: #fde68a; background: rgba(251,191,36,.07); }
  .alert-cpuswap { background: linear-gradient(135deg, rgba(56,189,248,.16), rgba(34,211,238,.10)); border: 1px solid rgba(56,189,248,.55); color: #e0f2fe; border-radius: 12px; padding: 14px 18px; margin-bottom: 16px; display: none; overflow-wrap: anywhere; word-break: break-word; }
  .alert-postcrash { background: linear-gradient(135deg, rgba(248,113,113,.18), rgba(251,191,36,.12)); border: 1px solid rgba(248,113,113,.55); color: #fee2e2; border-radius: 12px; padding: 14px 18px; margin-bottom: 16px; display: none; overflow-wrap: anywhere; word-break: break-word; }
  .dial-row { display: flex; flex-wrap: wrap; gap: 7px; align-items: center; margin: 10px 0 6px; }
  .dial-pill { cursor: pointer; border: 1px solid var(--border); background: #0f172a; color: var(--text); border-radius: 999px; padding: 5px 12px; font-size: 12px; font-weight: 700; transition: all .15s; }
  .dial-pill:hover { border-color: var(--accent); background: #1e2c44; }
  .dial-pill.active { border-color: var(--green); background: rgba(52,211,153,.18); color: #a7f3d0; }
  .dial-pill.stock { border-color: rgba(251,191,36,.45); color: #fde68a; }
  .vf-card { background: linear-gradient(135deg, rgba(16,185,129,.08), rgba(56,189,248,.09)); border: 1px solid rgba(56,189,248,.38); margin-bottom: 18px; min-width: 0; max-width: 100%; }
  .vf-stats { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; margin: 10px 0 12px; min-width: 0; }
  @media (max-width: 680px) { .vf-stats { grid-template-columns: minmax(0, 1fr); } }
  .vf-stat { background: rgba(11,17,30,.78); border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; min-width: 0; max-width: 100%; }
  .vf-stat-lbl { font-size: 11px; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); }
  .vf-stat-val { font-size: 17px; font-weight: 800; margin-top: 3px; font-variant-numeric: tabular-nums; overflow-wrap: anywhere; }
  .vf-stat-sub { font-size: 11.5px; color: var(--muted); margin-top: 2px; overflow-wrap: anywhere; }
  .vf-callout { display: flex; flex-wrap: wrap; align-items: center; gap: 7px 10px; font-size: 12.5px; color: #cbd5e1; margin-bottom: 12px; min-width: 0; }
  .vf-tag { display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px; font-size: 11.5px; font-weight: 700; border: 1px solid var(--border); background: var(--surface2); max-width: 100%; overflow-wrap: break-word; word-break: normal; }
  .vf-tag.strong { color: #a7f3d0; background: rgba(52,211,153,.13); border-color: rgba(52,211,153,.38); }
  .vf-tag.weak { color: #fde68a; background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.42); }
  .vf-preview-box { background: rgba(9,14,24,.72); border: 1px solid var(--border); border-radius: 11px; padding: 12px 14px; min-width: 0; max-width: 100%; }
  .vf-preview-head { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 10px; min-width: 0; }
  .vf-preview-meta { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; min-width: 0; max-width: 100%; }
  .vf-controls { display: flex; flex-wrap: wrap; gap: 7px; align-items: center; margin-bottom: 10px; min-width: 0; }
  .vf-controls .btn { padding: 6px 11px; font-size: 12px; }
  .vf-slider-row { display: flex; flex-direction: column; gap: 4px; margin-bottom: 12px; min-width: 0; width: 100%; }
  .vf-slider { width: 100%; min-width: 0; max-width: 100%; margin: 0; accent-color: var(--accent); cursor: pointer; }
  .vf-slider-ticks { display: flex; justify-content: space-between; font-size: 11px; color: var(--muted); font-variant-numeric: tabular-nums; }
  .vf-warn { display: none; margin-bottom: 10px; padding: 9px 12px; border-radius: 9px; font-size: 12.5px; background: rgba(248,113,113,.13); border: 1px solid rgba(248,113,113,.45); color: #fecaca; overflow-wrap: anywhere; word-break: break-word; }
  .vf-core-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(100%, 94px), 1fr)); gap: 7px; min-width: 0; }
  .vf-core-pill { display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 7px 6px; border-radius: 9px; border: 1px solid var(--border); background: var(--surface2); min-width: 0; max-width: 100%; text-align: center; font-variant-numeric: tabular-nums; }
  .vf-core-pill.neg { background: rgba(52,211,153,.13); border-color: rgba(52,211,153,.38); color: #a7f3d0; }
  .vf-core-pill.pos { background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.42); color: #fde68a; }
  .vf-core-pill.ceil { background: rgba(248,113,113,.16); border-color: rgba(248,113,113,.55); color: #fecaca; }
  .vf-core-main { font-family: Consolas, 'Cascadia Mono', monospace; font-size: 13px; font-weight: 800; }
  .vf-core-sub { font-size: 10.5px; color: var(--muted); margin-top: 2px; overflow-wrap: anywhere; }
  .view-switch { order: 2; display: inline-flex; align-items: center; gap: 4px; padding: 4px; border-radius: 999px; background: var(--surface); border: 1px solid var(--border); max-width: 100%; }
  .view-tab { cursor: pointer; border: 1px solid transparent; background: transparent; color: var(--muted); border-radius: 999px; padding: 7px 14px; min-height: 36px; font-size: 13px; font-weight: 700; transition: background-color .14s ease-out, color .14s ease-out, border-color .14s ease-out; text-decoration: none; display: inline-flex; align-items: center; gap: 6px; white-space: nowrap; }
  .view-tab:hover { color: var(--text); background: rgba(255,255,255,.04); }
  .view-tab.active { color: #0b0f17; background: var(--accent); border-color: transparent; }
  .view-tab.gpu-pill.active { background: var(--green); color: #0b0f17; }
  .view-tab.bios-pill.active { background: var(--amber); color: #0b0f17; }
  #biosPocketView { display: none; max-width: 680px; margin: 0 auto; }
  #gpuView { display: none; }
  body.view-bios #dashboardView, body.view-bios #gpuView { display: none; }
  body.view-bios #biosPocketView { display: block; }
  body.view-gpu #dashboardView, body.view-gpu #biosPocketView { display: none; }
  body.view-gpu #gpuView { display: block; }
  .gpu-kpis { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 12px; margin-bottom: 14px; }
  .gpu-kpi { background: var(--surface); border: 1px solid var(--border); border-left: 3px solid var(--accent); border-radius: 12px; padding: 12px 14px; min-width: 0; }
  .gpu-kpi.green { border-left-color: var(--green); }
  .gpu-kpi.purple { border-left-color: var(--purple); }
  .gpu-kpi.amber { border-left-color: var(--amber); }
  .gpu-kpi-lbl { font-size: 10.5px; font-weight: 800; letter-spacing: .06em; color: var(--accent); text-transform: uppercase; }
  .gpu-kpi.green .gpu-kpi-lbl { color: var(--green); }
  .gpu-kpi.purple .gpu-kpi-lbl { color: var(--purple); }
  .gpu-kpi.amber .gpu-kpi-lbl { color: var(--amber); }
  .gpu-kpi-val { font-size: 20px; font-weight: 800; color: #f8fafc; margin-top: 4px; font-variant-numeric: tabular-nums; overflow-wrap: anywhere; }
  .gpu-kpi-sub { font-size: 11.5px; color: var(--muted); margin-top: 3px; line-height: 1.35; overflow-wrap: break-word; }
  .gpu-row-bar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  .gpu-row-lbl { font-size: 11px; font-weight: 800; letter-spacing: .05em; color: var(--muted); text-transform: uppercase; min-width: 104px; }
  .gpu-pill-btn { cursor: pointer; border: 1px solid var(--border); background: var(--surface2); color: var(--text); border-radius: 8px; padding: 7px 12px; font-size: 12.5px; font-weight: 700; min-height: 36px; white-space: nowrap; transition: background-color .14s, border-color .14s, color .14s; }
  .gpu-pill-btn:hover { border-color: rgba(56,189,248,.6); }
  .gpu-pill-btn.active { background: rgba(56,189,248,.16); border-color: var(--accent); color: #e0f2fe; }
  .gpu-pill-btn.green.active { background: rgba(52,211,153,.16); border-color: var(--green); color: #d1fae5; }
  .gpu-pill-btn.purple.active { background: rgba(167,139,250,.18); border-color: var(--purple); color: #ede9fe; }
  .gpu-pill-btn.amber.active { background: rgba(251,191,36,.16); border-color: var(--amber); color: #fef3c7; }
  .gpu-split { display: grid; grid-template-columns: minmax(0, 1.35fr) minmax(0, 1fr); gap: 14px; margin-bottom: 14px; }
  .gpu-phases { display: grid; grid-template-columns: repeat(5, minmax(0, 1fr)); gap: 6px; margin: 12px 0 10px; }
  .gpu-phase-chip { text-align: center; padding: 7px 4px; border-radius: 8px; border: 1px solid var(--border); background: #0c1322; color: var(--muted); font-size: 11px; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .gpu-phase-chip.active { border-color: var(--accent); color: var(--accent); background: rgba(56,189,248,.12); }
  .gpu-phase-chip.done { border-color: var(--green); color: var(--green); background: rgba(52,211,153,.12); }
  .gpu-prog-track { height: 8px; border-radius: 999px; background: #0c1322; overflow: hidden; margin-bottom: 8px; }
  .gpu-prog-fill { height: 100%; border-radius: 999px; background: linear-gradient(90deg, var(--accent), var(--green)); width: 0%; transition: width .25s ease; }
  .gpu-log-box { background: #0b111e; border: 1px solid var(--border); border-radius: 9px; padding: 10px 12px; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 11.5px; line-height: 1.5; color: var(--muted); max-height: 165px; overflow-y: auto; overflow-wrap: anywhere; }
  .gpu-stepper-row { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 6px 0; border-bottom: 1px solid rgba(36,50,74,.55); }
  .gpu-stepper-row:last-of-type { border-bottom: none; }
  .gpu-stepper-lbl { font-size: 12.5px; color: var(--muted); font-weight: 600; min-width: 0; }
  .gpu-stepper-ctrl { display: inline-flex; align-items: center; gap: 6px; flex-shrink: 0; }
  .gpu-stepper-val { min-width: 96px; text-align: center; padding: 5px 8px; border-radius: 7px; border: 1px solid var(--border); background: #0c1322; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 12.5px; font-weight: 700; color: #f8fafc; white-space: nowrap; }
  .gpu-ab-box { margin-top: 12px; padding: 10px 12px; border-radius: 10px; background: #0b131d; border: 1px solid rgba(52,211,153,.35); font-family: Consolas, 'Cascadia Mono', monospace; font-size: 11.5px; line-height: 1.55; overflow-wrap: anywhere; }
  .gpu-footer-bar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; justify-content: space-between; }
  .gpu-footer-actions { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  .gpu-smart-hdr { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; margin-bottom: 8px; }
  .gpu-smart-title { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; min-width: 0; }
  .gpu-smart-telemetry { background: #0b111e; border: 1px solid var(--border); border-radius: 9px; padding: 8px 12px; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 11.5px; line-height: 1.45; color: var(--muted); margin-bottom: 10px; overflow-wrap: anywhere; }
  .gpu-smart-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; margin-bottom: 10px; }
  .gpu-smart-field { display: flex; flex-direction: column; gap: 4px; min-width: 0; }
  .gpu-smart-field label { font-size: 11px; font-weight: 700; color: var(--muted); text-transform: uppercase; letter-spacing: .04em; }
  .gpu-smart-select, .gpu-smart-input { width: 100%; min-width: 0; max-width: 100%; padding: 6px 9px; border-radius: 8px; border: 1px solid var(--border); background: #0c1322; color: var(--text); font-size: 12px; font-weight: 600; min-height: 34px; }
  .gpu-smart-rules-row { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; min-width: 0; }
  .gpu-smart-rules-row .gpu-smart-input { flex: 1 1 140px; }
  .gpu-smart-rules-row .gpu-smart-select { flex: 0 1 150px; width: auto; }
  .gpu-smart-chips { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
  .gpu-rule-chip { display: inline-flex; align-items: center; gap: 6px; padding: 4px 10px; border-radius: 999px; border: 1px solid rgba(167,139,250,.45); background: rgba(167,139,250,.12); color: #ede9fe; font-size: 11.5px; font-weight: 700; max-width: 100%; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .gpu-rule-chip button { border: none; background: transparent; color: #c4b5fd; cursor: pointer; font-weight: 800; padding: 0 2px; line-height: 1; }
  @media (max-width: 960px) {
    .gpu-kpis { grid-template-columns: repeat(2, minmax(0, 1fr)); }
    .gpu-split { grid-template-columns: minmax(0, 1fr); }
  }
  @media (max-width: 720px) {
    .gpu-smart-grid { grid-template-columns: minmax(0, 1fr); }
  }
  @media (max-width: 600px) {
    .gpu-kpis { grid-template-columns: minmax(0, 1fr); }
    .gpu-phases { grid-template-columns: repeat(2, minmax(0, 1fr)); }
    .gpu-stepper-val { min-width: 82px; font-size: 12px; }
    .gpu-pill-btn { padding: 6px 10px; font-size: 12px; }
  }
  body.view-bios .shell { max-width: 740px; }
  body.view-bios .topbar .badges { display: none; }
  body.view-bios .topbar .subtitle, body.view-bios .topbar .hw-spec-bar { display: none; }
  body.view-bios .topbar { padding-bottom: 12px; margin-bottom: 14px; gap: 10px; }
  .bp-hero { background: var(--surface); border: 1px solid rgba(251,191,36,.36); border-radius: 14px; padding: 15px 16px; margin-bottom: 12px; }
  .bp-hero-top { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 6px; }
  .bp-hero h2 { margin: 0; font-size: 19px; letter-spacing: -.02em; color: #f8fafc; }
  .bp-hw-bar { font-size: 13.5px; color: #cbd5e1; line-height: 1.4; display: flex; flex-direction: column; gap: 2px; overflow-wrap: anywhere; }
  .bp-hw-cpu { font-weight: 700; color: #f1f5f9; }
  .bp-hw-mb { font-size: 12.5px; color: var(--muted); }
  .bp-key-pill { display: inline-flex; align-items: center; padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 700; background: rgba(56,189,248,.14); border: 1px solid rgba(56,189,248,.4); color: #bae6fd; max-width: 100%; white-space: normal; word-break: break-word; line-height: 1.35; }
  .bp-offline-note { margin-top: 10px; padding: 8px 11px; border-radius: 9px; font-size: 12.5px; font-weight: 600; background: rgba(52,211,153,.09); border: 1px solid rgba(52,211,153,.32); color: #a7f3d0; line-height: 1.4; }
  .bp-offline-note.rebooting { background: rgba(56,189,248,.13); border-color: rgba(56,189,248,.42); color: #bae6fd; }
  .bp-enter-card { background: var(--surface); border: 1px solid rgba(56,189,248,.34); border-radius: 14px; padding: 13px 15px; margin-bottom: 12px; }
  .bp-enter-hdr { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 10px; }
  .bp-enter-title { font-size: 14px; font-weight: 800; color: #f8fafc; letter-spacing: -.01em; }
  .bp-enter-pills { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 185px), 1fr)); gap: 8px; }
  .bp-enter-pill { display: flex; align-items: center; gap: 10px; min-height: 44px; padding: 8px 12px; border-radius: 10px; background: #0c1322; border: 1px solid var(--border); font-size: 13.5px; font-weight: 600; color: #f1f5f9; min-width: 0; }
  .bp-enter-num { width: 24px; height: 24px; flex-shrink: 0; border-radius: 50%; display: grid; place-items: center; font-size: 12px; font-weight: 800; background: rgba(56,189,248,.16); border: 1px solid rgba(56,189,248,.48); color: #7dd3fc; font-variant-numeric: tabular-nums; }
  .bp-enter-txt { min-width: 0; overflow-wrap: anywhere; line-height: 1.35; }
  .bp-kbd { display: inline-block; padding: 1px 7px; border-radius: 6px; background: #1e293b; border: 1px solid #475569; border-bottom-width: 2px; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 12.5px; font-weight: 800; color: #fef08a; line-height: 1.3; vertical-align: baseline; }
  .bp-mode-switch { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 6px; padding: 5px; border-radius: 14px; background: var(--surface); border: 1px solid var(--border); margin: 14px 0 12px; }
  .bp-mode-btn { cursor: pointer; border: 1px solid transparent; background: transparent; color: var(--muted); border-radius: 10px; min-height: 54px; padding: 8px 10px; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 2px; text-align: center; transition: background-color .14s ease-out, color .14s ease-out, border-color .14s ease-out; min-width: 0; max-width: 100%; -webkit-tap-highlight-color: transparent; }
  .bp-mode-btn:hover { color: var(--text); background: rgba(255,255,255,.04); }
  .bp-mode-btn.active { background: linear-gradient(135deg, rgba(14,165,233,.24), rgba(56,189,248,.14)); border-color: rgba(56,189,248,.68); color: #f8fafc; box-shadow: inset 0 0 0 1px rgba(56,189,248,.22); }
  .bp-mode-btn[data-bp-mode="final"].active { background: linear-gradient(135deg, rgba(52,211,153,.22), rgba(16,185,129,.12)); border-color: rgba(52,211,153,.68); color: #ecfdf5; box-shadow: inset 0 0 0 1px rgba(52,211,153,.22); }
  .bp-mode-title { font-size: 13px; font-weight: 800; line-height: 1.25; overflow-wrap: anywhere; }
  .bp-mode-sub { font-size: 11px; font-weight: 600; opacity: .82; }
  .bp-panel { display: none; }
  #biosPocketView[data-bp-mode="prep"] #bpPrepPanel { display: block; }
  #biosPocketView[data-bp-mode="final"] #bpFinalPanel { display: block; }
  #bpFinalPanel.bp-no-final #bpFinalActionRow,
  #bpFinalPanel.bp-no-final #bpFinalCoGrid,
  #bpFinalPanel.bp-no-final #bpFinalFinishBar { display: none; }
  #bpFinalPanel.bp-no-final #bpFinalEmptyCard { display: block; }
  #bpFinalPanel:not(.bp-no-final) #bpFinalEmptyCard { display: none; }
  .bp-sec-hdr { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin: 12px 2px 10px; }
  .bp-progress-pill { display: inline-flex; align-items: center; gap: 6px; padding: 6px 13px; border-radius: 999px; font-size: 12.5px; font-weight: 800; font-variant-numeric: tabular-nums; background: rgba(56,189,248,.12); border: 1px solid rgba(56,189,248,.42); color: #bae6fd; transition: background-color .15s ease-out, border-color .15s ease-out, color .15s ease-out; }
  .bp-progress-pill.done { background: rgba(52,211,153,.18); border-color: rgba(52,211,153,.72); color: #6ee7b7; }
  .bp-step { cursor: pointer; min-height: 60px; background: var(--surface); border: 1.5px solid var(--border); border-radius: 14px; padding: 15px 16px; margin-bottom: 11px; transition: border-color .14s ease-out, background-color .14s ease-out, transform .12s ease-out; user-select: none; -webkit-tap-highlight-color: transparent; }
  .bp-step:hover { border-color: rgba(56,189,248,.55); background: #151e30; }
  .bp-step:active { transform: scale(0.99); }
  .bp-step:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .bp-step.checked { border-color: rgba(52,211,153,.8); background: rgba(52,211,153,.13); }
  .bp-step-top { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 10px; }
  .bp-step-title { display: flex; align-items: center; gap: 10px; font-size: 15px; font-weight: 800; color: #f8fafc; flex: 1 1 190px; min-width: 0; line-height: 1.3; }
  .bp-num { width: 28px; height: 28px; flex-shrink: 0; border-radius: 50%; display: grid; place-items: center; font-size: 13px; font-weight: 800; background: rgba(56,189,248,.15); border: 1px solid rgba(56,189,248,.5); color: var(--accent); font-variant-numeric: tabular-nums; transition: background-color .14s ease-out, color .14s ease-out, border-color .14s ease-out; }
  .bp-status { display: inline-flex; align-items: center; flex-shrink: 0; padding: 4px 11px; border-radius: 999px; font-size: 12px; font-weight: 700; border: 1px solid var(--border); transition: background-color .14s ease-out, color .14s ease-out, border-color .14s ease-out; }
  .bp-status.ok { color: #a7f3d0; background: rgba(52,211,153,.14); border-color: rgba(52,211,153,.42); }
  .bp-status.warn { color: #fde68a; background: rgba(251,191,36,.15); border-color: rgba(251,191,36,.48); }
  .bp-status.info { color: #bae6fd; background: rgba(56,189,248,.14); border-color: rgba(56,189,248,.42); }
  .bp-step.checked .bp-num { background: var(--green); color: #042f2e; border-color: var(--green); font-size: 15px; }
  .bp-step.checked .bp-status,
  .bp-step.checked .bp-status.ok { background: var(--green); border-color: var(--green); color: #042f2e; font-weight: 800; }
  .bp-crumbs { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; margin-bottom: 10px; }
  .bp-crumb { display: inline-flex; align-items: center; padding: 6px 10px; border-radius: 8px; font-size: 13px; font-weight: 700; background: #0b1220; border: 1px solid #334155; color: #f1f5f9; max-width: 100%; overflow-wrap: break-word; word-break: normal; }
  .bp-crumb-end { background: rgba(251,191,36,.16); border-color: rgba(251,191,36,.52); color: #fef08a; }
  .bp-sep { color: var(--accent); font-size: 15px; font-weight: 800; }
  .bp-target { display: inline-flex; align-items: center; padding: 7px 12px; border-radius: 9px; font-family: Consolas, 'Cascadia Mono', monospace; font-size: 14.5px; font-weight: 800; background: rgba(251,191,36,.14); border: 1px solid rgba(251,191,36,.45); color: #fef08a; margin-bottom: 7px; max-width: 100%; overflow-wrap: break-word; word-break: normal; }
  .bp-why { font-size: 13px; color: var(--muted); line-height: 1.45; }
  .bp-path-card { background: var(--surface); border: 1px solid var(--border); border-radius: 14px; padding: 13px 15px; margin-bottom: 12px; }
  .bp-path-lbl { font-size: 11px; font-weight: 800; text-transform: uppercase; letter-spacing: .07em; color: var(--muted); margin-bottom: 8px; }
  .bp-path-meta { margin-top: 9px; font-size: 12px; color: var(--muted); line-height: 1.45; overflow-wrap: anywhere; }
  .bp-co-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 10px; margin-top: 8px; }
  @media (min-width: 560px) { .bp-co-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); } }
  .bp-co-card { cursor: pointer; display: flex; flex-direction: column; justify-content: space-between; gap: 6px; min-height: 66px; padding: 11px 13px; border-radius: 12px; background: var(--surface); border: 1.5px solid var(--border); font-variant-numeric: tabular-nums; transition: border-color .14s ease-out, background-color .14s ease-out, transform .12s ease-out; user-select: none; -webkit-tap-highlight-color: transparent; min-width: 0; }
  .bp-co-card:hover { border-color: rgba(52,211,153,.52); background: #151e30; }
  .bp-co-card:active { transform: scale(0.98); }
  .bp-co-card:focus-visible { outline: 2px solid var(--green); outline-offset: 2px; }
  .bp-co-card.checked { border-color: rgba(52,211,153,.84); background: rgba(52,211,153,.15); }
  .bp-co-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .bp-co-core { font-size: 13px; font-weight: 700; color: var(--muted); }
  .bp-co-card.checked .bp-co-core { color: #d1fae5; }
  .bp-co-chk { width: 22px; height: 22px; flex-shrink: 0; border-radius: 50%; display: grid; place-items: center; font-size: 12px; font-weight: 900; border: 1.5px solid #334155; color: transparent; background: #0b1220; transition: background-color .14s ease-out, border-color .14s ease-out, color .14s ease-out; }
  .bp-co-card.checked .bp-co-chk { background: var(--green); border-color: var(--green); color: #052e16; }
  .bp-co-val { font-family: Consolas, 'Cascadia Mono', monospace; font-size: 16px; font-weight: 800; color: var(--green); line-height: 1.2; }
  .bp-co-val.pos { color: var(--amber); }
  .bp-empty-card { background: var(--surface); border: 1px solid var(--border); border-radius: 14px; padding: 18px 16px; text-align: left; }
  .bp-tip-banner { margin-top: 10px; padding: 11px 13px; border-radius: 12px; background: rgba(56,189,248,.08); border: 1px solid rgba(56,189,248,.32); color: #cbd5e1; font-size: 12.5px; line-height: 1.45; min-width: 0; max-width: 100%; overflow-wrap: break-word; }
  .bp-tip-hdr { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 6px; margin-bottom: 6px; }
  .bp-tip-title { font-size: 13px; font-weight: 800; color: #e0f2fe; line-height: 1.3; }
  .bp-tip-pill { display: inline-flex; align-items: center; white-space: nowrap; flex-shrink: 0; padding: 2px 8px; border-radius: 999px; font-size: 11px; font-weight: 700; background: rgba(56,189,248,.16); border: 1px solid rgba(56,189,248,.42); color: #7dd3fc; }
  .bp-tip-path { font-family: Consolas, 'Cascadia Mono', monospace; font-size: 11.5px; color: #bae6fd; background: rgba(11,18,32,.75); border: 1px solid rgba(51,65,85,.8); border-radius: 8px; padding: 5px 8px; margin: 5px 0; overflow-wrap: anywhere; word-break: normal; }
  .bp-tip-desc { font-size: 12px; color: var(--muted); line-height: 1.42; }
  .bp-finish-bar { margin-top: 14px; padding: 14px 16px; border-radius: 14px; background: var(--surface); border: 1.5px solid var(--border); color: #cbd5e1; transition: background-color .18s ease-out, border-color .18s ease-out; }
  .bp-finish-title { font-size: 14.5px; font-weight: 800; color: #f1f5f9; display: flex; flex-wrap: wrap; align-items: center; gap: 6px; line-height: 1.35; }
  .bp-finish-sub { font-size: 12.5px; color: var(--muted); margin-top: 4px; line-height: 1.4; }
  .bp-finish-bar.done { background: linear-gradient(135deg, rgba(16,185,129,.26), rgba(52,211,153,.16)); border-color: rgba(52,211,153,.88); box-shadow: 0 0 0 1px rgba(52,211,153,.28); }
  .bp-finish-bar.done .bp-finish-title { color: #ecfdf5; }
  .bp-finish-bar.done .bp-finish-sub { color: #a7f3d0; }
  @media (prefers-reduced-motion: reduce) {
    .bp-step, .bp-co-card, .bp-finish-bar, .bp-mode-btn, .bp-num, .bp-status, .bp-co-chk, .bp-progress-pill { transition: none !important; }
  }
  @media (max-width: 640px) {
    .hero-top { flex-direction: column; align-items: stretch; gap: 10px; }
    .hero-title-wrap { flex: 0 0 auto; min-width: 0; width: 100%; flex-direction: column; align-items: flex-start; gap: 3px; }
    .hero-controls { width: 100%; justify-content: space-between; gap: 6px; }
    .sync-strip { gap: 6px; min-width: 0; }
    .sync-pill { width: 124px; padding: 0 9px; font-size: 11px; }
    .pull-ring-btn { width: 54px; min-width: 54px; padding: 0 10px; }
    #heroStopBtn, #heroResumeBtn, #heroBiosGuideBtn { padding: 0 10px; font-size: 11.5px; }
    .brand { width: 100%; }
    .hw-spec-bar { order: 2; width: 100%; flex-direction: column; align-items: stretch; gap: 6px; padding: 8px 10px; }
    .hw-item + .hw-item { padding-left: 0; border-left: none; padding-top: 6px; border-top: 1px solid rgba(36,50,74,.75); }
    .view-switch { order: 3; width: 100%; }
    .badges { order: 4; width: 100%; }
  }
  @media (max-width: 600px) {
    .shell { padding: 12px 12px 28px; }
    .card { padding: 13px 14px; border-radius: 12px; }
    h1 { font-size: 18px; }
    .topbar { gap: 10px; padding-bottom: 14px; margin-bottom: 14px; }
    .vf-preview-box { padding: 10px 11px; }
    .vf-controls .btn { padding: 6px 9px; font-size: 11.5px; }
    .view-switch { width: 100%; }
    .view-tab { flex: 1; justify-content: center; min-height: 44px; font-size: 12.5px; padding: 6px 8px; }
  }
</style>
</head>
<body data-initial-view="dashboard">
<div class="shell">
  <div class="topbar">
    <div class="brand">
      <div class="logo" aria-label="Undervolty">
        <svg viewBox="0 0 64 64" width="40" height="40" aria-hidden="true" focusable="false">
          <defs>
            <linearGradient id="uvLogoBg" x1="0" y1="0" x2="1" y2="1">
              <stop offset="0%" stop-color="#141e30" />
              <stop offset="100%" stop-color="#0b0f17" />
            </linearGradient>
            <linearGradient id="uvLogoBolt" x1="0" y1="0.14" x2="0" y2="0.86">
              <stop offset="0%" stop-color="#ffffff" />
              <stop offset="100%" stop-color="#38bdf8" />
            </linearGradient>
          </defs>
          <rect x="2" y="2" width="60" height="60" rx="15" fill="url(#uvLogoBg)" stroke="#38bdf8" stroke-opacity="0.78" stroke-width="2.6" />
          <polygon points="36.5,9 17.3,34.6 31.4,34.6 26.9,55 47.4,28.2 33.3,28.2" fill="url(#uvLogoBolt)" />
        </svg>
      </div>
      <div>
        <div class="brand-title-row">
          <h1>Undervolty</h1>
          <span class="brand-chip">AM5 Control Center</span>
        </div>
      </div>
    </div>
    <div class="hw-spec-bar" id="hwLine">
      <div class="hw-item">
        <span class="hw-k">SYSTEM</span>
        <span class="hw-v">Connecting to Undervolty host...</span>
      </div>
    </div>
    <div class="view-switch" role="tablist" aria-label="View Mode">
      <a class="view-tab active" id="navTabDashboard" href="/" onclick="return onViewTabClick(event, 'dashboard')">Control Center</a>
      <a class="view-tab gpu-pill" id="navTabGpu" href="/?view=gpu" onclick="return onViewTabClick(event, 'gpu')">GPU</a>
      <a class="view-tab bios-pill" id="navTabBios" href="/?view=bios" onclick="return onViewTabClick(event, 'bios')">BIOS Guide</a>
    </div>
    <div class="badges">
      <span class="badge" id="statusBadge"><span class="pulse"></span>Connecting...</span>
      <span class="badge" id="profileBadge">Profile: —</span>
      <span class="badge x3d" id="x3dBadge" style="display:none;">X3D Auto Cap</span>
      <span class="badge" id="lanBadge" style="display:none;color:var(--accent);border-color:rgba(56,189,248,.4);"></span>
      <a class="btn" id="staticReportBtn" href="/report" target="_blank" style="display:none;">Open Static Report</a>
      <button class="btn" id="pausePollBtn" onclick="togglePolling()">Pause Live Refresh</button>
    </div>
  </div>

  <section id="biosPocketView" data-bp-mode="prep" data-save-key="F10" aria-label="BIOS Pocket Guide">
    <div class="bp-hero">
      <div class="bp-hero-top">
        <h2>BIOS Pocket Guide</h2>
        <span class="badge warn" id="bpReadinessBadge">Before Tuning</span>
      </div>
      <div class="bp-hw-bar" id="biosPocketHardware"><!--BIOS_POCKET_HW_SLOT--></div>
      <div class="bp-offline-note" id="bpOfflineNote">Stays open on your phone while your PC restarts &mdash; tap any card to check it off.</div>
    </div>

    <div class="bp-enter-card" id="bpHowToEnterCard">
      <div class="bp-enter-hdr">
        <span class="bp-enter-title">How to Open BIOS</span>
        <span class="badge" id="bpBoardVendorBadge"><!--BIOS_POCKET_VENDOR_SLOT--></span>
      </div>
      <div class="bp-enter-pills" id="bpHowToEnterPills"><!--BIOS_POCKET_ENTER_SLOT--></div>
    </div>

    <div class="bp-mode-switch" id="bpModeSwitch" role="tablist" aria-label="BIOS Guide Step">
      <button class="bp-mode-btn active" id="bpModePrepBtn" type="button" role="tab" aria-selected="true" data-bp-mode="prep" onclick="setPocketMode('prep', true)">
        <span class="bp-mode-title">1. Before Tuning</span>
        <span class="bp-mode-sub">BIOS Prep</span>
      </button>
      <button class="bp-mode-btn" id="bpModeFinalBtn" type="button" role="tab" aria-selected="false" data-bp-mode="final" onclick="setPocketMode('final', true)">
        <span class="bp-mode-title">2. Enter Final Undervolt</span>
        <span class="bp-mode-sub" id="bpModeFinalSub">After Tune</span>
      </button>
    </div>

    <div class="bp-panel" id="bpPrepPanel" role="tabpanel" aria-labelledby="bpModePrepBtn">
      <div class="bp-sec-hdr">
        <span class="bp-progress-pill" id="bpPrepCounter"><!--BIOS_POCKET_PREP_COUNTER_SLOT--></span>
        <button class="btn" type="button" style="padding:5px 11px;font-size:12px;" onclick="resetPocketModeChecks('prep')">Reset</button>
      </div>
      <div id="biosPocketChecklist"><!--BIOS_POCKET_STEPS_SLOT--></div>
      <div class="bp-tip-banner" id="bpWatchdogTip"><!--BIOS_POCKET_WATCHDOG_SLOT--></div>
      <div class="bp-finish-bar" id="bpPrepFinishBar">
        <div class="bp-finish-title" id="bpPrepFinishTitle"><!--BIOS_POCKET_PREP_FINISH_SLOT--></div>
        <div class="bp-finish-sub" id="bpPrepFinishSub">Tap each card above as you set it in BIOS.</div>
      </div>
    </div>

    <div class="bp-panel bp-no-final" id="bpFinalPanel" role="tabpanel" aria-labelledby="bpModeFinalBtn">
      <div class="bp-path-card" id="bpFinalPathCard">
        <div class="bp-path-lbl">Curve Optimizer Path</div>
        <div class="bp-crumbs" id="bpFinalBreadcrumbs" style="margin-bottom:0;"><!--BIOS_POCKET_CO_PATH_SLOT--></div>
        <div class="bp-path-meta" id="bpPboLine" style="display:none;"></div>
      </div>

      <div class="bp-sec-hdr" id="bpFinalActionRow">
        <span class="bp-progress-pill" id="bpFinalCounter"><!--BIOS_POCKET_FINAL_COUNTER_SLOT--></span>
        <span style="display:inline-flex;align-items:center;gap:6px;flex-wrap:wrap;">
          <button class="btn primary" type="button" id="bpCopyBiosBtn" style="padding:5px 11px;font-size:12px;display:none;" onclick="copyBiosCheatSheet()">Copy Values</button>
          <button class="btn" type="button" style="padding:5px 11px;font-size:12px;" onclick="resetPocketModeChecks('final')">Reset</button>
        </span>
      </div>

      <div class="bp-co-grid" id="bpFinalCoGrid"><!--BIOS_POCKET_CO_SLOT--></div>

      <div class="bp-empty-card" id="bpFinalEmptyCard">
        <div style="font-size:15px;font-weight:800;color:#f8fafc;margin-bottom:5px;">No finished tune yet</div>
        <div class="subtitle" style="margin-bottom:12px;line-height:1.5;">Complete <strong>1. Before Tuning</strong> first, then run Undervolty in Windows. Your per-core BIOS values appear here automatically once your tune finishes.</div>
        <button class="btn primary" type="button" onclick="setPocketMode('prep', true)">Go to 1. Before Tuning</button>
      </div>

      <div class="bp-finish-bar" id="bpFinalFinishBar">
        <div class="bp-finish-title" id="bpFinalFinishTitle"><!--BIOS_POCKET_FINAL_FINISH_SLOT--></div>
        <div class="bp-finish-sub" id="bpFinalFinishSub">Tap each core after typing it in BIOS so you never lose your place.</div>
      </div>
    </div>
  </section>

  <section id="gpuView" aria-label="Automated GPU Undervolt Finder">
    <div class="gpu-kpis">
      <div class="gpu-kpi">
        <div class="gpu-kpi-lbl">CORE V/F CURVE</div>
        <div class="gpu-kpi-val" id="gpuHeroCore">0 MHz</div>
        <div class="gpu-kpi-sub" id="gpuHeroCoreSub">Probing NVIDIA NVML v1...</div>
      </div>
      <div class="gpu-kpi green">
        <div class="gpu-kpi-lbl">VOLTAGE &amp; POWER</div>
        <div class="gpu-kpi-val" id="gpuHeroVolt">— mV · — W</div>
        <div class="gpu-kpi-sub" id="gpuHeroVoltSub">Live NVAPI core mV + NVML</div>
      </div>
      <div class="gpu-kpi purple">
        <div class="gpu-kpi-lbl">GDDR7 MEMORY</div>
        <div class="gpu-kpi-val" id="gpuHeroMem">+0 MHz</div>
        <div class="gpu-kpi-sub" id="gpuHeroMemSub">Bandwidth-knee sweep ready</div>
      </div>
      <div class="gpu-kpi amber">
        <div class="gpu-kpi-lbl">STOCK vs TUNED</div>
        <div class="gpu-kpi-val" id="gpuHeroAb">Ready</div>
        <div class="gpu-kpi-sub" id="gpuHeroAbSub">Zero MSI Afterburner</div>
      </div>
    </div>

    <div class="card" style="margin-bottom:14px;">
      <div class="gpu-row-bar" style="margin-bottom:10px;justify-content:space-between;">
        <div class="gpu-row-bar">
          <span class="gpu-row-lbl">Tuning Goal</span>
          <button type="button" class="gpu-pill-btn active" id="gpuGoalSweetSpot" onclick="setGpuGoal('SweetSpot')">Sweet-Spot Undervolt</button>
          <button type="button" class="gpu-pill-btn green" id="gpuGoalQuiet" onclick="setGpuGoal('Quiet')">Quiet / Max Efficiency</button>
          <button type="button" class="gpu-pill-btn purple" id="gpuGoalMaxFps" onclick="setGpuGoal('MaxFps')">Max FPS Overclock</button>
        </div>
        <span class="badge" id="gpuHwChip">Detecting GPU...</span>
      </div>
      <div class="gpu-row-bar" style="justify-content:space-between;">
        <div class="gpu-row-bar">
          <span class="gpu-row-lbl">Safety Margin</span>
          <button type="button" class="gpu-pill-btn" id="gpuMargin0" onclick="setGpuMargin(0, false)">+0 Exact</button>
          <button type="button" class="gpu-pill-btn active" id="gpuMargin15" onclick="setGpuMargin(-15, false)">-15 MHz Safer</button>
          <button type="button" class="gpu-pill-btn" id="gpuMargin30" onclick="setGpuMargin(-30, false)">-30 MHz Extra Safe</button>
          <button type="button" class="gpu-pill-btn amber" id="gpuMarginStock" onclick="setGpuMargin(0, true)">Stock 0 (Pause)</button>
        </div>
        <span class="subtitle" id="gpuGoalDesc">100% stock boost at min mV &amp; W + GDDR7 knee</span>
      </div>
    </div>

    <div class="card" id="gpuSmartCard" style="margin-bottom:14px;">
      <div class="gpu-smart-hdr">
        <div class="gpu-smart-title">
          <h2 style="margin:0;font-size:15.5px;">Smart Auto-Pilot</h2>
          <span class="badge" id="gpuSmartBadge">OFF</span>
          <span class="subtitle">Anti-cheat-safe NVML + Top-4 CPU load · Zero DLL injection</span>
        </div>
        <button type="button" class="btn" id="gpuSmartToggleBtn" onclick="onGpuSmartToggle()">Smart Auto-Pilot: OFF</button>
      </div>
      <div class="gpu-smart-telemetry" id="gpuSmartTelemetry">Automatically switches Quiet (idle / CPU-bound) ↔ Sweet-Spot (balanced / local AI GDDR7) ↔ Max FPS (4K / RT GPU-bound) with zero UAC popups.</div>
      <div class="gpu-smart-grid">
        <div class="gpu-smart-field">
          <label for="gpuSmartQuietSel">Idle &amp; CPU-Bound Tier</label>
          <select id="gpuSmartQuietSel" class="gpu-smart-select" onchange="markGpuSmartDirty()"></select>
        </div>
        <div class="gpu-smart-field">
          <label for="gpuSmartSweetSel">Balanced &amp; Local AI Tier</label>
          <select id="gpuSmartSweetSel" class="gpu-smart-select" onchange="markGpuSmartDirty()"></select>
        </div>
        <div class="gpu-smart-field">
          <label for="gpuSmartMaxSel">GPU-Bound 4K / RT Tier</label>
          <select id="gpuSmartMaxSel" class="gpu-smart-select" onchange="markGpuSmartDirty()"></select>
        </div>
      </div>
      <div class="gpu-smart-rules-row">
        <input id="gpuSmartRuleExe" class="gpu-smart-input" type="text" placeholder="Pin .exe (e.g. cs2.exe or Cyberpunk2077.exe)" maxlength="84" aria-label="Pin executable name" />
        <select id="gpuSmartRuleTier" class="gpu-smart-select" aria-label="Pinned tier">
          <option value="Quiet">Pin -> Quiet</option>
          <option value="SweetSpot">Pin -> Sweet-Spot</option>
          <option value="MaxFps">Pin -> Max FPS</option>
          <option value="Stock">Pin -> Stock</option>
        </select>
        <button type="button" class="btn" id="gpuSmartAddRuleBtn" onclick="onGpuSmartAddRule()">Add Pin</button>
        <button type="button" class="btn primary" id="gpuSmartSaveCfgBtn" onclick="onGpuSmartSaveConfig()">Save Rules</button>
      </div>
      <div class="gpu-smart-chips" id="gpuSmartRuleChips"></div>
    </div>

    <div class="gpu-split">
      <div class="card">
        <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;margin-bottom:10px;">
          <h2 style="margin:0;font-size:15.5px;">Automated 5-Phase GPU Undervolt Finder</h2>
          <span class="subtitle">Built-in CUDA + Tensor + Vulkan RT + D3D11 · Zero Afterburner</span>
        </div>
        <div class="gpu-row-bar" style="margin-bottom:6px;">
          <button type="button" class="gpu-pill-btn" id="gpuProfQuick" onclick="setGpuProfile('Quick')">Quick (~4m)</button>
          <button type="button" class="gpu-pill-btn active" id="gpuProfStandard" onclick="setGpuProfile('Standard')">Standard (~12m)</button>
          <button type="button" class="gpu-pill-btn" id="gpuProfOvernight" onclick="setGpuProfile('Overnight')">Overnight (~45m)</button>
          <button type="button" class="btn primary" id="gpuStartStopBtn" onclick="onGpuStartStop()">Start GPU Finder</button>
        </div>
        <div class="gpu-phases">
          <div class="gpu-phase-chip" id="gpuPhase0">P0 Stock</div>
          <div class="gpu-phase-chip" id="gpuPhase1">P1 V/F Sweep</div>
          <div class="gpu-phase-chip" id="gpuPhase2">P2 Transients</div>
          <div class="gpu-phase-chip" id="gpuPhase3">P3 GDDR7 Knee</div>
          <div class="gpu-phase-chip" id="gpuPhase4">P4 Soak &amp; A/B</div>
        </div>
        <div class="gpu-prog-track"><div class="gpu-prog-fill" id="gpuProgFill"></div></div>
        <div class="subtitle" id="gpuStageLabel" style="margin-bottom:10px;color:#cbd5e1;">Ready — select goal preset and click Start GPU Finder.</div>
        <div class="gpu-log-box" id="gpuLogBox">P0 Stock Baseline -> P1 Core V/F Sweep (+45/+30/+15 MHz, zero-reboot TDR recovery) -> P2 P8&lt;-&gt;P0 Transient Gate -> P3 GDDR7 BW Knee -> P4 Safety Margin &amp; A/B</div>
      </div>

      <div class="card">
        <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;margin-bottom:8px;">
          <h2 style="margin:0;font-size:15.5px;">Manual Fine-Tune</h2>
          <div style="display:inline-flex;flex-wrap:wrap;align-items:center;gap:6px;max-width:100%;">
            <select id="gpuProfileSelect" aria-label="Load saved GPU profile" onchange="onGpuLoadSelectedProfile()" style="display:none;max-width:185px;padding:4px 8px;border-radius:7px;border:1px solid var(--border);background:#0c1322;color:var(--text);font-size:11.5px;font-weight:600;"></select>
            <span class="badge" id="gpuSavedCountBadge">0 saved</span>
          </div>
        </div>
        <div class="gpu-stepper-row">
          <span class="gpu-stepper-lbl">Core V/F Offset</span>
          <div class="gpu-stepper-ctrl">
            <button type="button" class="btn" style="padding:4px 9px;" onclick="nudgeGpu('core', -15)">-15</button>
            <span class="gpu-stepper-val" id="gpuValCore">+0 MHz</span>
            <button type="button" class="btn" style="padding:4px 9px;" onclick="nudgeGpu('core', 15)">+15</button>
          </div>
        </div>
        <div class="gpu-stepper-row">
          <span class="gpu-stepper-lbl">Max Boost Cap</span>
          <div class="gpu-stepper-ctrl">
            <button type="button" class="btn" style="padding:4px 8px;" onclick="toggleGpuCapUnlock()">Auto</button>
            <button type="button" class="btn" style="padding:4px 9px;" onclick="nudgeGpu('cap', -30)">-30</button>
            <span class="gpu-stepper-val" id="gpuValCap">Unlocked</span>
            <button type="button" class="btn" style="padding:4px 9px;" onclick="nudgeGpu('cap', 30)">+30</button>
          </div>
        </div>
        <div class="gpu-stepper-row">
          <span class="gpu-stepper-lbl">GDDR7 Mem Offset</span>
          <div class="gpu-stepper-ctrl">
            <button type="button" class="btn" style="padding:4px 8px;" onclick="nudgeGpu('mem', -250)">-250</button>
            <span class="gpu-stepper-val" id="gpuValMem">+0 MHz</span>
            <button type="button" class="btn" style="padding:4px 8px;" onclick="nudgeGpu('mem', 250)">+250</button>
          </div>
        </div>
        <div class="gpu-stepper-row">
          <span class="gpu-stepper-lbl">Power Ceiling</span>
          <div class="gpu-stepper-ctrl">
            <button type="button" class="btn" style="padding:4px 8px;" onclick="nudgeGpu('power', -10)">-10W</button>
            <span class="gpu-stepper-val" id="gpuValPower">360 W</span>
            <button type="button" class="btn" style="padding:4px 8px;" onclick="nudgeGpu('power', 10)">+10W</button>
          </div>
        </div>
        <div class="gpu-ab-box" id="gpuAbSummary">Run Automated Discovery to benchmark Stock vs Tuned MHz, mV, Watts, °C, and % Perf.</div>
      </div>
    </div>

    <div class="card">
      <div class="gpu-footer-bar">
        <div class="gpu-footer-actions">
          <button type="button" class="btn primary" id="gpuApplyBtn" onclick="onGpuApply()">Apply to GPU</button>
          <button type="button" class="btn" id="gpuStartupBtn" onclick="onGpuStartupToggle()">Apply GPU on Startup: OFF</button>
          <button type="button" class="btn" id="gpuSaveBtn" onclick="onGpuSave()">Save .uvgpu.json</button>
          <button type="button" class="btn" id="gpuResetBtn" onclick="onGpuReset()">Reset to Stock</button>
        </div>
        <span class="subtitle" id="gpuFooterStatus">Zero Afterburner · NVML v1 (0x01000018) + NVAPI core mV</span>
      </div>
    </div>
  </section>

  <div id="dashboardView">

  <div class="alert-cpuswap" id="cpuMismatchBox"></div>
  <div class="alert-postcrash" id="postCrashBox"></div>
  <div class="alert-abort" id="abortBox"></div>

  <div id="adaptiveStack" class="adaptive-stack">
  <div class="card progress-box" id="heroProgressCard">
    <div class="hero-top">
      <div class="hero-title-wrap">
        <strong id="phaseTitle" style="font-size:15.5px;">Waiting for telemetry...</strong>
        <span class="subtitle" id="syncStageMeta"></span>
      </div>
      <div class="hero-controls">
        <div class="sync-strip" id="syncStrip">
          <span class="sync-pill syncing" id="syncPill">
            <span class="sync-dot" id="syncDot"></span>
            <span id="syncText">Connecting...</span>
          </span>
          <button class="pull-ring-btn" id="pullNowBtn" type="button" onclick="manualPullNow()" aria-label="Pull live status now">
            <svg class="pull-ring-svg" id="pullRingSvg" aria-hidden="true" focusable="false">
              <rect class="pull-ring-track" id="pullRingTrack" pathLength="100" x="1.25" y="1.25" width="58" height="29" rx="14.5" ry="14.5"></rect>
              <rect class="pull-ring-prog" id="pullRingProg" pathLength="100" x="1.25" y="1.25" width="58" height="29" rx="14.5" ry="14.5"></rect>
            </svg>
            <span class="pull-ring-label" id="pullNowLabel">Pull</span>
          </button>
        </div>
        <button class="btn warn" id="heroStopBtn" type="button" style="display:none;" title="Safely pauses the run at stock CO=0 — all progress is saved and you can resume later" onclick="stopRun()">&#x23F8; Pause Run</button>
        <button class="btn primary" id="heroResumeBtn" type="button" style="display:none;" onclick="quickResumeRun()">&#x25B6; Resume Run</button>
        <button class="btn primary" id="heroBiosGuideBtn" type="button" style="display:none;" onclick="setActiveView('bios', true)">BIOS Guide</button>
      </div>
    </div>
    <div class="progress-row">
      <span id="heroElapsedLabel">Ready</span>
      <span id="etaLabel">0% &bull; ETA: Ready</span>
    </div>
    <div class="bar-bg"><div class="bar-fill" id="progressFill"></div></div>
    <div class="hero-vitals" id="heroVitals">
      <div class="vital-pill"><div class="vital-lbl">CPU Temp</div><div class="vital-val" id="vitalTemp">&mdash;</div></div>
      <div class="vital-pill"><div class="vital-lbl">Effective Clock</div><div class="vital-val" id="vitalClock">&mdash;</div></div>
      <div class="vital-pill"><div class="vital-lbl">Active Core / CO</div><div class="vital-val" id="vitalCore">&mdash;</div></div>
      <div class="vital-pill"><div class="vital-lbl">Reboots / Errors</div><div class="vital-val" id="vitalHealth">0 / 0</div></div>
    </div>
    <div class="toast" id="heroToast"></div>
  </div>

  <div class="card next-card" id="nextStepsCard">
    <h2>
      <span>Run Complete &mdash; Choose How to Keep Your Verified Undervolt</span>
      <span class="badge ok" id="nextStepsProfileBadge">Verified Tune Ready</span>
    </h2>
    <div class="subtitle" style="margin-bottom:12px;">
      During discovery, Undervolty applied offsets temporarily in Windows so crashes safely reset to stock. Pick <strong>Option A</strong> (1-click automatic Windows boot apply) or <strong>Option B</strong> (enter permanently in UEFI BIOS &mdash; zero background tasks).
    </div>
    <div class="next-grid">
      <div class="path-box">
        <h3>
          <span>Option A: 1-Click Windows Boot Auto-Apply</span>
          <span class="badge" id="bootAutoBadge">Checking...</span>
        </h3>
        <div class="subtitle" style="margin-bottom:10px;">
          Easiest option (and required on locked A620 / OEM boards with no BIOS Curve Optimizer menu). Silently applies your verified per-core CO &amp; thermal cap at every Windows startup with a <strong>3-minute anti-bootloop guard</strong>.
        </div>
        <div class="actions">
          <button class="btn primary" id="bootInstallBtn" onclick="toggleBootProfile('install')">Enable Auto-Apply on Windows Boot</button>
          <button class="btn danger" id="bootUninstallBtn" onclick="toggleBootProfile('uninstall')" style="display:none;">Disable Boot Auto-Apply</button>
        </div>
        <div class="subtitle" id="bootGuardDetail" style="margin-top:8px;"></div>
        <div style="margin-top:12px;padding-top:10px;border-top:1px solid var(--border);">
          <div style="font-size:12.5px;font-weight:700;color:#e2e8f0;">Non-Destructive Safety Margin Dial <span class="badge" id="safetyDialBadge" style="margin-left:6px;">+0 Exact</span></div>
          <div class="subtitle" style="margin-top:2px;">Add +1 to +5 extra stability headroom across all cores instantly (clamps at CO=0; preserves discovered limits).</div>
          <div class="dial-row" id="safetyDialPills">
            <button class="dial-pill" data-add="0" onclick="applySafetyDial(0)">+0 Exact</button>
            <button class="dial-pill" data-add="1" onclick="applySafetyDial(1)">+1</button>
            <button class="dial-pill" data-add="2" onclick="applySafetyDial(2)">+2 Safer</button>
            <button class="dial-pill" data-add="3" onclick="applySafetyDial(3)">+3</button>
            <button class="dial-pill" data-add="5" onclick="applySafetyDial(5)">+5</button>
            <button class="dial-pill stock" onclick="pauseAtStockNow()">Pause at Stock (0)</button>
          </div>
        </div>
        <div class="toast" id="bootToast"></div>
      </div>
      <div class="path-box">
        <h3>
          <span id="biosPathTitle">Option B: Permanent UEFI BIOS Entry</span>
          <span style="display:inline-flex;flex-wrap:wrap;gap:6px;">
            <button class="btn" style="padding:4px 10px;font-size:11.5px;" onclick="setActiveView('bios', true)">BIOS Pocket Guide</button>
            <button class="btn" style="padding:4px 10px;font-size:11.5px;" onclick="copyBiosCheatSheet()">Copy BIOS Values</button>
          </span>
        </h3>
        <div class="bios-flex">
          <div style="flex:1;min-width:min(100%, 220px);">
            <div class="subtitle" id="biosMenuNote"></div>
            <ol id="biosStepsList"></ol>
            <div class="co-chips" id="biosCoChips"></div>
          </div>
          <div class="bios-qr-box" id="biosQrWrap" style="display:none;">
            <div id="biosQrSvgBox"></div>
            <div class="bios-qr-cap"><strong>Scan with Phone</strong><br/>Opens interactive iOS/Android BIOS checklist!</div>
          </div>
        </div>
      </div>
    </div>
  </div>

  <div class="kpis" id="kpiGrid"></div>

  <div class="card" id="launchControlCard">
    <h2>
      <span id="controlTitle">Launch &amp; Run Control</span>
      <span class="subtitle" id="controlSub">Loopback-only elevated launcher &bull; Zero AutoLogon needed</span>
    </h2>
    <div class="launch-collapse-bar" id="launchCollapsedBar">
      <span>Run in progress &mdash; launch controls minimized while tuning.</span>
      <button class="btn" type="button" id="launchExpandBtn" style="padding:4px 11px;font-size:12px;" onclick="toggleLaunchCollapse()">Expand Launch Controls</button>
    </div>
    <div id="launchControlBody">
    <div class="ram-strip" id="ramAdvisoryStrip"></div>
    <div class="profiles" id="profileCards">
      <div class="prof-opt" data-profile="Express" onclick="selectProfile('Express')">
        <div class="prof-name">Express <span class="prof-live-tag">RUNNING NOW</span><span class="prof-done-tag">Completed</span><span class="prof-next-tag">Next Step</span></div>
        <div class="prof-time">~30 minutes</div>
        <div class="prof-desc">Fast CO + PBO discovery (+2 buffer)</div>
      </div>
      <div class="prof-opt" data-profile="Standard" onclick="selectProfile('Standard')">
        <div class="prof-name">Standard (Recommended) <span class="prof-live-tag">RUNNING NOW</span><span class="prof-done-tag">Completed</span><span class="prof-next-tag">Next Step</span></div>
        <div class="prof-time">~2 - 2.5 hours</div>
        <div class="prof-desc">Daily-driver validation (+2 buffer)</div>
      </div>
      <div class="prof-opt" data-profile="Overnight" onclick="selectProfile('Overnight')">
        <div class="prof-name">Overnight <span class="prof-live-tag">RUNNING NOW</span><span class="prof-done-tag">Completed</span><span class="prof-next-tag">Next Step</span></div>
        <div class="prof-time">~8 - 10 hours</div>
        <div class="prof-desc">Deep multi-workload (+1 buffer)</div>
      </div>
      <div class="prof-opt" data-profile="FullWeek" onclick="selectProfile('FullWeek')">
        <div class="prof-name">FullWeek <span class="prof-live-tag">RUNNING NOW</span><span class="prof-done-tag">Completed</span><span class="prof-next-tag">Next Step</span></div>
        <div class="prof-time">~5 - 6 days</div>
        <div class="prof-desc">Enthusiast 42h soak (+1 buffer)</div>
      </div>
    </div>
    <div class="toggles" id="launchToggles">
      <label id="optUpgradeWrap" style="display:none;color:var(--green);font-weight:600;"><input type="checkbox" id="optUpgrade" checked onchange="syncUpgradeFresh('upgrade')" /> Build on completed <span id="upgSrcName">Express</span> tune (<code>-UpgradeFromPrevious</code>, skips Phases 0-3!)</label>
      <label id="optSmartVfWrap" style="color:#a7f3d0;font-weight:600;"><input type="checkbox" id="optSmartVfSeed" checked /> Use Smart V/F Seed (learns per-core V/F curve from prior runs)</label>
      <label><input type="checkbox" id="optFresh" onchange="syncUpgradeFresh('fresh')" /> Start Fresh (<code>-Fresh</code>, archives old state)</label>
      <label><input type="checkbox" id="optCb" /> Include Cinebench 2024 (desktop only; auto-skipped in Session 0)</label>
      <label id="optRefineWrap"><input type="checkbox" id="optRefine" /> Refine from current BIOS CO (<code>-StartFromCurrentCo</code>)</label>
    </div>
    <div class="actions">
      <button class="btn primary" id="launchBtn" onclick="launchRun()">Launch Elevated Run (Standard)</button>
      <button class="btn warn" id="stopBtn" title="Safely pauses the run at stock CO=0 — all progress is saved and you can resume later" onclick="stopRun()">&#x23F8; Pause Active Run</button>
      <span class="subtitle" id="runStateHint"></span>
    </div>
    <div class="toast" id="actionToast"></div>
    </div>
  </div>

  <div class="card" id="am5UnlocksWebCard">
    <h2>
      <span>Hardware Check &amp; AM5 Unlocks</span>
      <button class="btn" type="button" style="padding:4px 10px;font-size:12px;" onclick="setActiveView('bios', true)">Open BIOS Pocket Guide</button>
    </h2>
    <div class="am5-unlocks-stack" id="am5UnlocksWebList"></div>
  </div>

  <div class="card vf-card" id="siliconVfCard">
    <h2>
      <span>Silicon V/F Memory &amp; BCLK2 Sweet-Spot Predictor</span>
      <span class="badge" id="vfHistoryBadge">Cold Start &mdash; First Run Learns Your Chip</span>
    </h2>
    <div class="subtitle" id="vfColdStartHint">
      Complete your first tuning run on this CPU to learn its per-core voltage/frequency curve, unlock Smart V/F Seeding, and solve your Zero-CO BCLK2 Sweet Spot.
    </div>
    <div id="vfLearnedWrap" style="display:none;">
      <div class="vf-stats" id="vfStatsGrid">
        <div class="vf-stat">
          <div class="vf-stat-lbl">Zero-CO Sweet Spot</div>
          <div class="vf-stat-val" id="vfSweetWeakVal" style="color:var(--green);">Sweet Spot: —</div>
          <div class="vf-stat-sub">Highest BCLK where every core stays &le; 0 CO</div>
        </div>
        <div class="vf-stat">
          <div class="vf-stat-lbl">Mean Zero-CO Balance</div>
          <div class="vf-stat-val" id="vfSweetMeanVal" style="color:var(--accent);">Mean 0 CO: —</div>
          <div class="vf-stat-sub">Chip-wide average CO crosses 0</div>
        </div>
        <div class="vf-stat">
          <div class="vf-stat-lbl">+15 CO Voltage Wall</div>
          <div class="vf-stat-val" id="vfCeilingVal" style="color:var(--amber);">+15 Ceiling: —</div>
          <div class="vf-stat-sub">First core exceeds +15 CO SMU ceiling</div>
        </div>
      </div>
      <div class="vf-callout" id="vfCoreCallout"></div>
      <div class="vf-preview-box">
        <div class="vf-preview-head">
          <div>
            <strong style="font-size:13.5px;">Interactive Target BCLK Preview: <span class="mono" id="vfPreviewBclkLabel" style="color:var(--accent);">100.00 MHz</span></strong>
          </div>
          <div class="vf-preview-meta">
            <span class="badge run" id="vfPeakFmaxBadge" style="display:none;">~— MHz Peak</span>
            <span class="badge" id="vfAvgCoBadge">Avg: —</span>
            <span class="badge" id="vfConfBadge">Confidence: —</span>
          </div>
        </div>
        <div class="vf-controls">
          <button class="btn" type="button" id="vfBtnMinus" onclick="stepVfPreviewBclk(-0.25)">-0.25</button>
          <button class="btn" type="button" id="vfBtnLive" onclick="jumpVfPreviewLive()">Live BCLK</button>
          <button class="btn" type="button" id="vfBtnPlus" onclick="stepVfPreviewBclk(0.25)">+0.25</button>
          <button class="btn primary" type="button" id="vfBtnSweet" onclick="jumpVfPreviewSweetSpot()">Jump to Sweet Spot</button>
        </div>
        <div class="vf-slider-row">
          <input class="vf-slider" type="range" id="vfBclkSlider" min="100.0" max="106.0" step="0.25" value="100.0" oninput="onVfSliderInput(this.value)" />
          <div class="vf-slider-ticks">
            <span>100.0 MHz</span>
            <span>102.0</span>
            <span>104.0</span>
            <span>106.0 MHz</span>
          </div>
        </div>
        <div class="vf-warn" id="vfCeilingWarn"></div>
        <div class="vf-core-grid" id="vfCorePills"></div>
      </div>
    </div>
  </div>

  <div class="card sl-panel" id="siliconLotteryCard">
    <h2>
      <span>Silicon Lottery Rank &amp; Anonymous AM5 Analytics</span>
      <span class="badge" id="telemConsentBadge">Opt-In Required (Off)</span>
    </h2>
    <div id="slRankBody" class="subtitle" style="margin-bottom:12px;">
      Opt in to share 100% anonymous CPU tuning stats (model, per-core CO, stage temps &mdash; zero usernames, hostnames, serials, or IPs) and unlock your live <strong>Silicon Lottery Percentile</strong> against the AM5 community.
    </div>
    <div class="actions" id="slActions">
      <button class="btn primary" id="slSubmitBtn" onclick="submitTelemetry(true)">Opt-In &amp; Check My Silicon Lottery Rank</button>
      <button class="btn" id="slPreviewBtn" onclick="toggleTelemetryPreview()">Preview Exact Anonymous JSON</button>
      <a class="btn" id="slPublicStatsLink" href="https://undervolty-api.undervolty.workers.dev/stats" target="_blank" rel="noopener noreferrer">Public Community Stats</a>
      <button class="btn" id="slOptOutBtn" onclick="setTelemetryConsent(false)" style="display:none;">Opt-Out / Disable</button>
    </div>
    <div class="toast" id="slToast"></div>
    <pre class="json-preview" id="slJsonPreview"></pre>
  </div>

  <div class="grid-equal" id="chartsGrid">
    <div class="card">
      <h2><span>Live Temperature Sparkline (Tctl)</span><span class="subtitle" id="tempLatest">—</span></h2>
      <div id="tempChart"><div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples yet.</div></div>
    </div>
    <div class="card">
      <h2><span>Effective vs Reported Clock Sparkline</span><span class="subtitle" id="clkLatest">—</span></h2>
      <div id="clkChart"><div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples yet.</div></div>
    </div>
  </div>

  <div class="card" id="coreMatrixCard">
    <h2>
      <span>Per-Core Curve Optimizer Matrix</span>
      <span class="subtitle" id="biosPathHint"></span>
    </h2>
    <div class="core-pill-strip" id="corePillStrip"></div>
    <div class="table-scroll">
      <table id="coreTable">
        <thead>
          <tr>
            <th>Core</th><th>CCD</th><th class="num">Slot</th><th class="num">CPPC</th>
            <th class="num">Rough</th><th class="num">Knee</th><th class="num">Deep</th>
            <th class="num">Combined</th><th class="num">Final CO</th><th>BIOS Entry</th>
            <th class="num">Crashes / Err</th>
          </tr>
        </thead>
        <tbody><tr><td colspan="11" style="text-align:center;color:var(--muted);padding:18px;">No active or saved run state yet.</td></tr></tbody>
      </table>
    </div>
  </div>

  <div class="card" id="benchCard" style="margin-bottom:18px;display:none;">
    <h2>
      <span>Baseline (CO=0) vs Final Benchmarks</span>
      <span class="subtitle">Run 'A/B Bench' on desktop anytime for matched Stock vs Tuned scores</span>
    </h2>
    <div class="table-scroll">
      <table id="benchTable">
        <thead>
          <tr><th>Workload</th><th class="num">Baseline (CO=0)</th><th class="num">Final Optimized</th><th class="num">Delta</th></tr>
        </thead>
        <tbody></tbody>
      </table>
    </div>
  </div>

  <div class="card" id="historyCard" style="margin-bottom:18px;display:none;">
    <h2>
      <span>Saved Local Tune History</span>
      <span class="subtitle">Archived permanently in <code>state\run_history.json</code> (never lost when starting fresh)</span>
    </h2>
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

  <div class="card" id="doctorCard">
    <h2>
      <span>AM5 Pre-Flight System Doctor</span>
      <div style="display:flex;flex-wrap:wrap;align-items:center;gap:6px;">
        <span class="badge" id="doctorScoreBadge">Score: —</span>
        <button class="btn" style="padding:4px 10px;font-size:12px;" onclick="loadDoctor(true)">Re-Run Doctor</button>
      </div>
    </h2>
    <div id="doctorList"><div class="subtitle">Loading diagnostics...</div></div>
  </div>

  <div class="card" id="eventsCard">
    <h2><span>Live Event Feed (Last 80)</span><span class="subtitle" id="eventCount">0 events</span></h2>
    <div class="event-log" id="eventLog">Waiting for events...</div>
  </div>

  <div class="secondary-divider" id="secondaryDivider"><span>Also Below &bull; Reference</span></div>
  </div>
  </div>
</div>

<script>
let activeView = 'dashboard';
let pocketMode = 'prep';
let pocketUserPickedMode = false;
let pocketSaveKey = 'F10';
let pocketCheckedMap = {};
try {
  const savedChk = localStorage.getItem('undervolty_pocket_checks_v1');
  if (savedChk) pocketCheckedMap = JSON.parse(savedChk) || {};
} catch {}
let selectedProfile = 'Standard';
let userPickedProfile = false;
let currentRunActive = false;
let isHostBrowser = true;
let latestRunStatus = 'IDLE';
let latestCompletedProfile = '';
let upgradableTargets = [];
let completedSourceProfile = '';
let pollingActive = true;
let pollTimer = null;
let pollAutoScheduled = true;
let refreshInFlight = false;
let refreshInFlightPromise = null;
let syncPillShowingFetching = false;
let lastPullRingMode = '';
let heroToastTimer = null;
let lastPullOkMs = 0;
let lastPullTimeStr = '';
let pullCount = 0;
let consecutivePullFailures = 0;
let trackedStageKey = '';
let trackedStageSinceMs = 0;
let latestSensorSummary = '';
let latestTempC = null;
let latestEffMhz = null;
let latestStateUpdatedIso = '';
let latestStartedIso = '';
let latestElapsedSec = 0;
let latestProfileEstimates = null;
let latestStageLabelStr = '';
let launchUserExpanded = false;
let adaptiveLastMode = '';
let effectiveMaxTempC = 92;
let latestBiosCheatSheet = '';
let cpuMismatchActive = false;
let liveCpuNameStr = '';
let latestUserSafetyAdd = 0;
let latestCoresSnapshot = [];
let latestStatusSnapshot = null;
let latestVfModel = null;
let vfPreviewBclk = null;
let vfUserAdjustedBclk = false;
let vfPredictSeq = 0;
let vfPredictTimer = null;

function getNextDeeperProfile(prof) {
  if (prof === 'Express') return 'Standard';
  if (prof === 'Standard' || prof === 'Quick') return 'Overnight';
  if (prof === 'Overnight') return 'FullWeek';
  return '';
}

async function toggleBootProfile(action) {
  const toastEl = document.getElementById('bootToast');
  const btn = document.getElementById(action === 'install' ? 'bootInstallBtn' : 'bootUninstallBtn');
  const prev = btn.textContent;
  btn.disabled = true;
  btn.textContent = action === 'install' ? 'Installing (approve UAC)...' : 'Removing (approve UAC)...';
  try {
    const res = await fetch('/api/boot-profile', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ action })
    });
    const data = await res.json();
    toastEl.textContent = data.message || data.error || 'Done.';
    toastEl.className = 'toast ' + (data.ok ? 'ok' : 'err');
    await refreshAll();
  } catch (err) {
    toastEl.textContent = 'Boot Auto-Apply update failed: ' + err.message;
    toastEl.className = 'toast err';
  } finally {
    btn.disabled = false;
    btn.textContent = prev;
  }
}

async function applySafetyDial(addVal, coreAdjustMap) {
  const toastEl = document.getElementById('bootToast');
  try {
    const bodyObj = { action: 'set', userSafetyAddCo: Number(addVal), reArmBoot: true };
    if (coreAdjustMap) bodyObj.coreAdjustMap = coreAdjustMap;
    const res = await fetch('/api/safety-dial', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify(bodyObj)
    });
    const data = await res.json();
    const msg = data.message || data.error || 'Updated.';
    if (toastEl) { toastEl.textContent = msg; toastEl.className = 'toast ' + (data.ok ? 'ok' : 'err'); }
    showToast(msg, !!data.ok);
    await refreshAll();
  } catch (err) {
    if (toastEl) { toastEl.textContent = 'Safety Dial failed: ' + err.message; toastEl.className = 'toast err'; }
    showToast('Safety Dial failed: ' + err.message, false);
  }
}

async function pauseAtStockNow() {
  const toastEl = document.getElementById('bootToast');
  try {
    const res = await fetch('/api/safety-dial', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ action: 'pause-stock' })
    });
    const data = await res.json();
    const msg = data.message || data.error || 'Paused at stock CO=0.';
    if (toastEl) { toastEl.textContent = msg; toastEl.className = 'toast ' + (data.ok ? 'ok' : 'err'); }
    showToast(msg, !!data.ok);
    await refreshAll();
  } catch (err) {
    showToast('Pause at stock failed: ' + err.message, false);
  }
}

async function dismissCrashAlert(reApply) {
  try {
    const res = await fetch('/api/safety-dial', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ action: 'dismiss-crash', reArmBoot: true, reApplyAfterDismiss: !!reApply })
    });
    const data = await res.json();
    showToast(data.message || data.error || 'Updated.', !!data.ok);
    await refreshAll();
  } catch (err) {
    showToast('Crash alert recovery failed: ' + err.message, false);
  }
}

async function bumpSingleCoreAndReapply(coreIdx) {
  const target = (latestCoresSnapshot || []).find(c => Number(c.logicalCore) === Number(coreIdx));
  const curAdj = target ? Number(target.userAdjustCo || 0) : 0;
  const nextAdj = Math.min(15, curAdj + 2);
  await applySafetyDial(latestUserSafetyAdd, `${coreIdx}:${nextAdj}`);
}

async function copyBiosCheatSheet() {
  if (!latestBiosCheatSheet) return;
  try {
    await navigator.clipboard.writeText(latestBiosCheatSheet);
    showToast('Copied BIOS values: ' + latestBiosCheatSheet, true);
  } catch {
    prompt('Copy BIOS values:', latestBiosCheatSheet);
  }
}

const esc = s => String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
const formatShortCpuName = raw => String(raw || '').replace(/\s+\d+-Core\s+Processor\s*$/i, '').replace(/\s+Processor\s*$/i, '').trim();
const fmtCo = v => (v === null || v === undefined) ? '—' : (v > 0 ? '+' + v : '' + v);
const pad2 = n => String(n).padStart(2, '0');
const fmtLocalTime = iso => {
  const s = String(iso || '');
  if (!s) return '';
  const d = new Date(s);
  if (isNaN(d.getTime())) return s.replace('T', ' ').slice(11, 19);
  return `${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`;
};
const fmtLocalDateTime = iso => {
  const s = String(iso || '');
  if (!s) return '';
  const d = new Date(s);
  if (isNaN(d.getTime())) return s.replace('T', ' ').slice(0, 19);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`;
};

function updateUpgradeToggleUi() {
  const canUpg = (!currentRunActive && !!selectedProfile && upgradableTargets.includes(selectedProfile) && !!completedSourceProfile);
  const wrap = document.getElementById('optUpgradeWrap');
  const chk = document.getElementById('optUpgrade');
  const freshChk = document.getElementById('optFresh');
  const refineWrap = document.getElementById('optRefineWrap');
  if (!wrap || !chk) return;
  if (canUpg) {
    document.getElementById('upgSrcName').textContent = completedSourceProfile;
    wrap.style.display = 'inline-flex';
    if (!freshChk.checked) {
      chk.checked = true;
      refineWrap.style.display = 'none';
    }
  } else {
    wrap.style.display = 'none';
    chk.checked = false;
    refineWrap.style.display = 'inline-flex';
  }
  if (!currentRunActive && isHostBrowser) {
    const lb = document.getElementById('launchBtn');
    if (!lb) return;
    if (!selectedProfile) {
      lb.disabled = true;
      lb.style.opacity = '0.5';
      lb.style.cursor = 'not-allowed';
      lb.textContent = (latestRunStatus === 'COMPLETED' && latestCompletedProfile === 'FullWeek')
        ? "FullWeek Tune Complete — Pick a Profile & Check 'Start Fresh' to Re-Run"
        : 'Select a Tuning Profile Above';
    } else if (cpuMismatchActive) {
      lb.disabled = false;
      lb.style.opacity = '1';
      lb.style.cursor = 'pointer';
      lb.textContent = 'Start Fresh ' + selectedProfile + ' Run for ' + (liveCpuNameStr || 'New CPU');
    } else if (latestRunStatus === 'COMPLETED' && !canUpg && !freshChk.checked) {
      lb.disabled = true;
      lb.style.opacity = '0.55';
      lb.style.cursor = 'not-allowed';
      const nextStep = getNextDeeperProfile(latestCompletedProfile);
      lb.textContent = nextStep
        ? (`Already Completed (${latestCompletedProfile}) — Pick ${nextStep} to Deepen or Check 'Start Fresh'`)
        : (`Already Completed (${latestCompletedProfile}) — Check 'Start Fresh' to Re-Run`);
    } else if (canUpg && chk.checked) {
      lb.disabled = false;
      lb.style.opacity = '1';
      lb.style.cursor = 'pointer';
      lb.textContent = 'Deepen ' + completedSourceProfile + ' -> ' + selectedProfile + ' (Skip Phases 0-3)';
    } else if (latestRunStatus === 'COMPLETED' && freshChk.checked) {
      lb.disabled = false;
      lb.style.opacity = '1';
      lb.style.cursor = 'pointer';
      lb.textContent = 'Start Fresh Run (' + selectedProfile + ') — Current Tune Saved in History';
    } else {
      lb.disabled = false;
      lb.style.opacity = '1';
      lb.style.cursor = 'pointer';
      lb.textContent = 'Launch Elevated Run (' + selectedProfile + ')';
    }
  }
}

function updateProfileCardTimes() {
  if (!latestProfileEstimates) return;
  const freshChk = document.getElementById('optFresh');
  const upgChk = document.getElementById('optUpgrade');
  const useDeepen = Boolean(upgChk && upgChk.checked && (!freshChk || !freshChk.checked));
  const coreCnt = Number(latestProfileEstimates.physicalCores || 0);
  const coreTag = coreCnt > 0 ? ` (${coreCnt}C)` : '';
  document.querySelectorAll('#profileCards .prof-opt').forEach(el => {
    const pKey = el.dataset.profile;
    const tEl = el.querySelector('.prof-time');
    if (!pKey || !tEl) return;
    const isDeepenTarget = useDeepen && upgradableTargets.includes(pKey);
    const map = isDeepenTarget ? latestProfileEstimates.deepen : latestProfileEstimates.fresh;
    if (map && map[pKey]) {
      tEl.textContent = map[pKey] + (isDeepenTarget ? ' (deepen)' : coreTag);
    }
  });
}

function syncUpgradeFresh(which) {
  const chk = document.getElementById('optUpgrade');
  const freshChk = document.getElementById('optFresh');
  const refineWrap = document.getElementById('optRefineWrap');
  if (which === 'upgrade' && chk.checked) {
    freshChk.checked = false;
    refineWrap.style.display = 'none';
  } else if (which === 'fresh' && freshChk.checked) {
    chk.checked = false;
    refineWrap.style.display = 'inline-flex';
  } else {
    refineWrap.style.display = chk.checked ? 'none' : 'inline-flex';
  }
  updateUpgradeToggleUi();
  updateProfileCardTimes();
}

function selectProfile(name, isSystemSync) {
  if (!isSystemSync && currentRunActive) return;
  selectedProfile = name;
  if (!isSystemSync) userPickedProfile = true;
  document.querySelectorAll('.prof-opt').forEach(el => {
    el.classList.toggle('active', el.dataset.profile === name);
  });
  updateUpgradeToggleUi();
}

function showSlToast(msg, isOk) {
  const el = document.getElementById('slToast');
  el.textContent = msg;
  el.className = 'toast ' + (isOk ? 'ok' : 'err');
}

async function toggleTelemetryPreview() {
  const pre = document.getElementById('slJsonPreview');
  if (pre.style.display === 'block') {
    pre.style.display = 'none';
    return;
  }
  pre.style.display = 'block';
  pre.textContent = 'Building sanitized anonymous preview...';
  try {
    const res = await fetch('/api/telemetry/preview');
    const data = await res.json();
    if (!data.hasState || !data.payload) {
      pre.textContent = 'Complete a tuning run first to preview its exact anonymous JSON payload.';
    } else {
      pre.textContent = JSON.stringify(data.payload, null, 2);
    }
  } catch (err) {
    pre.textContent = 'Preview failed: ' + err.message;
  }
}

async function setTelemetryConsent(optIn) {
  try {
    const res = await fetch('/api/telemetry/consent', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ optedIn: !!optIn })
    });
    const data = await res.json();
    showSlToast(data.message || data.error || 'Updated.', !!data.ok);
    setTimeout(refreshAll, 500);
  } catch (err) {
    showSlToast('Update failed: ' + err.message, false);
  }
}

async function submitTelemetry(optIn) {
  const btn = document.getElementById('slSubmitBtn');
  const prevTxt = btn.textContent;
  btn.disabled = true;
  btn.textContent = 'Checking Silicon Lottery Rank...';
  try {
    const res = await fetch('/api/telemetry/submit', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ optIn: !!optIn })
    });
    const data = await res.json();
    showSlToast(data.message || data.error || 'Completed.', !!data.ok);
    await refreshAll();
  } catch (err) {
    showSlToast('Submit failed: ' + err.message, false);
  } finally {
    btn.disabled = false;
    btn.textContent = prevTxt;
  }
}

function showToast(msg, isOk, alsoHero) {
  const el = document.getElementById('actionToast');
  if (el) {
    el.textContent = msg;
    el.className = 'toast ' + (isOk ? 'ok' : 'err');
  }
  const bodyEl = document.getElementById('launchControlBody');
  const bodyHidden = !bodyEl || getComputedStyle(bodyEl).display === 'none';
  const heroEl = document.getElementById('heroToast');
  if (heroEl && (alsoHero || bodyHidden)) {
    heroEl.textContent = msg;
    heroEl.className = 'toast ' + (isOk ? 'ok' : 'err');
    if (heroToastTimer) clearTimeout(heroToastTimer);
    heroToastTimer = setTimeout(() => {
      heroEl.className = 'toast';
      heroEl.textContent = '';
    }, 9000);
  }
}

function scheduleNextPoll() {
  if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }
  if (!pollingActive || !pollAutoScheduled) return;
  pollTimer = setTimeout(() => {
    pollTimer = null;
    if (pollingActive) refreshAll(false);
  }, 2500);
}

function togglePolling() {
  pollingActive = !pollingActive;
  document.getElementById('pausePollBtn').textContent = pollingActive ? 'Pause Live Refresh' : 'Resume Live Refresh';
  if (!pollingActive && pollTimer) { clearTimeout(pollTimer); pollTimer = null; }
  updateSyncUi(false);
  if (pollingActive) refreshAll(false);
}

function fmtDurationShort(ms) {
  const totalSec = Math.max(0, Math.floor((ms || 0) / 1000));
  if (totalSec < 60) return totalSec + 's';
  if (totalSec < 3600) return Math.floor(totalSec / 60) + 'm ' + pad2(totalSec % 60) + 's';
  return Math.floor(totalSec / 3600) + 'h ' + pad2(Math.floor((totalSec % 3600) / 60)) + 'm';
}

async function fetchJsonWithTimeout(url, timeoutMs) {
  const ctrl = (typeof AbortController !== 'undefined') ? new AbortController() : null;
  const tid = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs || 8500) : null;
  try {
    const res = await fetch(url, ctrl ? { signal: ctrl.signal, cache: 'no-store' } : { cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    return await res.json();
  } finally {
    if (tid) clearTimeout(tid);
  }
}

function syncPullRingGeometry() {
  const btn = document.getElementById('pullNowBtn');
  const svg = document.getElementById('pullRingSvg');
  const trk = document.getElementById('pullRingTrack');
  const prg = document.getElementById('pullRingProg');
  if (!btn || !svg || !trk || !prg) return;
  const w = Math.max(44, Math.round(btn.offsetWidth || 62));
  const h = Math.max(28, Math.round(btn.offsetHeight || 32));
  const inset = 1.25;
  const rw = Math.max(4, w - inset * 2);
  const rh = Math.max(4, h - inset * 2);
  const rx = (rh / 2).toFixed(2);
  svg.setAttribute('viewBox', `0 0 ${w} ${h}`);
  for (const r of [trk, prg]) {
    r.setAttribute('x', inset.toFixed(2));
    r.setAttribute('y', inset.toFixed(2));
    r.setAttribute('width', rw.toFixed(2));
    r.setAttribute('height', rh.toFixed(2));
    r.setAttribute('rx', rx);
    r.setAttribute('ry', rx);
  }
}

function setPullRingMode(mode, forceRestart) {
  const prg = document.getElementById('pullRingProg');
  if (!prg) return;
  if (!forceRestart && lastPullRingMode === mode) return;
  lastPullRingMode = mode;
  prg.setAttribute('class', 'pull-ring-prog');
  void prg.getBoundingClientRect();
  if (mode === 'active') prg.setAttribute('class', 'pull-ring-prog active');
  else if (mode === 'fetching') prg.setAttribute('class', 'pull-ring-prog fetching');
  else if (mode === 'rebooting') prg.setAttribute('class', 'pull-ring-prog rebooting');
  else if (mode === 'err') prg.setAttribute('class', 'pull-ring-prog err');
  else prg.setAttribute('class', 'pull-ring-prog paused');
}

function toggleLaunchCollapse() {
  launchUserExpanded = !launchUserExpanded;
  syncLaunchCollapseUi();
}

function syncLaunchCollapseUi() {
  const bar = document.getElementById('launchCollapsedBar');
  const body = document.getElementById('launchControlBody');
  const btn = document.getElementById('launchExpandBtn');
  if (!bar || !body) return;
  const shouldCollapse = currentRunActive && !launchUserExpanded;
  bar.style.display = currentRunActive ? 'flex' : 'none';
  body.style.display = shouldCollapse ? 'none' : 'block';
  if (btn) btn.textContent = shouldCollapse ? 'Expand Launch Controls' : 'Collapse Launch Controls';
}

function applyAdaptiveLayout(stateMode) {
  const orderMap = {
    RUNNING: {
      heroProgressCard: 1, coreMatrixCard: 2, chartsGrid: 3, eventsCard: 4,
      secondaryDivider: 10, launchControlCard: 11, kpiGrid: 12, siliconVfCard: 13,
      am5UnlocksWebCard: 14, benchCard: 15, historyCard: 16, siliconLotteryCard: 17,
      doctorCard: 18, nextStepsCard: 19
    },
    PAUSED: {
      heroProgressCard: 1, coreMatrixCard: 2, launchControlCard: 3, eventsCard: 4,
      secondaryDivider: 10, chartsGrid: 11, kpiGrid: 12, siliconVfCard: 13,
      am5UnlocksWebCard: 14, benchCard: 15, historyCard: 16, siliconLotteryCard: 17,
      doctorCard: 18, nextStepsCard: 19
    },
    COMPLETED: {
      heroProgressCard: 1, kpiGrid: 2, nextStepsCard: 3, coreMatrixCard: 4,
      benchCard: 5, siliconVfCard: 6, am5UnlocksWebCard: 7, siliconLotteryCard: 8,
      secondaryDivider: 10, launchControlCard: 11, historyCard: 12, chartsGrid: 13,
      eventsCard: 14, doctorCard: 15
    },
    IDLE: {
      heroProgressCard: 1, launchControlCard: 2, doctorCard: 3, am5UnlocksWebCard: 4,
      secondaryDivider: 10, siliconVfCard: 11, historyCard: 12, coreMatrixCard: 13,
      chartsGrid: 14, eventsCard: 15, siliconLotteryCard: 16, kpiGrid: 17,
      benchCard: 18, nextStepsCard: 19
    }
  };
  const cfg = orderMap[stateMode] || orderMap.IDLE;
  adaptiveLastMode = stateMode;
  for (const id of Object.keys(cfg)) {
    const el = document.getElementById(id);
    if (el) el.style.order = String(cfg[id]);
  }
}

function resolveActiveCoreAndCo(snap, cores, stageLabel, isRunningNow) {
  let activeCoreIdx = -1;
  let activeCo = null;
  if (!isRunningNow) return { activeCoreIdx, activeCo };

  const stLbl = String(stageLabel || (snap && snap.progress && snap.progress.activeStageLabel) || latestStageLabelStr || '');
  const mCore = stLbl.match(/\bCore\s*(\d+)\b/i);
  if (mCore) activeCoreIdx = Number(mCore[1]);
  const mCo = stLbl.match(/\bCO\s*[:=]?\s*([+-]?\d+)\b/i);
  if (mCo) activeCo = Number(mCo[1]);

  const at = (snap && snap.activeTest && typeof snap.activeTest === 'object') ? snap.activeTest : null;
  if (at) {
    if (activeCoreIdx < 0) {
      const atCore = at.coreIndex ?? at.logicalCore ?? at.core;
      if (atCore !== null && atCore !== undefined && !Number.isNaN(Number(atCore))) {
        activeCoreIdx = Number(atCore);
      }
    }
    if (activeCo === null) {
      const atCo = at.co ?? at.candidateCo ?? at.targetCo ?? at.offset;
      if (atCo !== null && atCo !== undefined && !Number.isNaN(Number(atCo))) {
        activeCo = Number(atCo);
      }
    }
  }

  const cArr = Array.isArray(cores) ? cores : (snap && Array.isArray(snap.cores) ? snap.cores : latestCoresSnapshot);
  if (activeCoreIdx >= 0 && activeCo === null && Array.isArray(cArr)) {
    const activeCoreObj = cArr.find(c => Number(c.logicalCore) === activeCoreIdx);
    if (activeCoreObj) {
      const cand = activeCoreObj.combinedCandidate ?? activeCoreObj.deepCandidate ?? activeCoreObj.roughCandidate;
      if (cand !== null && cand !== undefined && !Number.isNaN(Number(cand))) {
        activeCo = Number(cand);
      }
    }
  }
  return { activeCoreIdx, activeCo };
}

function renderCorePillStrip(cores, stageLabel, isRunningNow, snap) {
  const strip = document.getElementById('corePillStrip');
  if (!strip) return;
  if (!Array.isArray(cores) || cores.length === 0) {
    strip.innerHTML = '';
    return;
  }
  const activeInfo = resolveActiveCoreAndCo(snap || latestStatusSnapshot, cores, stageLabel, isRunningNow);
  const activeCoreIdx = activeInfo.activeCoreIdx;
  const activeCo = activeInfo.activeCo;
  strip.innerHTML = cores.map(c => {
    const idx = Number(c.logicalCore);
    const hasFin = (c.finalCo !== null && c.finalCo !== undefined);
    const baseVal = hasFin ? Number(c.finalCo)
      : (c.combinedLimit !== null && c.combinedLimit !== undefined ? Number(c.combinedLimit)
      : (c.deepIsolatedLimit !== null && c.deepIsolatedLimit !== undefined ? Number(c.deepIsolatedLimit)
      : (c.roughLimit !== null && c.roughLimit !== undefined ? Number(c.roughLimit) : null)));
    const isTesting = (isRunningNow && idx === activeCoreIdx);
    const candVal = c.combinedCandidate ?? c.deepCandidate ?? c.roughCandidate;
    const val = isTesting
      ? (activeCo !== null ? activeCo : (candVal !== null && candVal !== undefined ? Number(candVal) : baseVal))
      : baseVal;
    let cls = 'pending';
    let icon = '&hellip;';
    if (isTesting) { cls = 'testing'; icon = '&#x26A1;'; }
    else if (hasFin) { cls = val > 0 ? 'pos' : 'done'; icon = '&#x2713;'; }
    else if (val !== null) { cls = val > 0 ? 'pos' : 'done'; icon = '&bull;'; }
    const valTxt = val !== null ? fmtCo(val) : 'wait';
    return `<span class="core-status-pill ${cls}">C${esc(idx)} ${icon} ${esc(valTxt)}</span>`;
  }).join('');
}

function renderHeroVitals(d) {
  const box = document.getElementById('heroVitals');
  if (!box) return;
  const snap = d || latestStatusSnapshot;
  const isRunningNow = !!(snap && (snap.activeProcessRunning || snap.status === 'RUNNING'));
  const hasTelem = (latestTempC !== null || latestEffMhz !== null);
  box.classList.toggle('show', isRunningNow || hasTelem);

  const vt = document.getElementById('vitalTemp');
  if (vt) {
    vt.textContent = latestTempC !== null ? `${latestTempC.toFixed(1)}°C / ${Math.round(effectiveMaxTempC)}°C` : `— / ${Math.round(effectiveMaxTempC)}°C`;
    vt.style.color = (latestTempC !== null && latestTempC >= effectiveMaxTempC - 3) ? 'var(--amber)' : '#f1f5f9';
  }
  const vc = document.getElementById('vitalClock');
  if (vc) {
    vc.textContent = latestEffMhz !== null ? `${Math.round(latestEffMhz).toLocaleString()} MHz` : '—';
  }
  const cArr = (snap && Array.isArray(snap.cores)) ? snap.cores : (latestCoresSnapshot || []);
  const vCore = document.getElementById('vitalCore');
  if (vCore) {
    const stLbl = (snap && snap.progress && snap.progress.activeStageLabel) || latestStageLabelStr || '';
    const activeInfo = resolveActiveCoreAndCo(snap, cArr, stLbl, isRunningNow);
    if (isRunningNow && activeInfo.activeCoreIdx >= 0) {
      vCore.textContent = `Core ${activeInfo.activeCoreIdx}${activeInfo.activeCo !== null ? ' • CO ' + fmtCo(activeInfo.activeCo) : ''}`;
    } else {
      const ver = cArr.filter(c => c.finalCo !== null && c.finalCo !== undefined);
      if (ver.length > 0) {
        const avg = ver.reduce((a, c) => a + Number(c.finalCo), 0) / ver.length;
        vCore.textContent = `Avg ${avg > 0 ? '+' : ''}${avg.toFixed(1)} CO`;
      } else {
        vCore.textContent = isRunningNow ? 'Testing...' : 'Idle';
      }
    }
  }
  const vh = document.getElementById('vitalHealth');
  if (vh && snap) {
    const hardFromCores = cArr.reduce((a, c) => a + (Number(c.hardCrashes) || 0), 0);
    const softFromCores = cArr.reduce((a, c) => a + (Number(c.softErrors) || 0), 0);
    const histArr = Array.isArray(snap.crashHistory) ? snap.crashHistory : [];
    let histHard = 0;
    let histSoft = 0;
    for (let hi = 0; hi < histArr.length; hi++) {
      const ht = String((histArr[hi] && histArr[hi].type) || '').toUpperCase();
      if (!ht) continue;
      if (ht === 'HARD_CRASH') histHard++;
      else histSoft++;
    }
    const hardCount = Math.max(hardFromCores, Number(snap.hardCrashes) || 0, histHard);
    const softCount = Math.max(softFromCores, Number(snap.softErrors) || 0, histSoft);
    const allCoreHard = Number(snap.allCoreHardCrashes || 0);
    if (allCoreHard > 0 && hardFromCores === 0) {
      vh.textContent = `${hardCount} all-core • ${softCount} soft`;
    } else {
      vh.textContent = `${hardCount} reboot${hardCount === 1 ? '' : 's'} • ${softCount} soft`;
    }
  }
}

function renderWebUnlocksCard(advisor) {
  const listEl = document.getElementById('am5UnlocksWebList');
  if (!listEl) return;
  const unlocks = (advisor && Array.isArray(advisor.unlocks)) ? advisor.unlocks : [];
  if (unlocks.length === 0) {
    listEl.innerHTML = '<div class="subtitle">Loading AM5 hardware unlocks...</div>';
    return;
  }
  const warnItems = [];
  const infoItems = [];
  const okItems = [];
  unlocks.forEach(u => {
    const stU = String((u && u.status) || 'SafeInfo');
    if (stU === 'Warning') warnItems.push(u);
    else if (stU === 'Opportunity') infoItems.push(u);
    else okItems.push(u);
  });

  const sections = [];
  const renderCardGroup = (items, cls, headingText) => {
    if (items.length === 0) return;
    const cards = items.map(u => {
      const stU = String((u && u.status) || 'SafeInfo');
      return `<div class="am5-unlock-tile ${cls}">
        <div class="am5-unlock-head">
          <strong class="am5-unlock-title">${esc((u && u.title) || '')}</strong>
          <span class="bp-status ${cls}">${esc((u && u.badgeText) || stU)}</span>
        </div>
        <div class="subtitle">${esc((u && u.shortSummary) || '')}</div>
      </div>`;
    }).join('');
    sections.push(`<div class="unlock-cat-group">
      <div class="unlock-cat-hdr ${cls}"><span>${esc(headingText)}</span><span class="unlock-cat-cnt">${items.length}</span></div>
      <div class="am5-unlocks-grid">${cards}</div>
    </div>`);
  };

  renderCardGroup(warnItems, 'warn', '⚠ Needs Attention');
  renderCardGroup(infoItems, 'info', '★ Bonus Unlocks');

  if (okItems.length > 0) {
    const rows = okItems.map(u => {
      const stU = String((u && u.status) || 'SafeInfo');
      const badgeCls = stU === 'Active' ? 'ok' : '';
      return `<div class="am5-unlock-ok-row">
        <div class="am5-unlock-ok-main">
          <span class="am5-unlock-ok-title">${esc((u && u.title) || '')}</span>
          <span class="am5-unlock-ok-desc">${esc((u && u.shortSummary) || '')}</span>
        </div>
        <span class="bp-status ${badgeCls}">${esc((u && u.badgeText) || stU)}</span>
      </div>`;
    }).join('');
    sections.push(`<div class="unlock-cat-group">
      <div class="unlock-cat-hdr ok"><span>✓ Looks Good!</span><span class="unlock-cat-cnt">${okItems.length}</span></div>
      <div class="am5-unlock-ok-list">${rows}</div>
    </div>`);
  }

  listEl.innerHTML = sections.join('');
}

async function quickResumeRun() {
  if (!isHostBrowser || currentRunActive) return;
  const prof = selectedProfile || 'Standard';
  try {
    const res = await fetch('/api/launch', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify({ profile: prof, fresh: false, upgradeFromPrevious: false, includeCinebench: false, startFromCurrentCo: false, useSmartVfSeed: true })
    });
    const data = await res.json();
    showToast(data.message || data.error || 'Resume requested.', !!data.ok, true);
    setTimeout(refreshAll, 1500);
  } catch (err) {
    showToast('Resume failed: ' + err.message, false, true);
  }
}

function renderHardwareBar(d) {
  const el = document.getElementById('hwLine');
  if (!el || !d) return;
  const hw = d.hardware || null;
  const adv = d.advisor || {};
  const isMismatch = !!d.cpuMismatchWithSavedState;
  const rawCpu = (isMismatch && d.liveCpuName)
    ? d.liveCpuName
    : (hw?.cpuName || d.liveCpuName || adv.cpuName || 'AMD Ryzen AM5');
  const cpuDisp = formatShortCpuName(rawCpu) || rawCpu;
  const physCores = Number((isMismatch ? d.livePhysicalCores : (hw?.physicalCores || d.livePhysicalCores)) || 0);
  const logThreads = Number((isMismatch ? d.liveLogicalThreads : (hw?.logicalThreads || d.liveLogicalThreads)) || (physCores ? physCores * 2 : 0));
  const ccds = Number((!isMismatch && hw?.ccds) || adv.ccds || 0);
  const archGen = (!isMismatch && (hw?.archGeneration || hw?.codeName)) ? (hw.archGeneration || hw.codeName) : (adv.isZen5 ? 'Zen5' : '');
  const bclk = Number((!isMismatch && hw?.bclkMhz) || 100);

  const cpuTags = [];
  if (archGen) cpuTags.push(`<span class="hw-tag">${esc(archGen)}</span>`);
  if (physCores > 0) cpuTags.push(`<span class="hw-tag">${physCores}C/${logThreads || (physCores * 2)}T</span>`);
  if (ccds > 0) cpuTags.push(`<span class="hw-tag">${ccds} CCD</span>`);
  if (bclk > 100.5) cpuTags.push(`<span class="hw-tag eclk">eCLK ${bclk.toFixed(1)} MHz</span>`);

  const mbName = hw?.mbName || d.liveMbName || adv.mbName || '';
  const biosVer = hw?.biosVersion || d.liveBiosVersion || '';
  const mbTags = biosVer ? `<span class="hw-meta"><span class="hw-tag">BIOS ${esc(biosVer)}</span></span>` : '';

  const parts = [
    `<div class="hw-item"><span class="hw-k">CPU</span><span class="hw-v">${esc(cpuDisp)}</span>${cpuTags.length ? `<span class="hw-meta">${cpuTags.join('')}</span>` : ''}</div>`
  ];
  if (mbName) {
    parts.push(`<div class="hw-item"><span class="hw-k">BOARD</span><span class="hw-v">${esc(mbName)}</span>${mbTags}</div>`);
  }
  el.innerHTML = parts.join('');
}

function updateSyncUi(justPulled) {
  const pill = document.getElementById('syncPill');
  const txt = document.getElementById('syncText');
  const meta = document.getElementById('syncStageMeta');
  const elap = document.getElementById('heroElapsedLabel');
  if (!pill || !txt) return;

  const now = Date.now();
  const isRunRebooting = (currentRunActive || latestRunStatus === 'RUNNING');
  const isSustainedFailure = (consecutivePullFailures >= 2);
  if (!(refreshInFlight && syncPillShowingFetching)) {
    if (isSustainedFailure) {
      if (isRunRebooting) {
        pill.className = 'sync-pill warn';
        txt.textContent = 'Reconnecting...';
        pill.title = 'Host may be rebooting or under heavy load — auto-reconnecting...';
        setPullRingMode('rebooting');
      } else {
        const isHardOff = (consecutivePullFailures >= 3);
        pill.className = 'sync-pill ' + (isHardOff ? 'err' : 'warn');
        txt.textContent = isHardOff ? 'Host Offline' : 'Reconnecting...';
        const ageTxt = lastPullOkMs > 0 ? fmtDurationShort(now - lastPullOkMs) : 'retrying';
        pill.title = `Host unreachable (${ageTxt})`;
        setPullRingMode(isHardOff ? 'err' : 'rebooting');
      }
    } else if (!pollingActive) {
      pill.className = 'sync-pill paused';
      const shortHm = lastPullTimeStr ? lastPullTimeStr.slice(0, 5) : '';
      txt.textContent = shortHm ? `Paused • ${shortHm}` : 'Paused';
      pill.title = lastPullTimeStr ? `Live refresh paused (last synced ${lastPullTimeStr})` : 'Live refresh paused';
      setPullRingMode('paused');
    } else if (lastPullOkMs > 0) {
      pill.className = 'sync-pill ok';
      if (justPulled) {
        void pill.offsetWidth;
        pill.classList.add('just-synced');
        setPullRingMode('active', true);
      } else if (lastPullRingMode !== 'active') {
        setPullRingMode('active', true);
      }
      txt.textContent = `Live • ${lastPullTimeStr}`;
      pill.title = `Live synced at ${lastPullTimeStr}`;
    } else {
      pill.className = 'sync-pill syncing';
      txt.textContent = 'Connecting...';
      pill.title = 'Connecting to Undervolty host...';
      setPullRingMode('fetching');
    }
  }

  if (meta) {
    if (isSustainedFailure && isRunRebooting) {
      meta.textContent = 'PC busy or rebooting — reconnecting...';
    } else if (currentRunActive) {
      const stepDur = trackedStageSinceMs > 0 ? fmtDurationShort(now - trackedStageSinceMs) : '0s';
      meta.textContent = `Step ${stepDur}` + (latestSensorSummary ? ` • ${latestSensorSummary}` : '');
    } else if (latestStateUpdatedIso) {
      meta.textContent = `Updated ${fmtLocalTime(latestStateUpdatedIso)}`;
    } else {
      meta.textContent = '';
    }
  }
  if (elap) {
    if (currentRunActive && latestStartedIso) {
      const stMs = Date.parse(latestStartedIso);
      elap.textContent = Number.isFinite(stMs) ? (`Elapsed: ${fmtDurationShort(now - stMs)}`) : 'Running...';
    } else if (latestRunStatus === 'PAUSED' || latestRunStatus === 'ABORTED_ERROR') {
      elap.textContent = 'Paused / Interrupted — all completed progress safely saved';
    } else if (latestRunStatus === 'COMPLETED') {
      elap.textContent = latestElapsedSec > 0
        ? `Run Complete (${fmtDurationShort(latestElapsedSec * 1000)}) — offsets ready`
        : 'Run Complete — verified offsets ready';
    } else {
      elap.textContent = 'Ready — complete BIOS prep before starting';
    }
  }
}

async function manualPullNow() {
  const btn = document.getElementById('pullNowBtn');
  const lbl = document.getElementById('pullNowLabel');
  if (btn) btn.disabled = true;
  if (lbl) lbl.textContent = '...';
  setPullRingMode('fetching');
  syncPullRingGeometry();
  try {
    await refreshAll(true);
  } finally {
    if (btn) btn.disabled = false;
    if (lbl) lbl.textContent = 'Pull';
    syncPullRingGeometry();
  }
}

async function launchRun() {
  if (!selectedProfile) return;
  const isFresh = document.getElementById('optFresh').checked;
  const canUpg = (upgradableTargets.includes(selectedProfile) && document.getElementById('optUpgrade').checked && !isFresh);
  if (latestRunStatus === 'COMPLETED' && !canUpg) {
    if (!isFresh) return;
    if (!confirm(`Start a brand-new ${selectedProfile} run from CO=0?\n\nYour completed ${latestCompletedProfile} tune is safely preserved in Saved Local Tune History (state\\run_history.json).`)) {
      return;
    }
  }
  if ((isFresh || latestRunStatus === 'IDLE') && !canUpg) {
    const checklist = (latestStatusSnapshot && latestStatusSnapshot.advisor && Array.isArray(latestStatusSnapshot.advisor.biosChecklist))
      ? latestStatusSnapshot.advisor.biosChecklist
      : [];
    const ramExpoNeedsChange = checklist.some(s => s && s.id === 'ram_expo' && s.needsBiosChange === true);
    if (ramExpoNeedsChange) {
      if (!confirm("Hold on — your RAM (EXPO) is still running at slow stock speed. If you undervolt now, you'll have to re-tune after turning on EXPO.\n\nClick Cancel to open the BIOS Pocket Guide first (recommended), or OK to tune anyway.")) {
        if (typeof setPocketMode === 'function') setPocketMode('prep', true);
        setActiveView('bios', true);
        return;
      }
    }
  }
  const payload = {
    profile: selectedProfile,
    fresh: isFresh,
    upgradeFromPrevious: canUpg,
    includeCinebench: document.getElementById('optCb').checked,
    startFromCurrentCo: canUpg ? false : document.getElementById('optRefine').checked,
    useSmartVfSeed: document.getElementById('optSmartVfSeed') ? document.getElementById('optSmartVfSeed').checked : true
  };
  try {
    const res = await fetch('/api/launch', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify(payload)
    });
    const data = await res.json();
    showToast(data.message || data.error || 'Request processed.', !!data.ok);
    setTimeout(refreshAll, 1500);
  } catch (err) {
    showToast('Launch failed: ' + err.message, false);
  }
}

async function stopRun() {
  if (!confirm('Pause the currently running Undervolty session?\n\nYour CPU will safely reset to stock CO=0, all completed progress is saved, and you can resume right where it left off.')) return;
  const heroBtn = document.getElementById('heroStopBtn');
  const ctrlBtn = document.getElementById('stopBtn');
  const prevHero = heroBtn ? heroBtn.innerHTML : '';
  const prevCtrl = ctrlBtn ? ctrlBtn.innerHTML : '';
  if (heroBtn) { heroBtn.disabled = true; heroBtn.textContent = 'Pausing...'; }
  if (ctrlBtn) { ctrlBtn.disabled = true; ctrlBtn.textContent = 'Pausing...'; }
  try {
    const res = await fetch('/api/stop', {
      method: 'POST',
      headers: { 'X-Undervolty-UI': '1' }
    });
    const data = await res.json();
    showToast(data.message || data.error || 'Pause requested.', !!data.ok, true);
    setTimeout(refreshAll, 1200);
  } catch (err) {
    showToast('Pause failed: ' + err.message, false, true);
  } finally {
    if (heroBtn) { heroBtn.disabled = false; heroBtn.innerHTML = prevHero; }
    if (ctrlBtn) { ctrlBtn.disabled = false; ctrlBtn.innerHTML = prevCtrl; }
  }
}

function renderSparkline(containerId, values, opts) {
  const box = document.getElementById(containerId);
  if (!values || values.length < 2) {
    box.innerHTML = '<div class="subtitle" style="padding:28px 0;text-align:center;">Waiting for live telemetry samples...</div>';
    return;
  }
  const W = 540, H = 155, padL = 44, padR = 14, padT = 14, padB = 22;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const allVals = values.concat(opts.values2 || []).concat(opts.refLine ? [opts.refLine] : []);
  const minV = opts.minV !== undefined ? opts.minV : Math.floor(Math.min(...allVals) * 0.96);
  const maxV = opts.maxV !== undefined ? opts.maxV : Math.ceil(Math.max(...allVals) * 1.03);
  const span = Math.max(1, maxV - minV);
  const xAt = i => padL + (i / (values.length - 1)) * plotW;
  const yAt = v => padT + plotH - ((v - minV) / span) * plotH;

  let svg = `<svg viewBox="0 0 ${W} ${H}">`;
  for (let g = 0; g <= 3; g++) {
    const val = minV + (span * g / 3);
    const y = yAt(val);
    svg += `<line x1="${padL}" y1="${y}" x2="${W-padR}" y2="${y}" stroke="#1f2d45" stroke-dasharray="3,3"/>`;
    svg += `<text x="${padL-6}" y="${y+4}" text-anchor="end" fill="#8ea4c2" font-size="10">${Math.round(val)}${opts.unit||''}</text>`;
  }
  if (opts.refLine !== undefined) {
    const ry = yAt(opts.refLine);
    svg += `<line x1="${padL}" y1="${ry}" x2="${W-padR}" y2="${ry}" stroke="#f87171" stroke-dasharray="5,4" opacity="0.75"/>`;
    svg += `<text x="${W-padR-4}" y="${ry-4}" text-anchor="end" fill="#f87171" font-size="10">${opts.refLabel||''}</text>`;
  }
  if (opts.values2 && opts.values2.length === values.length) {
    const p2 = opts.values2.map((v,i)=>`${i===0?'M':'L'}${xAt(i).toFixed(1)},${yAt(v).toFixed(1)}`).join(' ');
    svg += `<path d="${p2}" fill="none" stroke="${opts.color2||'#a78bfa'}" stroke-width="1.8" stroke-dasharray="4,3" opacity="0.85"/>`;
  }
  const path = values.map((v,i)=>`${i===0?'M':'L'}${xAt(i).toFixed(1)},${yAt(v).toFixed(1)}`).join(' ');
  svg += `<path d="${path}" fill="none" stroke="${opts.color||'#38bdf8'}" stroke-width="2.4"/>`;
  svg += `</svg>`;
  box.innerHTML = svg;
}

function renderVfPredictionDetails(pred) {
  if (!pred || !pred.hasHistory) return;
  const tgtBclk = Number(pred.targetBclkMhz ?? pred.liveBclkMhz ?? 100);
  const bclkLbl = document.getElementById('vfPreviewBclkLabel');
  if (bclkLbl) bclkLbl.textContent = tgtBclk.toFixed(2) + ' MHz';

  const slider = document.getElementById('vfBclkSlider');
  if (slider) {
    const sVal = Math.max(100.0, Math.min(106.0, Math.round(tgtBclk * 4) / 4));
    slider.value = sVal.toFixed(2);
  }

  const peakBadge = document.getElementById('vfPeakFmaxBadge');
  const peakFmax = Number(pred.predictedPeakFmaxMhz || 0);
  if (peakBadge) {
    if (peakFmax > 0) {
      peakBadge.style.display = 'inline-flex';
      peakBadge.textContent = '~' + peakFmax + ' MHz Peak';
    } else {
      peakBadge.style.display = 'none';
    }
  }

  const avgBadge = document.getElementById('vfAvgCoBadge');
  if (avgBadge) {
    const avgVal = (pred.predictedAvgFinalCo !== null && pred.predictedAvgFinalCo !== undefined)
      ? Number(pred.predictedAvgFinalCo)
      : null;
    avgBadge.textContent = avgVal !== null ? ('Avg: ' + (avgVal > 0 ? '+' : '') + avgVal.toFixed(1) + ' CO') : 'Avg: —';
    avgBadge.className = 'badge ' + (avgVal !== null && avgVal <= 0 ? 'ok' : (Number(pred.exceedsCeilingCores || 0) > 0 ? 'err' : 'warn'));
  }

  const confBadge = document.getElementById('vfConfBadge');
  if (confBadge) {
    const cName = pred.confidence || 'Medium';
    const unc = Number(pred.uncertaintyCo || 0);
    confBadge.textContent = unc > 0 ? `${cName} • ±${unc} CO` : cName;
    confBadge.className = 'badge ' + (cName === 'High' ? 'ok' : (cName === 'Medium-High' ? 'run' : 'warn'));
  }

  const warnBox = document.getElementById('vfCeilingWarn');
  const excCnt = Number(pred.exceedsCeilingCores || 0);
  const effMax = Number(pred.effectiveCoMax ?? (tgtBclk > 100.5 ? 15 : 5));
  if (warnBox) {
    if (excCnt > 0) {
      const swTxt = (pred.sweetSpotZeroWeakestBclk !== null && pred.sweetSpotZeroWeakestBclk !== undefined)
        ? ` Consider stepping toward the ${Number(pred.sweetSpotZeroWeakestBclk).toFixed(1)} MHz sweet spot.`
        : '';
      warnBox.style.display = 'block';
      warnBox.innerHTML = `<strong>Warning:</strong> ${excCnt} core${excCnt === 1 ? '' : 's'} exceed${excCnt === 1 ? 's' : ''} the +${effMax} CO SMU ceiling at ${tgtBclk.toFixed(2)} MHz (clamped in hardware).${esc(swTxt)}`;
    } else {
      warnBox.style.display = 'none';
    }
  }

  const pillsBox = document.getElementById('vfCorePills');
  const pCores = Array.isArray(pred.predictedCores) ? pred.predictedCores : [];
  if (pillsBox) {
    if (pCores.length > 0) {
      pillsBox.innerHTML = pCores.map(c => {
        const fin = Number(c.predFinal ?? 0);
        const raw = Number(c.unclampedFinal ?? fin);
        const deep = Number(c.predDeep ?? fin);
        const rel = Number(c.relDelta ?? 0);
        const overCeil = raw > effMax;
        const cls = overCeil ? 'ceil' : (fin <= 0 ? 'neg' : 'pos');
        const subTxt = overCeil
          ? `req ${fmtCo(raw)}`
          : `Deep ${fmtCo(deep)} • Δ${rel > 0 ? '+' : ''}${rel.toFixed(1)}`;
        return `<div class="vf-core-pill ${cls}" title="Core ${c.logicalCore}: Final ${fmtCo(fin)} (unclamped ${fmtCo(raw)}), Deep ${fmtCo(deep)}, Rough ${fmtCo(c.predRough)}">
          <div class="vf-core-main">C${esc(c.logicalCore)}: ${esc(fmtCo(fin))}</div>
          <div class="vf-core-sub">${esc(subTxt)}</div>
        </div>`;
      }).join('');
    } else {
      pillsBox.innerHTML = '<div class="subtitle">No per-core predictions available.</div>';
    }
  }
}

async function fetchVfPredictionAt(bclkNum) {
  const b = Math.max(95.0, Math.min(120.0, Math.round(Number(bclkNum) * 100) / 100));
  vfPreviewBclk = b;
  const seq = ++vfPredictSeq;
  try {
    const data = await fetchJsonWithTimeout(`/api/predict?bclk=${encodeURIComponent(b.toFixed(2))}`, 4500);
    if (seq !== vfPredictSeq) return;
    if (data && data.ok) {
      renderVfPredictionDetails(data);
    }
  } catch {}
}

function onVfSliderInput(val) {
  const b = Number(val);
  if (!Number.isFinite(b)) return;
  vfUserAdjustedBclk = true;
  vfPreviewBclk = b;
  const lbl = document.getElementById('vfPreviewBclkLabel');
  if (lbl) lbl.textContent = b.toFixed(2) + ' MHz';
  if (vfPredictTimer) clearTimeout(vfPredictTimer);
  vfPredictTimer = setTimeout(() => fetchVfPredictionAt(b), 75);
}

function stepVfPreviewBclk(delta) {
  const cur = Number.isFinite(vfPreviewBclk) ? vfPreviewBclk : Number(latestVfModel?.liveBclkMhz || 100.0);
  const next = Math.max(100.0, Math.min(106.0, Math.round((cur + delta) * 4) / 4));
  vfUserAdjustedBclk = true;
  fetchVfPredictionAt(next);
}

function jumpVfPreviewLive() {
  const liveB = Number(latestVfModel?.liveBclkMhz || 100.0);
  vfUserAdjustedBclk = false;
  fetchVfPredictionAt(liveB);
}

function jumpVfPreviewSweetSpot() {
  const sw = Number(latestVfModel?.sweetSpotZeroWeakestBclk);
  if (!Number.isFinite(sw) || sw <= 0) return;
  vfUserAdjustedBclk = true;
  fetchVfPredictionAt(sw);
}

function renderSiliconIntelligence(si) {
  const badge = document.getElementById('vfHistoryBadge');
  const coldHint = document.getElementById('vfColdStartHint');
  const learnedWrap = document.getElementById('vfLearnedWrap');
  if (!badge || !coldHint || !learnedWrap) return;

  latestVfModel = si || null;
  if (!si || !si.hasHistory) {
    badge.className = 'badge';
    badge.textContent = 'Cold Start — First Run Learns Your Chip';
    coldHint.style.display = 'block';
    learnedWrap.style.display = 'none';
    return;
  }

  const bclks = Array.isArray(si.sourceBclks) ? si.sourceBclks.map(Number).filter(Number.isFinite) : [];
  const kCnt = Number(si.knotCount || bclks.length || 1);
  const rCnt = Number(si.runCount || kCnt);
  let rangeTxt = '';
  if (bclks.length === 1) {
    rangeTxt = `${bclks[0].toFixed(1)} MHz`;
  } else if (bclks.length >= 2) {
    rangeTxt = `${Math.min(...bclks).toFixed(1)}–${Math.max(...bclks).toFixed(1)} MHz`;
  }
  badge.className = 'badge ok';
  badge.textContent = `${kCnt} BCLK${kCnt === 1 ? '' : 's'} Learned${rangeTxt ? ' • ' + rangeTxt : ''}`;
  coldHint.style.display = 'none';
  learnedWrap.style.display = 'block';

  const swWeak = (si.sweetSpotZeroWeakestBclk !== null && si.sweetSpotZeroWeakestBclk !== undefined)
    ? `${Number(si.sweetSpotZeroWeakestBclk).toFixed(1)} MHz` : '—';
  const swMean = (si.sweetSpotZeroMeanBclk !== null && si.sweetSpotZeroMeanBclk !== undefined)
    ? `${Number(si.sweetSpotZeroMeanBclk).toFixed(1)} MHz` : '—';
  const ceilTxt = (si.ceilingLimitBclk !== null && si.ceilingLimitBclk !== undefined)
    ? `~${Number(si.ceilingLimitBclk).toFixed(1)} MHz` : '> 107.0 MHz';

  document.getElementById('vfSweetWeakVal').textContent = `Sweet Spot: ${swWeak}`;
  document.getElementById('vfSweetMeanVal').textContent = `Mean 0 CO: ${swMean}`;
  document.getElementById('vfCeilingVal').textContent = `+15 Ceiling: ${ceilTxt}`;

  const strongList = Array.isArray(si.strongestCores) ? si.strongestCores : [];
  const weakList = Array.isArray(si.bottleneckCores) ? si.bottleneckCores : [];
  const liveBclk = Number(si.liveBclkMhz || 100.0);
  const calloutParts = [];
  if (strongList.length > 0) {
    calloutParts.push(`<span class="vf-tag strong">Strongest: ${strongList.map(c => 'C' + esc(c)).join(', ')}</span>`);
  }
  if (weakList.length > 0) {
    calloutParts.push(`<span class="vf-tag weak">Bottleneck: ${weakList.map(c => 'C' + esc(c)).join(', ')}</span>`);
  }
  calloutParts.push(`<span class="subtitle">${rCnt} verified run${rCnt === 1 ? '' : 's'} • Live BCLK ${liveBclk.toFixed(2)} MHz</span>`);
  document.getElementById('vfCoreCallout').innerHTML = calloutParts.join('');

  const btnLive = document.getElementById('vfBtnLive');
  if (btnLive) btnLive.textContent = `Live BCLK (${liveBclk.toFixed(2)})`;
  const btnSweet = document.getElementById('vfBtnSweet');
  if (btnSweet) {
    btnSweet.disabled = !(si.sweetSpotZeroWeakestBclk !== null && si.sweetSpotZeroWeakestBclk !== undefined);
    btnSweet.textContent = (si.sweetSpotZeroWeakestBclk !== null && si.sweetSpotZeroWeakestBclk !== undefined)
      ? `Jump to Sweet Spot (${Number(si.sweetSpotZeroWeakestBclk).toFixed(1)})`
      : 'Jump to Sweet Spot';
  }

  if (!vfUserAdjustedBclk || !Number.isFinite(vfPreviewBclk)) {
    vfPreviewBclk = liveBclk;
    renderVfPredictionDetails(si);
  }
}

function savePocketChecks() {
  try { localStorage.setItem('undervolty_pocket_checks_v1', JSON.stringify(pocketCheckedMap)); } catch {}
}

function getPocketStepTitle(s) {
  const sid = String((s && s.id) || '');
  if (sid === 'ram_expo') return 'Turn On Memory Speed (EXPO)';
  if (sid === 'pbo_boost') return 'Turn On AMD Boost (PBO)';
  if (sid === 'reset_co') return 'Set Curve Optimizer to 0';
  if (sid === 'cppc_driver') return (s && s.title === '3D V-Cache Chipset Driver') ? '3D V-Cache Chipset Driver' : '3D V-Cache (Auto / Driver)';
  return (s && (s.title || s.plainTitle)) || 'BIOS Step';
}

function resolvePocketEntryHelpers(vendor, adv, bg) {
  const v = String(vendor || 'AM5');
  const map = {
    ASUS:     { entryKey: 'Del or F2', advHint: 'Press F7 for Advanced Mode', saveKey: 'F10' },
    MSI:      { entryKey: 'Del',       advHint: 'Press F7 for Advanced Mode', saveKey: 'F10' },
    Gigabyte: { entryKey: 'Del',       advHint: '',                           saveKey: 'F10' },
    ASRock:   { entryKey: 'F2',        advHint: '',                           saveKey: 'F10' }
  };
  const fb = map[v] || { entryKey: 'Del or F2', advHint: '', saveKey: 'F10' };
  const entryKey = (adv && adv.biosEntryKey) ? String(adv.biosEntryKey) : fb.entryKey;
  const advHint = (adv && adv.biosAdvancedHint !== undefined && adv.biosAdvancedHint !== null)
    ? String(adv.biosAdvancedHint)
    : fb.advHint;
  const saveKey = (adv && adv.biosSaveKey) ? String(adv.biosSaveKey) : ((bg && bg.saveKey) ? String(bg.saveKey) : fb.saveKey);
  return { entryKey, advHint, saveKey };
}

function setPocketMode(mode, isUserTap) {
  pocketMode = (mode === 'final') ? 'final' : 'prep';
  if (isUserTap) pocketUserPickedMode = true;
  const viewEl = document.getElementById('biosPocketView');
  if (viewEl) viewEl.setAttribute('data-bp-mode', pocketMode);
  const prepBtn = document.getElementById('bpModePrepBtn');
  const finalBtn = document.getElementById('bpModeFinalBtn');
  if (prepBtn) {
    prepBtn.classList.toggle('active', pocketMode === 'prep');
    prepBtn.setAttribute('aria-selected', pocketMode === 'prep' ? 'true' : 'false');
  }
  if (finalBtn) {
    finalBtn.classList.toggle('active', pocketMode === 'final');
    finalBtn.setAttribute('aria-selected', pocketMode === 'final' ? 'true' : 'false');
  }
}

function syncPocketStepCardVisual(el, isChecked) {
  if (!el) return;
  el.classList.toggle('checked', !!isChecked);
  el.setAttribute('aria-checked', isChecked ? 'true' : 'false');
  const numEl = el.querySelector('.bp-num');
  if (numEl) {
    numEl.textContent = isChecked ? '✓' : (el.getAttribute('data-step-num') || '1');
  }
  const stEl = el.querySelector('.bp-status');
  if (stEl) {
    if (isChecked) {
      stEl.className = 'bp-status ok';
      stEl.textContent = '✓ Done';
    } else {
      const origCls = el.getAttribute('data-orig-status-cls') || 'info';
      const origTxt = el.getAttribute('data-orig-status-text') || 'Set in BIOS';
      stEl.className = 'bp-status ' + origCls;
      stEl.textContent = origTxt;
    }
  }
}

function updatePocketProgressUi() {
  const viewEl = document.getElementById('biosPocketView');
  const saveKey = pocketSaveKey || (viewEl && viewEl.getAttribute('data-save-key')) || 'F10';
  const kbdHtml = `<kbd class="bp-kbd">${esc(saveKey)}</kbd>`;

  const stepEls = Array.from(document.querySelectorAll('#biosPocketChecklist .bp-step'));
  const totalSteps = stepEls.length;
  let checkedSteps = 0;
  stepEls.forEach(el => {
    const key = el.getAttribute('data-step-key');
    const isChk = !!(key && pocketCheckedMap[key]);
    syncPocketStepCardVisual(el, isChk);
    if (isChk) checkedSteps++;
  });
  const prepAllDone = (totalSteps > 0 && checkedSteps === totalSteps);
  const prepCounter = document.getElementById('bpPrepCounter');
  if (prepCounter) {
    prepCounter.classList.toggle('done', prepAllDone);
    prepCounter.textContent = prepAllDone ? `✓ ${checkedSteps} of ${totalSteps} Done` : `${checkedSteps} of ${totalSteps} Done`;
  }
  const prepFinishBar = document.getElementById('bpPrepFinishBar');
  const prepFinishTitle = document.getElementById('bpPrepFinishTitle');
  const prepFinishSub = document.getElementById('bpPrepFinishSub');
  if (prepFinishBar && prepFinishTitle) {
    prepFinishBar.classList.toggle('done', prepAllDone);
    if (prepAllDone) {
      prepFinishTitle.innerHTML = `&#x2713; All Set! Press ${kbdHtml} to Save &amp; Restart`;
      if (prepFinishSub) prepFinishSub.textContent = 'Your PC will boot back into Windows — open Undervolty to start tuning.';
    } else {
      prepFinishTitle.innerHTML = `When finished, press ${kbdHtml} to Save &amp; Restart`;
      if (prepFinishSub) prepFinishSub.textContent = 'Tap each card above as you set it in BIOS.';
    }
  }

  const coreEls = Array.from(document.querySelectorAll('#bpFinalCoGrid .bp-co-card'));
  const totalCores = coreEls.length;
  let checkedCores = 0;
  coreEls.forEach(el => {
    const key = el.getAttribute('data-core-key');
    const isChk = !!(key && pocketCheckedMap[key]);
    el.classList.toggle('checked', isChk);
    el.setAttribute('aria-checked', isChk ? 'true' : 'false');
    if (isChk) checkedCores++;
  });
  const finalAllDone = (totalCores > 0 && checkedCores === totalCores);
  const finalCounter = document.getElementById('bpFinalCounter');
  if (finalCounter) {
    finalCounter.classList.toggle('done', finalAllDone);
    finalCounter.textContent = finalAllDone
      ? `✓ ${checkedCores} of ${totalCores} Cores Entered`
      : `${checkedCores} of ${totalCores} Cores Entered`;
  }
  const finalFinishBar = document.getElementById('bpFinalFinishBar');
  const finalFinishTitle = document.getElementById('bpFinalFinishTitle');
  const finalFinishSub = document.getElementById('bpFinalFinishSub');
  if (finalFinishBar && finalFinishTitle) {
    finalFinishBar.classList.toggle('done', finalAllDone);
    if (finalAllDone) {
      finalFinishTitle.innerHTML = `&#x2713; All Cores Entered! Press ${kbdHtml} to Save &amp; Restart`;
      if (finalFinishSub) finalFinishSub.textContent = 'Your per-core undervolt is now saved permanently in BIOS.';
    } else {
      finalFinishTitle.innerHTML = `When finished, press ${kbdHtml} to Save &amp; Restart`;
      if (finalFinishSub) finalFinishSub.textContent = 'Tap each core after typing it in BIOS so you never lose your place.';
    }
  }
}

function onPocketCardKey(ev, key) {
  if (!ev) return;
  if (ev.key === 'Enter' || ev.key === ' ') {
    ev.preventDefault();
    togglePocketCheck(key);
  }
}

function togglePocketCheck(key) {
  if (!key) return;
  pocketCheckedMap[key] = !pocketCheckedMap[key];
  savePocketChecks();
  updatePocketProgressUi();
}

function resetPocketModeChecks(mode) {
  const prefix = (mode === 'final') ? 'core-' : 'step-';
  Object.keys(pocketCheckedMap).forEach(k => {
    if (k.startsWith(prefix)) delete pocketCheckedMap[k];
  });
  savePocketChecks();
  updatePocketProgressUi();
}

function resetPocketChecks() {
  pocketCheckedMap = {};
  savePocketChecks();
  updatePocketProgressUi();
}

function setActiveView(viewName, updateUrl) {
  activeView = (viewName === 'bios') ? 'bios' : ((viewName === 'gpu') ? 'gpu' : 'dashboard');
  document.body.classList.toggle('view-bios', activeView === 'bios');
  document.body.classList.toggle('view-gpu', activeView === 'gpu');
  const tabDash = document.getElementById('navTabDashboard');
  const tabGpu = document.getElementById('navTabGpu');
  const tabBios = document.getElementById('navTabBios');
  if (tabDash) tabDash.classList.toggle('active', activeView === 'dashboard');
  if (tabGpu) tabGpu.classList.toggle('active', activeView === 'gpu');
  if (tabBios) tabBios.classList.toggle('active', activeView === 'bios');
  if (activeView === 'gpu') { loadGpuStatus(); }
  if (updateUrl && window.history && window.history.replaceState) {
    try {
      const targetUrl = activeView === 'bios' ? '/?view=bios' : (activeView === 'gpu' ? '/?view=gpu' : '/');
      window.history.replaceState(null, '', targetUrl);
    } catch {}
  }
}

let gpuState = {
  goal: 'SweetSpot',
  profile: 'Standard',
  safetyMargin: -15,
  stockZero: false,
  manualEdited: false,
  lastSyncedStamp: null,
  core: 0,
  cap: null,
  mem: 0,
  power: 360,
  latest: null
};

const gpuGoalDescMap = {
  SweetSpot: '100% stock boost at min mV & W + GDDR7 knee',
  Quiet: '~90% boost cap · 80% power · ultra-cool & whisper quiet',
  MaxFps: 'Unlocked boost ceiling + max power limit + GDDR7 knee'
};

function getGpuDiscoveryStamp(disc) {
  if (!disc) return '';
  return `${disc.updatedUtc || ''}|${disc.status || ''}|${disc.completedUtc || ''}`;
}

function setGpuGoal(g) {
  gpuState.goal = g;
  gpuState.stockZero = false;
  gpuState.manualEdited = false;
  syncGpuManualDefaults();
  renderGpuUi();
}

function setGpuMargin(m, stockZero) {
  gpuState.stockZero = !!stockZero;
  if (!stockZero) {
    gpuState.safetyMargin = m;
    gpuState.manualEdited = false;
    syncGpuManualDefaults();
  }
  renderGpuUi();
}

function setGpuProfile(p) {
  gpuState.profile = p;
  renderGpuUi();
}

function onGpuLoadSelectedProfile() {
  const sel = document.getElementById('gpuProfileSelect');
  if (!sel || !sel.value) return;
  const profs = (gpuState.latest && Array.isArray(gpuState.latest.profiles)) ? gpuState.latest.profiles : [];
  const chosen = profs.find(p => String(p.id || '') === sel.value);
  if (!chosen) return;
  gpuState.goal = chosen.goalPreset || 'SweetSpot';
  gpuState.stockZero = false;
  gpuState.manualEdited = true;
  gpuState.core = Number(chosen.coreClockOffsetMhz || 0);
  gpuState.cap = chosen.maxLockedClockMhz ? Number(chosen.maxLockedClockMhz) : null;
  gpuState.mem = Number(chosen.memClockOffsetMhz || 0);
  if (chosen.powerLimitWatts) gpuState.power = Math.round(Number(chosen.powerLimitWatts));
  const statusEl = document.getElementById('gpuFooterStatus');
  if (statusEl) statusEl.textContent = `Loaded '${chosen.name || chosen.id}' — click Apply to GPU to activate.`;
  renderGpuUi();
}

function toggleGpuCapUnlock() {
  gpuState.stockZero = false;
  gpuState.manualEdited = true;
  gpuState.cap = gpuState.cap ? null : 2820;
  renderGpuUi();
}

function nudgeGpu(field, delta) {
  gpuState.stockZero = false;
  gpuState.manualEdited = true;
  const caps = (gpuState.latest && gpuState.latest.capabilities) || {};
  if (field === 'core') {
    const lo = caps.coreOffsetMinMhz ?? -1000, hi = caps.coreOffsetMaxMhz ?? 1000;
    gpuState.core = Math.max(lo, Math.min(hi, (gpuState.core || 0) + delta));
  } else if (field === 'cap') {
    const cur = gpuState.cap || 2820;
    gpuState.cap = Math.max(1200, Math.min(3600, cur + delta));
  } else if (field === 'mem') {
    const lo = caps.memOffsetMinMhz ?? -2000, hi = caps.memOffsetMaxMhz ?? 6000;
    gpuState.mem = Math.max(lo, Math.min(hi, (gpuState.mem || 0) + delta));
  } else if (field === 'power') {
    const lo = caps.powerLimitMinW ?? 150, hi = caps.powerLimitMaxW ?? 450;
    gpuState.power = Math.round(Math.max(lo, Math.min(hi, (gpuState.power || 360) + delta)));
  }
  renderGpuUi();
}

function syncGpuManualDefaults() {
  const payload = gpuState.latest || {};
  const caps = payload.capabilities || {};
  const disc = payload.discovery || {};
  const baseClk = (disc.baseline && disc.baseline.coreClockMhz) ? disc.baseline.coreClockMhz : (caps.maxCoreClockMhz ? Math.round((caps.maxCoreClockMhz * 0.91) / 15) * 15 : 2820);
  const defW = caps.powerLimitDefaultW || 360;
  const minW = caps.powerLimitMinW || Math.round(defW * 0.65);
  const maxW = caps.powerLimitMaxW || defW;
  if (gpuState.goal === 'Quiet') {
    gpuState.cap = Math.max(1500, Math.round((baseClk * 0.90) / 15) * 15);
    gpuState.power = Math.max(minW, Math.round(defW * 0.80));
  } else if (gpuState.goal === 'MaxFps') {
    gpuState.cap = null;
    gpuState.power = Math.round(maxW);
  } else {
    gpuState.cap = Math.round(baseClk / 15) * 15;
    gpuState.power = Math.round(defW);
  }
  if (disc.discovered && (disc.discovered.coreClockOffsetMhz || disc.discovered.memClockOffsetMhz)) {
    const memM = gpuState.safetyMargin === 0 ? 0 : (gpuState.safetyMargin <= -30 ? -500 : -250);
    gpuState.core = Math.max(0, (disc.discovered.coreClockOffsetMhz || 0) + gpuState.safetyMargin);
    gpuState.mem = Math.max(0, (disc.discovered.memClockOffsetMhz || 0) + memM);
    if (!gpuState.manualEdited && disc.goalPreset && disc.goalPreset.toLowerCase() === (gpuState.goal || '').toLowerCase()) {
      gpuState.cap = disc.discovered.maxLockedClockMhz ? Number(disc.discovered.maxLockedClockMhz) : null;
      if (disc.discovered.powerLimitWatts) gpuState.power = Math.round(Number(disc.discovered.powerLimitWatts));
    }
  } else if (caps.detected) {
    gpuState.core = caps.coreClockOffsetMhz || 0;
    gpuState.mem = caps.memClockOffsetMhz || 0;
  }
}

async function loadGpuStatus() {
  try {
    const r = await fetch('/api/gpu/status', { cache: 'no-store' });
    if (!r.ok) return;
    const d = await r.json();
    if (!d || !d.ok) return;
    gpuState.latest = d;
    const stamp = getGpuDiscoveryStamp(d.discovery);
    const discoveryChanged = (gpuState.lastSyncedStamp === null) || (stamp !== gpuState.lastSyncedStamp);
    if (discoveryChanged) {
      gpuState.lastSyncedStamp = stamp;
      if (!gpuState.manualEdited) {
        if (d.discovery && d.discovery.goalPreset && (d.discovery.status === 'COMPLETED' || d.discovery.status === 'RUNNING')) {
          gpuState.goal = d.discovery.goalPreset;
        }
        if (d.discovery && d.discovery.tuneProfile && (d.discovery.status === 'COMPLETED' || d.discovery.status === 'RUNNING')) {
          gpuState.profile = d.discovery.tuneProfile;
        }
        if (d.discovery && typeof d.discovery.safetyMarginCoreMhz === 'number' && (d.discovery.status === 'COMPLETED' || d.discovery.status === 'RUNNING')) {
          gpuState.safetyMargin = d.discovery.safetyMarginCoreMhz;
        }
        syncGpuManualDefaults();
      }
    }
    renderGpuUi();
  } catch {}
}

function renderGpuUi() {
  const d = gpuState.latest || {};
  const caps = d.capabilities || {};
  const disc = d.discovery || {};
  const boot = d.bootStartup || {};
  const profs = Array.isArray(d.profiles) ? d.profiles : [];
  const isRun = (disc.status || '').toUpperCase() === 'RUNNING';
  const isDone = (disc.status || '').toUpperCase() === 'COMPLETED';
  const isAborted = (disc.status || '').toUpperCase() === 'ABORTED';
  const isCrashHold = (boot.status || '').toUpperCase() === 'CRASH_HOLD';
  const canMut = d.canMutate !== false;

  const coreVal = gpuState.stockZero ? 0 : (gpuState.core || 0);
  const capVal = gpuState.stockZero ? null : gpuState.cap;
  const memVal = gpuState.stockZero ? 0 : (gpuState.mem || 0);
  const pwrVal = gpuState.stockZero ? (caps.powerLimitDefaultW || 360) : (gpuState.power || 360);

  const el = (id) => document.getElementById(id);
  if (el('gpuHeroCore')) el('gpuHeroCore').textContent = gpuState.stockZero ? 'Stock 0 MHz' : (coreVal >= 0 ? `+${coreVal} MHz` : `${coreVal} MHz`);
  if (el('gpuHeroCoreSub')) el('gpuHeroCoreSub').textContent = `${capVal ? `Cap ${capVal} MHz` : 'Unlocked Boost'}${caps.currentCoreClockMhz ? ` · Live ${caps.currentCoreClockMhz} MHz` : ''}`;

  const mv = (isDone && disc.tuned && disc.tuned.voltageMv && !gpuState.stockZero) ? disc.tuned.voltageMv : (caps.coreVoltageMv || 0);
  const w = (isDone && disc.tuned && disc.tuned.powerWatts && !gpuState.stockZero) ? disc.tuned.powerWatts : (caps.powerDrawWatts || 0);
  const tc = (isDone && disc.tuned && disc.tuned.tempC && !gpuState.stockZero) ? disc.tuned.tempC : (caps.temperatureC || 0);
  if (el('gpuHeroVolt')) el('gpuHeroVolt').textContent = mv > 0 ? `${Math.round(mv)} mV · ${Math.round(w)} W` : (w > 0 ? `${Math.round(w)} W · ${Math.round(tc)}°C` : 'No NVIDIA GPU');
  if (el('gpuHeroVoltSub')) {
    if (isDone && disc.delta && !gpuState.stockZero) {
      el('gpuHeroVoltSub').textContent = `${disc.delta.voltageDeltaMv > 0 ? '+' : ''}${Math.round(disc.delta.voltageDeltaMv)} mV · ${disc.delta.powerDeltaWatts > 0 ? '+' : ''}${Math.round(disc.delta.powerDeltaWatts)} W vs stock · ${Math.round(tc)}°C`;
    } else {
      el('gpuHeroVoltSub').textContent = caps.detected ? `${Math.round(tc)}°C · Limit ${Math.round(caps.powerLimitWatts || 360)} W${caps.nvapiVoltageSupported ? ' · NVAPI live' : ''}` : (caps.error || 'Waiting for NVML...');
    }
  }

  if (el('gpuHeroMem')) el('gpuHeroMem').textContent = memVal >= 0 ? `+${memVal} MHz` : `${memVal} MHz`;
  if (el('gpuHeroMemSub')) {
    if (isDone && disc.tuned && disc.tuned.vramBandwidthGbs && !gpuState.stockZero) {
      el('gpuHeroMemSub').textContent = `Knee ${Math.round(disc.tuned.vramBandwidthGbs)} GB/s`;
    } else {
      el('gpuHeroMemSub').textContent = caps.maxMemClockMhz ? `Max ${caps.maxMemClockMhz} MHz · ECC knee sweep` : 'GDDR7 bandwidth-knee sweep';
    }
  }

  if (el('gpuHeroAb')) {
    if (isRun) { el('gpuHeroAb').textContent = `Phase ${disc.phaseIndex || 0}/4 · ${Math.round(disc.percentComplete || 0)}%`; el('gpuHeroAb').style.color = ''; }
    else if (isDone && disc.delta) { el('gpuHeroAb').textContent = `${(100 + (disc.delta.perfDeltaPct || 0)).toFixed(1)}% Perf`; el('gpuHeroAb').style.color = ''; }
    else if (isAborted) { el('gpuHeroAb').textContent = 'ABORTED'; el('gpuHeroAb').style.color = 'var(--red)'; }
    else if (isCrashHold) { el('gpuHeroAb').textContent = 'CRASH HOLD'; el('gpuHeroAb').style.color = 'var(--red)'; }
    else { el('gpuHeroAb').textContent = caps.vfUndervoltSupported ? 'Ready to Tune' : 'Probe Only'; el('gpuHeroAb').style.color = ''; }
  }
  if (el('gpuHeroAbSub')) {
    if (isRun) el('gpuHeroAbSub').textContent = disc.tdrRecoveryCount ? `Running · ${disc.tdrRecoveryCount} TDR recovered` : 'Automated discovery active';
    else if (isDone && disc.delta) el('gpuHeroAbSub').textContent = `${Math.round(disc.delta.powerDeltaPct || 0)}% W · ${Math.round(disc.delta.tempDeltaC || 0)}°C · Verified`;
    else if (isAborted) el('gpuHeroAbSub').textContent = disc.abortReason || 'Discovery aborted — GPU reset to stock';
    else if (isCrashHold) el('gpuHeroAbSub').textContent = boot.abortReason || 'Pre-commit guard held GPU at stock';
    else el('gpuHeroAbSub').textContent = caps.detected ? `${caps.gpuName} · Driver ${caps.driverVersion || '—'}` : 'Zero MSI Afterburner';
  }

  if (el('gpuHwChip')) {
    const nvmlVer = caps.nvmlClockOffsetV1Supported ? 'NVML v1' : 'NVML';
    el('gpuHwChip').textContent = caps.detected ? `${(caps.gpuName || '').replace(/^NVIDIA GeForce\s+/i, '')} · Driver ${caps.driverVersion || '—'} · ${nvmlVer}` : 'No NVIDIA GPU';
    el('gpuHwChip').className = caps.vfUndervoltSupported ? 'badge ok' : 'badge warn';
  }
  if (el('gpuGoalDesc')) el('gpuGoalDesc').textContent = gpuState.stockZero ? 'Stock 0 preview — factory V/F curve' : (gpuGoalDescMap[gpuState.goal] || '');

  ['SweetSpot', 'Quiet', 'MaxFps'].forEach(k => { const b = el('gpuGoal' + k); if (b) { b.classList.toggle('active', gpuState.goal === k); b.disabled = isRun; } });
  if (el('gpuMargin0')) { el('gpuMargin0').classList.toggle('active', !gpuState.stockZero && gpuState.safetyMargin === 0); el('gpuMargin0').disabled = isRun; }
  if (el('gpuMargin15')) { el('gpuMargin15').classList.toggle('active', !gpuState.stockZero && gpuState.safetyMargin === -15); el('gpuMargin15').disabled = isRun; }
  if (el('gpuMargin30')) { el('gpuMargin30').classList.toggle('active', !gpuState.stockZero && gpuState.safetyMargin === -30); el('gpuMargin30').disabled = isRun; }
  if (el('gpuMarginStock')) { el('gpuMarginStock').classList.toggle('active', gpuState.stockZero); el('gpuMarginStock').disabled = isRun; }
  ['Quick', 'Standard', 'Overnight'].forEach(k => { const b = el('gpuProf' + k); if (b) { b.classList.toggle('active', gpuState.profile === k); b.disabled = isRun; } });
  document.querySelectorAll('#gpuView .gpu-stepper-ctrl button').forEach(b => { b.disabled = isRun || !caps.vfUndervoltSupported; });

  for (let i = 0; i < 5; i++) {
    const ch = el('gpuPhase' + i);
    if (!ch) continue;
    ch.className = 'gpu-phase-chip' + (isDone || (isRun && i < (disc.phaseIndex || 0)) ? ' done' : (isRun && i === (disc.phaseIndex || 0) ? ' active' : ''));
  }
  if (el('gpuProgFill')) el('gpuProgFill').style.width = `${isDone ? 100 : Math.max(0, Math.min(100, disc.percentComplete || 0))}%`;
  if (el('gpuStageLabel')) {
    el('gpuStageLabel').textContent = disc.stageLabel || 'Ready — select goal preset and click Start GPU Finder.';
    el('gpuStageLabel').style.color = isAborted ? 'var(--red)' : (isDone ? 'var(--green)' : '#cbd5e1');
  }

  const startBtn = el('gpuStartStopBtn');
  if (startBtn) {
    startBtn.textContent = isRun ? 'Stop GPU Finder' : 'Start GPU Finder';
    startBtn.className = isRun ? 'btn danger' : 'btn primary';
    startBtn.disabled = !isRun && (!caps.vfUndervoltSupported || !canMut);
  }
  if (el('gpuLogBox') && Array.isArray(disc.steps) && disc.steps.length > 0) {
    el('gpuLogBox').innerHTML = disc.steps.slice(-6).map(s => `<div>[P${s.phaseIndex} ${esc(s.outcome || '')}] ${esc(s.detail || '')}</div>`).join('');
  }

  if (el('gpuValCore')) el('gpuValCore').textContent = coreVal >= 0 ? `+${coreVal} MHz` : `${coreVal} MHz`;
  if (el('gpuValCap')) el('gpuValCap').textContent = capVal ? `${capVal} MHz` : 'Unlocked';
  if (el('gpuValMem')) el('gpuValMem').textContent = memVal >= 0 ? `+${memVal} MHz` : `${memVal} MHz`;
  if (el('gpuValPower')) el('gpuValPower').textContent = `${Math.round(pwrVal)} W`;
  if (el('gpuSavedCountBadge')) el('gpuSavedCountBadge').textContent = `${profs.length} saved`;

  const profSel = el('gpuProfileSelect');
  if (profSel) {
    if (profs.length > 0) {
      const prevVal = profSel.value;
      const sig = profs.map(p => `${p.id || ''}:${p.name || ''}`).join('|');
      if (profSel.getAttribute('data-sig') !== sig) {
        profSel.setAttribute('data-sig', sig);
        profSel.innerHTML = '<option value="">Load .uvgpu...</option>' + profs.map(p => `<option value="${esc(p.id || '')}">${esc(p.name || p.id || 'Profile')}</option>`).join('');
        if (prevVal) profSel.value = prevVal;
      }
      profSel.style.display = 'inline-block';
      profSel.disabled = isRun;
    } else {
      profSel.style.display = 'none';
    }
  }

  if (el('gpuAbSummary') && disc.baseline && disc.baseline.coreClockMhz && disc.tuned && disc.tuned.coreClockMhz) {
    const b = disc.baseline, t = disc.tuned, dl = disc.delta || {};
    el('gpuAbSummary').innerHTML =
      `<div>STOCK: ${b.coreClockMhz} MHz · ${Math.round(b.voltageMv || 0)} mV · ${Math.round(b.powerWatts || 0)} W · ${Math.round(b.tempC || 0)}°C</div>` +
      `<div>TUNED: ${t.coreClockMhz} MHz · ${Math.round(t.voltageMv || 0)} mV · ${Math.round(t.powerWatts || 0)} W · ${Math.round(t.tempC || 0)}°C</div>` +
      `<div style="color:var(--green);font-weight:800;">DELTA: ${dl.voltageDeltaMv > 0 ? '+' : ''}${Math.round(dl.voltageDeltaMv || 0)} mV · ${dl.powerDeltaWatts > 0 ? '+' : ''}${Math.round(dl.powerDeltaWatts || 0)} W (${Math.round(dl.powerDeltaPct || 0)}%) · ${(100 + (dl.perfDeltaPct || 0)).toFixed(1)}% Perf</div>`;
  }

  const stBtn = el('gpuStartupBtn');
  if (stBtn) {
    const on = !!boot.enabled;
    stBtn.textContent = on ? 'Apply GPU on Startup: ON' : 'Apply GPU on Startup: OFF';
    stBtn.className = on ? 'btn primary' : 'btn';
    stBtn.disabled = isRun || !canMut || !caps.vfUndervoltSupported || (gpuState.stockZero && !on);
  }
  if (el('gpuApplyBtn')) el('gpuApplyBtn').disabled = isRun || !canMut || !caps.vfUndervoltSupported;
  if (el('gpuSaveBtn')) el('gpuSaveBtn').disabled = isRun || !canMut || !caps.detected || gpuState.stockZero;
  if (el('gpuResetBtn')) el('gpuResetBtn').disabled = isRun || !canMut || !caps.detected;

  renderGpuSmartUi(d, profs, isRun, canMut, caps);
}

let gpuSmartUiDirty = false;
let gpuSmartLastSig = '';
let gpuSmartRulesDraft = [];

function markGpuSmartDirty() {
  gpuSmartUiDirty = true;
}

function populateGpuSmartSelect(selEl, autoLabel, profs, selectedId) {
  if (!selEl) return;
  while (selEl.firstChild) selEl.removeChild(selEl.firstChild);
  const autoOpt = document.createElement('option');
  autoOpt.value = '';
  autoOpt.textContent = autoLabel;
  selEl.appendChild(autoOpt);
  let matched = false;
  for (let i = 0; i < profs.length; i++) {
    const p = profs[i];
    const opt = document.createElement('option');
    const idVal = String(p.id || '');
    opt.value = idVal;
    const capTxt = p.maxLockedClockMhz ? `@${p.maxLockedClockMhz}` : 'Unlocked';
    const coreTxt = (p.coreClockOffsetMhz || 0) >= 0 ? `+${p.coreClockOffsetMhz || 0}` : `${p.coreClockOffsetMhz || 0}`;
    opt.textContent = `${p.name || p.id} (${coreTxt} ${capTxt})`;
    selEl.appendChild(opt);
    if (selectedId && idVal === selectedId) matched = true;
  }
  selEl.value = matched ? selectedId : '';
}

function renderGpuSmartChips(canMut) {
  const wrap = document.getElementById('gpuSmartRuleChips');
  if (!wrap) return;
  while (wrap.firstChild) wrap.removeChild(wrap.firstChild);
  if (!gpuSmartRulesDraft.length) {
    const hint = document.createElement('span');
    hint.className = 'subtitle';
    hint.textContent = 'No pinned .exe overrides — telemetry automatically detects CPU-bound games, 4K GPU-bound games, and local AI.';
    wrap.appendChild(hint);
    return;
  }
  for (let i = 0; i < gpuSmartRulesDraft.length; i++) {
    const rule = gpuSmartRulesDraft[i];
    const chip = document.createElement('span');
    chip.className = 'gpu-rule-chip';
    const lbl = document.createElement('span');
    lbl.textContent = `${rule.exeName} -> ${rule.targetTier}`;
    chip.appendChild(lbl);
    if (canMut) {
      const rmBtn = document.createElement('button');
      rmBtn.type = 'button';
      rmBtn.setAttribute('aria-label', `Remove ${rule.exeName}`);
      rmBtn.textContent = '×';
      rmBtn.addEventListener('click', () => onGpuSmartRemoveRule(rule.exeName));
      chip.appendChild(rmBtn);
    }
    wrap.appendChild(chip);
  }
}

function renderGpuSmartUi(d, profs, isRun, canMut, caps) {
  const sm = (d && d.smartSwitcher) || {};
  const enabled = !!sm.enabled;
  const st = String(sm.status || (enabled ? 'STANDBY' : 'DISABLED')).toUpperCase();
  const tier = sm.activeTier || '';
  const el = (id) => document.getElementById(id);

  const badge = el('gpuSmartBadge');
  if (badge) {
    if (st === 'ACTIVE') {
      badge.textContent = tier ? `ACTIVE · ${tier}` : 'ACTIVE';
      badge.className = 'badge ok';
    } else if (st === 'SAFE_HOLD') {
      badge.textContent = 'SAFE HOLD';
      badge.className = 'badge warn';
    } else if (st === 'PAUSED_DISCOVERY') {
      badge.textContent = 'PAUSED';
      badge.className = 'badge warn';
    } else if (enabled) {
      badge.textContent = 'STANDBY';
      badge.className = 'badge';
    } else {
      badge.textContent = 'OFF';
      badge.className = 'badge';
    }
  }

  const toggleBtn = el('gpuSmartToggleBtn');
  if (toggleBtn) {
    toggleBtn.textContent = enabled ? 'Smart Auto-Pilot: ON' : 'Smart Auto-Pilot: OFF';
    toggleBtn.className = enabled ? 'btn primary' : 'btn';
    toggleBtn.disabled = isRun || !canMut || (!enabled && !caps.vfUndervoltSupported);
  }

  const tel = el('gpuSmartTelemetry');
  if (tel) {
    if (enabled && (st === 'ACTIVE' || st === 'SAFE_HOLD' || st === 'PAUSED_DISCOVERY')) {
      const reason = sm.regimeReason || 'Monitoring live workload...';
      const metrics = `GPU ${sm.gpuUtilPct || 0}% (Norm ${Math.round(sm.normalizedGpuDemandPct || 0)}%) · CPU Top-4 ${Math.round(sm.cpuTop4Pct || 0)}% · ${sm.liveCoreClockMhz || 0} MHz · ${Math.round(sm.livePowerWatts || 0)}W · ${sm.liveTempC || 0}°C · Switches: ${sm.switchCount || 0}`;
      tel.textContent = `${reason}  |  ${metrics}`;
    } else {
      tel.textContent = 'Automatically switches Quiet (idle / CPU-bound) ↔ Sweet-Spot (balanced / local AI GDDR7) ↔ Max FPS (4K / RT GPU-bound) with zero UAC popups.';
    }
  }

  const rulesArr = Array.isArray(sm.appRules) ? sm.appRules : [];
  const sig = JSON.stringify({
    p: profs.map(p => `${p.id || ''}:${p.name || ''}`),
    q: sm.quietProfileId || '',
    s: sm.sweetSpotProfileId || '',
    m: sm.maxFpsProfileId || '',
    r: rulesArr
  });
  if (!gpuSmartUiDirty && sig !== gpuSmartLastSig) {
    gpuSmartLastSig = sig;
    gpuSmartRulesDraft = rulesArr.map(r => ({ exeName: String(r.exeName || ''), targetTier: String(r.targetTier || 'SweetSpot') }));
    populateGpuSmartSelect(el('gpuSmartQuietSel'), 'Auto (Best Quiet)', profs, sm.quietProfileId || '');
    populateGpuSmartSelect(el('gpuSmartSweetSel'), 'Auto (Best Sweet-Spot)', profs, sm.sweetSpotProfileId || '');
    populateGpuSmartSelect(el('gpuSmartMaxSel'), 'Auto (Best Max FPS)', profs, sm.maxFpsProfileId || '');
    renderGpuSmartChips(canMut);
  }

  ['gpuSmartQuietSel', 'gpuSmartSweetSel', 'gpuSmartMaxSel', 'gpuSmartRuleExe', 'gpuSmartRuleTier', 'gpuSmartAddRuleBtn', 'gpuSmartSaveCfgBtn'].forEach(id => {
    const c = el(id);
    if (c) c.disabled = !canMut;
  });
}

function onGpuSmartToggle() {
  const on = !!(gpuState.latest && gpuState.latest.smartSwitcher && gpuState.latest.smartSwitcher.enabled);
  return postGpuApi('/api/gpu/smart', { action: 'toggle', enable: !on });
}

function onGpuSmartAddRule() {
  const exeEl = document.getElementById('gpuSmartRuleExe');
  const tierEl = document.getElementById('gpuSmartRuleTier');
  const statusEl = document.getElementById('gpuFooterStatus');
  const raw = (exeEl && exeEl.value ? exeEl.value : '').trim();
  if (!/^[A-Za-z0-9._\- ()]{1,80}\.exe$/i.test(raw) || raw.includes('..')) {
    if (statusEl) statusEl.textContent = 'Enter a clean .exe filename only (e.g. cs2.exe, no folder paths).';
    return;
  }
  const tier = (tierEl && tierEl.value) ? tierEl.value : 'Quiet';
  const idx = gpuSmartRulesDraft.findIndex(r => r.exeName.toLowerCase() === raw.toLowerCase());
  if (idx >= 0) gpuSmartRulesDraft[idx].targetTier = tier;
  else gpuSmartRulesDraft.push({ exeName: raw, targetTier: tier });
  if (exeEl) exeEl.value = '';
  gpuSmartUiDirty = true;
  renderGpuSmartChips(true);
  if (statusEl) statusEl.textContent = `Pinned ${raw} -> ${tier}. Click Save Rules to persist.`;
}

function onGpuSmartRemoveRule(exeName) {
  gpuSmartRulesDraft = gpuSmartRulesDraft.filter(r => r.exeName.toLowerCase() !== String(exeName || '').toLowerCase());
  gpuSmartUiDirty = true;
  renderGpuSmartChips(true);
}

async function onGpuSmartSaveConfig() {
  const q = document.getElementById('gpuSmartQuietSel')?.value || '';
  const s = document.getElementById('gpuSmartSweetSel')?.value || '';
  const m = document.getElementById('gpuSmartMaxSel')?.value || '';
  const ok = await postGpuApi('/api/gpu/smart', {
    action: 'saveConfig',
    quietProfileId: q,
    sweetSpotProfileId: s,
    maxFpsProfileId: m,
    appRules: gpuSmartRulesDraft
  });
  if (ok) {
    gpuSmartUiDirty = false;
    gpuSmartLastSig = '';
    await loadGpuStatus();
  }
  return ok;
}

async function postGpuApi(path, payload) {
  const statusEl = document.getElementById('gpuFooterStatus');
  try {
    const r = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Undervolty-UI': '1' },
      body: JSON.stringify(payload || {})
    });
    const d = await r.json();
    if (statusEl) statusEl.textContent = d.message || d.error || (r.ok ? 'Done.' : 'Failed.');
    await loadGpuStatus();
    return !!(r.ok && d && d.ok);
  } catch (err) {
    if (statusEl) statusEl.textContent = 'Request failed: ' + (err && err.message ? err.message : err);
    return false;
  }
}

function getEffectiveGpuPending() {
  const caps = (gpuState.latest && gpuState.latest.capabilities) || {};
  if (gpuState.stockZero) {
    return { core: 0, cap: 0, mem: 0, power: caps.powerLimitDefaultW || 360 };
  }
  return { core: gpuState.core || 0, cap: gpuState.cap || 0, mem: gpuState.mem || 0, power: gpuState.power || (caps.powerLimitDefaultW || 360) };
}

function onGpuStartStop() {
  const isRun = gpuState.latest && gpuState.latest.discovery && (gpuState.latest.discovery.status || '').toUpperCase() === 'RUNNING';
  if (isRun) return postGpuApi('/api/gpu/stop', {});
  return postGpuApi('/api/gpu/start', { goal: gpuState.goal, profile: gpuState.profile, safetyMarginCoreMhz: gpuState.safetyMargin });
}

function applyGpuResetUiState(preserveTunedValues) {
  const caps = (gpuState.latest && gpuState.latest.capabilities) || {};
  gpuState.stockZero = true;
  if (!preserveTunedValues) {
    gpuState.manualEdited = true;
    gpuState.core = 0;
    gpuState.cap = null;
    gpuState.mem = 0;
    if (caps.powerLimitDefaultW) gpuState.power = Math.round(caps.powerLimitDefaultW);
  }
  const stEl = document.getElementById('gpuFooterStatus');
  if (stEl) {
    stEl.textContent = preserveTunedValues
      ? 'Paused live GPU at factory stock (0 / 0 — tuned values kept).'
      : 'GPU reset to factory stock (0 / 0, unlocked clocks, default power).';
  }
  renderGpuUi();
}

async function runGpuResetInternal(preserveTunedValues) {
  const ok = await postGpuApi('/api/gpu/reset', {});
  if (ok) {
    applyGpuResetUiState(preserveTunedValues);
  }
  return ok;
}

function onGpuApply() {
  if (gpuState.stockZero) return runGpuResetInternal(true);
  const p = getEffectiveGpuPending();
  return postGpuApi('/api/gpu/apply', { coreClockOffsetMhz: p.core, maxLockedClockMhz: p.cap, memClockOffsetMhz: p.mem, powerLimitWatts: p.power });
}

async function onGpuReset() {
  return runGpuResetInternal(false);
}

function onGpuSave() {
  if (gpuState.stockZero) {
    const stEl = document.getElementById('gpuFooterStatus');
    if (stEl) stEl.textContent = 'Select a tuned margin (+0 / -15 / -30) before saving a .uvgpu.json profile.';
    return false;
  }
  const p = getEffectiveGpuPending();
  return postGpuApi('/api/gpu/save', { coreClockOffsetMhz: p.core, maxLockedClockMhz: p.cap, memClockOffsetMhz: p.mem, powerLimitWatts: p.power, goalPreset: gpuState.goal, safetyMarginCoreMhz: gpuState.safetyMargin });
}

function onGpuStartupToggle() {
  const on = !!(gpuState.latest && gpuState.latest.bootStartup && gpuState.latest.bootStartup.enabled);
  if (!on && gpuState.stockZero) {
    const stEl = document.getElementById('gpuFooterStatus');
    if (stEl) stEl.textContent = 'Select a tuned margin (+0 / -15 / -30) before enabling GPU Startup Auto-Apply.';
    return false;
  }
  const p = getEffectiveGpuPending();
  return postGpuApi('/api/gpu/startup', { enable: !on, coreClockOffsetMhz: p.core, maxLockedClockMhz: p.cap, memClockOffsetMhz: p.mem, powerLimitWatts: p.power, goalPreset: gpuState.goal });
}

function onViewTabClick(ev, viewName) {
  if (ev) ev.preventDefault();
  setActiveView(viewName, true);
  return false;
}

function renderBiosPocket(d) {
  if (!d) return;
  try { localStorage.setItem('undervolty_last_status_v1', JSON.stringify(d)); } catch {}
  if (d.biosCheatSheetText) latestBiosCheatSheet = d.biosCheatSheetText;
  const adv = d.advisor || {};
  const bg = d.biosGuide || {};
  const hw = d.hardware || {};
  const isMismatch = !!d.cpuMismatchWithSavedState;
  const rawCpu = (isMismatch && d.liveCpuName)
    ? d.liveCpuName
    : (hw.cpuName || d.liveCpuName || adv.cpuName || 'AMD Ryzen AM5');
  const cpuName = formatShortCpuName(rawCpu) || rawCpu;
  const mbName = hw.mbName || d.liveMbName || adv.mbName || 'AM5 Motherboard';
  const biosVer = hw.biosVersion || d.liveBiosVersion || '';
  const mbDisp = biosVer ? `${mbName} • BIOS ${biosVer}` : mbName;
  const vendor = adv.vendor || bg.vendor || 'AM5';
  const helpers = resolvePocketEntryHelpers(vendor, adv, bg);
  pocketSaveKey = helpers.saveKey || 'F10';
  const viewEl = document.getElementById('biosPocketView');
  if (viewEl) viewEl.setAttribute('data-save-key', pocketSaveKey);

  const hwBar = document.getElementById('biosPocketHardware');
  if (hwBar) {
    hwBar.innerHTML = `<div class="bp-hw-cpu">${esc(cpuName)}</div><div class="bp-hw-mb">${esc(mbDisp)}</div>`;
  }

  const vendorBadge = document.getElementById('bpBoardVendorBadge');
  if (vendorBadge) vendorBadge.textContent = vendor;

  const enterPillsEl = document.getElementById('bpHowToEnterPills');
  if (enterPillsEl) {
    const enterItems = [
      `<div class="bp-enter-pill"><span class="bp-enter-num">1</span><span class="bp-enter-txt">Restart PC</span></div>`,
      `<div class="bp-enter-pill"><span class="bp-enter-num">2</span><span class="bp-enter-txt">Tap <kbd class="bp-kbd">${esc(helpers.entryKey)}</kbd> repeatedly</span></div>`
    ];
    if (helpers.advHint) {
      enterItems.push(`<div class="bp-enter-pill"><span class="bp-enter-num">3</span><span class="bp-enter-txt">Press <kbd class="bp-kbd">F7</kbd> (Advanced Mode)</span></div>`);
    }
    enterPillsEl.innerHTML = enterItems.join('');
  }

  const steps = Array.isArray(adv.biosChecklist) ? adv.biosChecklist : [];
  const verifiedCount = steps.filter(s => s.liveVerifyStatus === 'Verified').length;
  const readyBadge = document.getElementById('bpReadinessBadge');
  const st = d.status || 'IDLE';
  const cores = Array.isArray(d.cores) ? d.cores : [];
  const verifiedCores = cores.filter(c => c.finalCo !== null && c.finalCo !== undefined);
  const hasFinalCores = (st === 'COMPLETED' && !d.cpuMismatchWithSavedState && verifiedCores.length > 0);
  if (readyBadge) {
    if (hasFinalCores) {
      readyBadge.className = 'badge ok';
      readyBadge.textContent = 'Final Tune Ready';
    } else if (steps.length > 0 && verifiedCount === steps.length) {
      readyBadge.className = 'badge ok';
      readyBadge.textContent = '✓ Ready to Tune';
    } else {
      readyBadge.className = 'badge warn';
      readyBadge.textContent = 'Before Tuning';
    }
  }

  const finalSub = document.getElementById('bpModeFinalSub');
  if (finalSub) {
    finalSub.textContent = hasFinalCores ? `${verifiedCores.length} Cores Ready` : 'After Tune';
  }
  if (!pocketUserPickedMode) {
    setPocketMode(hasFinalCores ? 'final' : 'prep', false);
  }

  const listEl = document.getElementById('biosPocketChecklist');
  if (listEl && steps.length > 0) {
    listEl.innerHTML = steps.map(s => {
      const num = s.stepNumber ?? 1;
      const key = 'step-' + num;
      const isChk = !!pocketCheckedMap[key];
      const needsChg = (s.needsBiosChange !== undefined && s.needsBiosChange !== null)
        ? !!s.needsBiosChange
        : (s.liveVerifyStatus === 'ActionNeeded');
      const stCls = s.liveVerifyStatus === 'Verified' ? 'ok' : ((needsChg || s.liveVerifyStatus === 'ActionNeeded') ? 'warn' : 'info');
      const stTxt = s.liveVerifyStatus === 'Verified' ? 'Already OK' : ((needsChg || s.liveVerifyStatus === 'ActionNeeded') ? 'Set in BIOS' : 'Verify');
      const crumbs = Array.isArray(s.breadcrumbPills) ? s.breadcrumbPills : [];
      const crumbHtml = crumbs.map(c => `<span class="bp-crumb">${esc(c)}</span>`).join('<span class="bp-sep">&rsaquo;</span>');
      const whyTxt = s.plainStatusText || s.whyShort || '';
      return `<div class="bp-step${isChk ? ' checked' : ''}" role="checkbox" aria-checked="${isChk ? 'true' : 'false'}" tabindex="0" data-step-key="${esc(key)}" data-step-num="${esc(num)}" data-orig-status-text="${esc(stTxt)}" data-orig-status-cls="${esc(stCls)}" onclick="togglePocketCheck('${esc(key)}')" onkeydown="onPocketCardKey(event, '${esc(key)}')">
        <div class="bp-step-top">
          <div class="bp-step-title"><span class="bp-num">${isChk ? '✓' : esc(num)}</span><span>${esc(getPocketStepTitle(s))}</span></div>
          <span class="bp-status ${isChk ? 'ok' : stCls}">${isChk ? '✓ Done' : esc(stTxt)}</span>
        </div>
        <div class="bp-crumbs">${crumbHtml}</div>
        <div class="bp-target">${esc(s.targetValuePill || '')}</div>
        <div class="bp-why">${esc(whyTxt)}</div>
      </div>`;
    }).join('');
  }

  const wdTipEl = document.getElementById('bpWatchdogTip');
  if (wdTipEl) {
    const wd = (adv && adv.watchdogTimerGuidance) ? adv.watchdogTimerGuidance : null;
    const defaultWdPath = (vendor === 'ASUS')
      ? 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable & NBIO / DF Watchdog Timer'
      : (vendor === 'MSI')
        ? 'Settings -> Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable'
        : (vendor === 'Gigabyte')
          ? 'Settings -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable'
          : 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable';
    const wdPath = (wd && wd.biosPath) ? String(wd.biosPath) : defaultWdPath;
    wdTipEl.innerHTML = `<div class="bp-tip-hdr"><span class="bp-tip-title">Core Watchdog Timer = 2.68s</span><span class="bp-tip-pill">Optional Safety Tip</span></div>`
      + `<div class="bp-tip-path">${esc(wdPath)}</div>`
      + `<div class="bp-tip-desc">Turns silent hard-hangs into automatic resets for unattended crash recovery; zero performance overhead.</div>`;
  }

  const crumbsEl = document.getElementById('bpFinalBreadcrumbs');
  if (crumbsEl) {
    const rawPath = String(bg.curveOptimizerPath || 'Precision Boost Overdrive -> Curve Optimizer');
    const segs = rawPath.split(/\s*(?:->|→|›)\s*/).filter(Boolean);
    const finalSegs = segs.length > 0 ? segs : ['Precision Boost Overdrive', 'Curve Optimizer'];
    crumbsEl.innerHTML = finalSegs.map(seg => `<span class="bp-crumb">${esc(seg)}</span>`).join('<span class="bp-sep">&rsaquo;</span>')
      + '<span class="bp-sep">&rsaquo;</span><span class="bp-crumb bp-crumb-end">Per Core</span>';
  }

  const finalPanel = document.getElementById('bpFinalPanel');
  const coGrid = document.getElementById('bpFinalCoGrid');
  const pboLine = document.getElementById('bpPboLine');
  const copyBtn = document.getElementById('bpCopyBiosBtn');
  if (finalPanel) finalPanel.classList.toggle('bp-no-final', !hasFinalCores);
  if (coGrid && pboLine) {
    if (hasFinalCores) {
      const pbo = d.pboEnvelope || {};
      const cs = d.curveShaper || {};
      const thermTxt = Math.round(hw.effectiveMaxTempC || effectiveMaxTempC || 92);
      const hasCustomPpt = (pbo.ppt !== null && pbo.ppt !== undefined && Number(pbo.ppt) > 0);
      const csSpec = (cs && cs.tuned && cs.spec) ? String(cs.spec).trim() : '';
      pboLine.style.display = 'block';
      pboLine.innerHTML = (hasCustomPpt
        ? `Power Limit: <strong>${esc(pbo.ppt)}W</strong> &bull; Thermal Limit: <strong>${thermTxt}&deg;C</strong>`
        : `Thermal Limit: <strong>${thermTxt}&deg;C</strong> &bull; Leave PBO Limits on <strong>Motherboard / Auto</strong>`)
        + (csSpec ? `<br>Zen 5 Curve Shaper: <strong>${esc(csSpec)}</strong> (Low Temp = 0)` : '');
      if (copyBtn) copyBtn.style.display = latestBiosCheatSheet ? 'inline-flex' : 'none';
      coGrid.innerHTML = verifiedCores.map(c => {
        const cKey = 'core-' + c.logicalCore;
        const isChk = !!pocketCheckedMap[cKey];
        const isPos = Number(c.finalCo) > 0;
        const valTxt = `${isPos ? 'Positive' : 'Negative'} ${Math.abs(Number(c.finalCo))}`;
        return `<div class="bp-co-card${isChk ? ' checked' : ''}" role="checkbox" aria-checked="${isChk ? 'true' : 'false'}" tabindex="0" data-core-key="${esc(cKey)}" onclick="togglePocketCheck('${esc(cKey)}')" onkeydown="onPocketCardKey(event, '${esc(cKey)}')">
          <div class="bp-co-top"><span class="bp-co-core">Core ${esc(c.logicalCore)}</span><span class="bp-co-chk" aria-hidden="true">&#x2713;</span></div>
          <div class="bp-co-val${isPos ? ' pos' : ''}">${esc(valTxt)}</div>
        </div>`;
      }).join('');
    } else {
      if (copyBtn) copyBtn.style.display = 'none';
      pboLine.style.display = 'none';
      pboLine.textContent = '';
      coGrid.innerHTML = '';
    }
  }

  updatePocketProgressUi();
}

async function loadStatus() {
  const d = await fetchJsonWithTimeout('/api/status', 8500);
  renderBiosPocket(d);

  const sb = document.getElementById('statusBadge');
  const st = d.status || 'IDLE';
  sb.className = 'badge ' + (st === 'COMPLETED' ? 'ok' : (st.startsWith('ABORTED') ? 'err' : (st === 'PAUSED' ? 'warn' : (st === 'IDLE' ? '' : 'run'))));
  sb.innerHTML = `<span class="pulse" style="background:${st==='COMPLETED'?'var(--green)':st.startsWith('ABORTED')?'var(--red)':st==='PAUSED'?'var(--amber)':st==='IDLE'?'var(--muted)':'var(--accent)'}"></span>${esc(st)}${d.activeProcessRunning ? ' (Live PID)' : ''}`;

  document.getElementById('profileBadge').textContent = 'Profile: ' + (d.profileName || 'None');
  const lanEl = document.getElementById('lanBadge');
  if (d.lanUrl) {
    lanEl.style.display = 'inline-flex';
    lanEl.textContent = 'LAN: ' + d.lanUrl;
  } else {
    lanEl.style.display = 'none';
  }
  const isLocalHost = (window.location.hostname === '127.0.0.1' || window.location.hostname === 'localhost' || window.location.hostname === '::1');
  isHostBrowser = isLocalHost;
  const isRunningNow = !!(d.activeProcessRunning || st === 'RUNNING');
  const activeProf = d.profileName || '';
  currentRunActive = isRunningNow;
  latestRunStatus = st;
  latestCompletedProfile = (st === 'COMPLETED' ? activeProf : '');
  upgradableTargets = Array.isArray(d.upgradableTargets) ? d.upgradableTargets : [];
  completedSourceProfile = d.completedSourceProfile || '';
  cpuMismatchActive = !!d.cpuMismatchWithSavedState;
  liveCpuNameStr = d.liveCpuName || '';
  latestUserSafetyAdd = Number(d.userSafetyAddCo || 0);
  latestCoresSnapshot = Array.isArray(d.cores) ? d.cores : [];
  latestStatusSnapshot = d;
  const nextDeeperProf = (st === 'COMPLETED' && !cpuMismatchActive) ? getNextDeeperProfile(activeProf) : '';

  const cpuBox = document.getElementById('cpuMismatchBox');
  if (cpuBox) {
    if (cpuMismatchActive) {
      cpuBox.style.display = 'block';
      const oldCpuName = d.hardware?.cpuName || 'Previous CPU';
      cpuBox.innerHTML = `<div style="font-size:15px;font-weight:800;color:#38bdf8;margin-bottom:4px;">New CPU Detected &mdash; Ready for Fresh Tune</div>
        <div style="font-size:13px;color:#e0f2fe;">Installed CPU: <strong>${esc(liveCpuNameStr || 'New AM5 CPU')}</strong> &bull; Saved state belongs to: <strong>${esc(oldCpuName)}</strong></div>
        <div style="font-size:12px;color:#bae6fd;margin-top:4px;">Your previous CPU's completed tune is safely preserved in <strong>Saved Local Tune History</strong>. Starting a fresh run will archive the old state automatically and tune your new CPU cleanly from CO=0.</div>`;
    } else {
      cpuBox.style.display = 'none';
    }
  }

  const pcBox = document.getElementById('postCrashBox');
  const bSt = d.bootAutoApplyStatus || null;
  const pca = d.postCrashAlert || null;
  const showPostCrash = !!((pca && pca.active && !pca.acknowledged) || (bSt && (bSt.effectiveState === 'POST_CRASH_HOLD' || bSt.effectiveState === 'TRIPPED')));
  if (pcBox) {
    if (showPostCrash) {
      pcBox.style.display = 'block';
      const recAdd = pca?.recommendedSafetyAddCo ?? Math.min(15, latestUserSafetyAdd + 2);
      const attrCore = (pca && pca.attributedCore !== undefined && pca.attributedCore !== null) ? Number(pca.attributedCore) : -1;
      const reasonTxt = (pca && pca.reason) || (bSt && bSt.detail) || 'Unexpected OS crash detected after Curve Optimizer was applied; holding safely at stock CO=0.';
      const coreBtnHtml = (isLocalHost && attrCore >= 0)
        ? `<button class="btn primary" onclick="bumpSingleCoreAndReapply(${attrCore})">Take Core ${attrCore} Up +2 Only &amp; Re-Apply</button>`
        : '';
      const actionsHtml = isLocalHost
        ? `<div class="actions" style="margin-top:10px;">
            <button class="btn primary" onclick="applySafetyDial(${recAdd})">Take All Cores Up +2 (+${recAdd}) &amp; Re-Apply</button>
            ${coreBtnHtml}
            <button class="btn" onclick="dismissCrashAlert(true)">Re-Apply Previous CO (Unrelated Crash)</button>
            <button class="btn danger" onclick="pauseAtStockNow()">Stay at Stock CO=0</button>
          </div>`
        : `<div style="font-size:12px;color:#fde68a;margin-top:6px;">Open Undervolty on the host PC to choose a recovery action.</div>`;
      pcBox.innerHTML = `<div style="font-size:15px;font-weight:800;color:#fca5a5;margin-bottom:4px;">Post-Crash Startup Protection Active &mdash; Holding Safely at Stock CO=0</div>
        <div style="font-size:13px;color:#fee2e2;">${esc(reasonTxt)}</div>${actionsHtml}`;
    } else {
      pcBox.style.display = 'none';
    }
  }

  if (isRunningNow && activeProf) {
    userPickedProfile = false;
    selectProfile(activeProf, true);
  } else if (!userPickedProfile) {
    if (cpuMismatchActive) {
      const freshChk = document.getElementById('optFresh');
      if (freshChk) freshChk.checked = true;
      selectProfile('Standard', true);
    } else if (st === 'COMPLETED') {
      // Auto-select the next step up (Express->Standard->Overnight->FullWeek), or deselect all after FullWeek!
      selectProfile(nextDeeperProf, true);
    } else {
      selectProfile(activeProf || 'Standard', true);
    }
  } else {
    updateUpgradeToggleUi();
  }

  document.querySelectorAll('.prof-opt').forEach(el => {
    const pName = el.dataset.profile;
    const isThisLive = (isRunningNow && pName === activeProf);
    el.classList.toggle('is-live', isThisLive);
    el.classList.toggle('is-done', !isRunningNow && !cpuMismatchActive && st === 'COMPLETED' && pName === activeProf);
    el.classList.toggle('is-next', !isRunningNow && !cpuMismatchActive && st === 'COMPLETED' && !!nextDeeperProf && pName === nextDeeperProf);
    el.classList.toggle('dimmed', (isRunningNow && !isThisLive) || (!isLocalHost && !isThisLive && pName !== selectedProfile));
  });

  const ctrlTitle = document.getElementById('controlTitle');
  const ctrlSub = document.getElementById('controlSub');
  const togglesEl = document.getElementById('launchToggles');
  const lb = document.getElementById('launchBtn');
  const sbBtn = document.getElementById('stopBtn');
  if (sbBtn) sbBtn.style.display = isRunningNow ? 'inline-flex' : 'none';
  if (isRunningNow) {
    ctrlTitle.textContent = 'Active Run Control';
    ctrlSub.textContent = 'Currently running: ' + (activeProf || 'Active Profile') + ' • Pause safely anytime (resets CO=0, progress saved to resume later)';
    togglesEl.style.display = 'none';
    if (!isLocalHost) {
      lb.style.display = 'none';
    } else {
      lb.style.display = 'inline-flex';
      lb.disabled = true;
      lb.style.opacity = '0.55';
      lb.style.cursor = 'not-allowed';
      lb.textContent = 'Currently Running: ' + (activeProf || 'Active');
    }
  } else if (!isLocalHost) {
    ctrlTitle.textContent = 'Run Status (LAN Monitor View)';
    ctrlSub.textContent = 'Start new tuning runs directly on the host PC';
    togglesEl.style.display = 'none';
    lb.style.display = 'inline-flex';
    lb.disabled = true;
    lb.style.opacity = '0.5';
    lb.style.cursor = 'not-allowed';
    lb.textContent = 'LAN Monitor View (Launch on Host PC)';
  } else {
    ctrlTitle.textContent = 'Launch & Run Control';
    ctrlSub.textContent = 'Host PC elevated launcher • Zero AutoLogon needed';
    togglesEl.style.display = 'flex';
    lb.style.display = 'inline-flex';
    lb.disabled = false;
    lb.style.opacity = '1';
    lb.style.cursor = 'pointer';
    updateUpgradeToggleUi();
  }

  // Render Silicon V/F Memory & BCLK2 Sweet-Spot Predictor card
  renderSiliconIntelligence(d.siliconIntelligence);

  // Render Silicon Lottery Rank & Opt-In Anonymous Analytics card
  const pubLink = document.getElementById('slPublicStatsLink');
  if (pubLink) {
    const baseStatsUrl = d.publicStatsUrl || 'https://undervolty-api.undervolty.workers.dev/stats';
    pubLink.href = (d.hardware && d.hardware.cpuName) ? (baseStatsUrl + '?cpu=' + encodeURIComponent(d.hardware.cpuName)) : baseStatsUrl;
  }
  const tc = d.telemetryConsent || {};
  const sl = d.siliconLottery || null;
  const cb = document.getElementById('telemConsentBadge');
  cb.className = 'badge ' + (tc.optedIn ? 'ok' : '');
  cb.textContent = tc.optedIn ? 'Opted In (Anonymous)' : (tc.hasDecision ? 'Opted Out (Disabled)' : 'Opt-In Required (Off)');
  const slBody = document.getElementById('slRankBody');
  const slBtn = document.getElementById('slSubmitBtn');
  const optOutBtn = document.getElementById('slOptOutBtn');
  optOutBtn.style.display = (isLocalHost && tc.optedIn) ? 'inline-flex' : 'none';
  const liveBclkSl = Number(sl?.bclkMhz || d.hardware?.bclkMhz || 100);
  const isEclkSl = !!(sl && (sl.isEclkOverclock || liveBclkSl > 100.5));
  if (sl && (sl.percentile !== undefined || isEclkSl)) {
    const pctNum = Math.max(1, Math.min(99, Number(sl.percentile) || 50));
    const topPct = sl.topPercent ?? Math.max(1, 100 - pctNum);
    const top10Co = sl.cohortTop10Co ?? sl.cohortP10Co ?? '—';
    if (isEclkSl) {
      const peakFmax = Number(sl.truePeakFmaxMhz || d.hardware?.truePeakFmaxMhz || 0);
      const avgCoNum = Number(sl.yourAvgCo ?? 0);
      const avgCoFmt = (avgCoNum > 0 ? '+' : '') + avgCoNum.toFixed(2);
      const equiv100 = (sl.equiv100AvgCo !== undefined && sl.equiv100AvgCo !== null)
        ? Number(sl.equiv100AvgCo)
        : Math.max(-50, Math.min(30, Math.round((avgCoNum - ((8.0 * (liveBclkSl - 100.0)) + (0.45 * Math.pow(Math.max(0.0, liveBclkSl - 102.5), 2)))) * 100) / 100));
      const equivFmt = (equiv100 > 0 ? '+' : '') + equiv100.toFixed(1);
      const eclkTier = (sl.isEclkOverclock && sl.tier) ? sl.tier : (`eCLK Overclock (${liveBclkSl.toFixed(1)} MHz)`);
      const vfSuffix = sl.vfTier
        ? ` &mdash; ${esc(sl.vfTier)} (Top ${esc(topPct)}% V/F)`
        : (sl.isEclkOverclock && sl.percentile !== undefined ? ` &mdash; Top ${esc(topPct)}% V/F` : (peakFmax ? ` &mdash; ~${esc(peakFmax)} MHz Peak Boost` : ''));
      const gaugeHtml = (sl.isEclkOverclock && sl.percentile !== undefined)
        ? `<div class="sl-gauge"><div class="sl-dot" style="left:${pctNum}%"></div></div>`
        : '';
      const stockRefSpan = (sl.verifiedStock100AvgCo !== undefined && sl.verifiedStock100AvgCo !== null)
        ? `<span>Stock 100 MHz CO: <strong class="mono">${esc(sl.verifiedStock100AvgCo)}</strong></span>`
        : '';
      const sumTxt = (sl.isEclkOverclock && sl.summary)
        ? sl.summary
        : `Positive Curve Optimizer (${avgCoFmt}) supplies required V/F voltage headroom for ${liveBclkSl.toFixed(1)} MHz asynchronous eCLK overclocking${peakFmax ? ' (~' + peakFmax + ' MHz peak)' : ''} and is tracked separately from stock 100 MHz undervolt averages.`;
      slBody.innerHTML = `
        <div style="font-size:19px;font-weight:800;color:#e9d5ff;margin-bottom:4px;">${esc(eclkTier)}${vfSuffix}</div>
        ${gaugeHtml}
        <div style="display:flex;flex-wrap:wrap;gap:16px;font-size:13px;color:#cbd5e1;margin-top:6px;">
          <span>eCLK: <strong class="mono">${esc(liveBclkSl.toFixed(2))} MHz</strong>${peakFmax ? ' (~' + esc(peakFmax) + ' MHz)' : ''}</span>
          <span>Verified Avg CO: <strong class="mono">${esc(avgCoFmt)}</strong></span>
          <span>100 MHz V/F Equiv: <strong class="mono">${esc(equivFmt)}</strong></span>
          ${stockRefSpan}
          <span>Stock Cohort Mean: <strong class="mono">${esc(sl.cohortMeanCo ?? '—')}</strong> (live chips: ${esc(sl.liveSampleCount ?? 0)})</span>
        </div>
        <div style="font-size:12px;color:#94a3b8;margin-top:5px;">${esc(sumTxt)}</div>`;
      slBtn.textContent = 'Refresh eCLK V/F Rank';
    } else {
      slBody.innerHTML = `
        <div style="font-size:19px;font-weight:800;color:#fde68a;margin-bottom:4px;">${esc(sl.tier || 'Ranked')} &mdash; Top ${esc(topPct)}% (${esc(pctNum)}th Percentile)</div>
        <div class="sl-gauge"><div class="sl-dot" style="left:${pctNum}%"></div></div>
        <div style="display:flex;flex-wrap:wrap;gap:16px;font-size:13px;color:#cbd5e1;margin-top:6px;">
          <span>Your Avg CO: <strong class="mono">${esc(sl.yourAvgCo)}</strong></span>
          <span>Cohort Mean: <strong class="mono">${esc(sl.cohortMeanCo)}</strong></span>
          <span>Top 10% Threshold: <strong class="mono">${esc(top10Co)}</strong></span>
          <span>Cohort: <strong>${esc(sl.cohortLabel || '')}</strong> (live chips: ${esc(sl.liveSampleCount ?? 0)})</span>
        </div>
        <div style="font-size:12px;color:#94a3b8;margin-top:5px;">${esc(sl.summary || '')}</div>`;
      slBtn.textContent = 'Refresh Silicon Lottery Rank';
    }
    slBtn.style.display = (isLocalHost && d.canSubmitTelemetry) ? 'inline-flex' : 'none';
    slBtn.onclick = () => submitTelemetry(true);
  } else {
    slBody.innerHTML = 'Opt in to share 100% anonymous CPU tuning stats (model, per-core CO, stage temps &mdash; zero usernames, hostnames, serials, or IPs) and unlock your live <strong>Silicon Lottery Percentile</strong> against the AM5 community.';
    if (!isLocalHost) {
      slBtn.style.display = 'none';
    } else if (d.canSubmitTelemetry) {
      slBtn.style.display = 'inline-flex';
      slBtn.textContent = tc.optedIn ? 'Check My Silicon Lottery Rank Now' : 'Opt-In & Check My Silicon Lottery Rank';
    } else {
      slBtn.style.display = tc.optedIn ? 'none' : 'inline-flex';
      slBtn.textContent = 'Opt-In for Future Runs';
      slBtn.onclick = () => setTelemetryConsent(true);
    }
    if (d.canSubmitTelemetry) slBtn.onclick = () => submitTelemetry(true);
  }
  document.getElementById('staticReportBtn').style.display = d.staticReportAvailable ? 'inline-flex' : 'none';
  document.getElementById('runStateHint').textContent = d.activeProcessRunning
    ? ('Active process running'
        + (d.activeRunSessionId === 0 ? ' [Session 0 / SYSTEM]' : '')
        + ((d.activePids && d.activePids.length) ? (' (PID ' + d.activePids.join(', ') + ')') : '')
        + (d.activeRunStage ? (' — ' + d.activeRunStage) : ''))
    : (st === 'PAUSED' && d.pauseReason === 'USER_LOGGED_IN'
        ? 'Auto-paused at CO=0 on Windows logon — click Resume when ready to continue'
        : 'No orchestrator process currently running');

  const abortEl = document.getElementById('abortBox');
  if (d.abortReason) {
    abortEl.style.display = 'block';
    const bclk = Number(d.hardware?.bclkMhz || 100);
    const peakF = Number(d.hardware?.truePeakFmaxMhz || 0);
    const cat = d.abortCategory || '';
    let hdr = 'RUN ABORTED:';
    if (cat === 'ECLK_FREQUENCY_CEILING') {
      hdr = `RUN ABORTED (eCLK ${bclk.toFixed(2)} MHz${peakF ? ' -> ~' + peakF + ' MHz' : ''} Ceiling — Silicon held at CO=0):`;
    } else if (cat === 'CORE_FREQUENCY_CEILING') {
      hdr = 'RUN ABORTED (Single-Core Boost Ceiling — Silicon held at CO=0):';
    } else if (st === 'ABORTED_THERMAL_LIMIT' || cat === 'THERMAL_LIMIT') {
      hdr = 'RUN ABORTED (Thermal Cap Reached — Silicon held at CO=0):';
    }
    abortEl.innerHTML = `<strong>${esc(hdr)}</strong> ${esc(d.abortReason)}`;
  } else {
    abortEl.style.display = 'none';
  }

  const prog = d.progress || {};
  const stageLabelNow = (prog.activeStageLabel || d.currentPhase || 'Idle');
  const pctValNow = prog.percentComplete ?? 0;
  const stageKeyNow = `${st}|${stageLabelNow}|${pctValNow}`;
  if (stageKeyNow !== trackedStageKey) {
    trackedStageKey = stageKeyNow;
    trackedStageSinceMs = Date.now();
  }
  latestStateUpdatedIso = d.activeRunUpdatedUtc || d.updatedUtc || '';
  latestStartedIso = d.attemptStartedUtc || d.startedUtc || '';
  latestElapsedSec = Number(d.elapsedSeconds || 0);
  if (d.profileEstimates) {
    latestProfileEstimates = d.profileEstimates;
    updateProfileCardTimes();
  }
  latestStageLabelStr = stageLabelNow;
  document.getElementById('phaseTitle').textContent = stageLabelNow;
  document.getElementById('etaLabel').textContent = `${pctValNow}% • ETA: ${prog.etaText || 'Ready'}`;
  document.getElementById('progressFill').style.width = `${Math.max(0, Math.min(100, pctValNow || 0))}%`;

  const isPausedState = (!isRunningNow && (st === 'PAUSED' || st === 'ABORTED_ERROR'));
  const isCompletedState = (!isRunningNow && st === 'COMPLETED' && !cpuMismatchActive);
  const stateMode = isRunningNow ? 'RUNNING' : (isPausedState ? 'PAUSED' : (isCompletedState ? 'COMPLETED' : 'IDLE'));
  applyAdaptiveLayout(stateMode);
  syncLaunchCollapseUi();

  const heroStop = document.getElementById('heroStopBtn');
  const heroResume = document.getElementById('heroResumeBtn');
  const heroBios = document.getElementById('heroBiosGuideBtn');
  if (heroStop) heroStop.style.display = isRunningNow ? 'inline-flex' : 'none';
  if (heroResume) heroResume.style.display = (isPausedState && isLocalHost) ? 'inline-flex' : 'none';
  if (heroBios) heroBios.style.display = (stateMode === 'IDLE') ? 'inline-flex' : 'none';

  renderHardwareBar(d);
  const hw = d.hardware;
  if (hw) {
    effectiveMaxTempC = hw.effectiveMaxTempC || 92;
    const x3dEl = document.getElementById('x3dBadge');
    x3dEl.style.display = 'inline-flex';
    x3dEl.className = hw.isX3d ? 'badge x3d' : 'badge';
    x3dEl.textContent = hw.isX3d ? `X3D Auto Cap: ${hw.effectiveMaxTempC}°C` : `Thermal Cap: ${hw.effectiveMaxTempC}°C`;
    document.getElementById('biosPathHint').textContent = `${hw.biosGuideVendor} BIOS: ${hw.biosGuidePath}`;
  }

  renderWebUnlocksCard(d.advisor);
  renderHeroVitals(d);

  // Render RAM & BIOS Pre-Flight Advisory inside Launch Control
  const ramStrip = document.getElementById('ramAdvisoryStrip');
  const ra = d.ramAdvisory || null;
  if (ramStrip && ra && ra.dimmCount > 0) {
    ramStrip.style.display = 'block';
    ramStrip.className = 'ram-strip ' + (ra.ramLevel || 'INFO');
    ramStrip.innerHTML = `<strong>[${esc(ra.ramLevel)}] RAM Pre-Flight (${esc(ra.vendor)}):</strong> ${esc(ra.ramHeadline)}<br/><span style="color:#cbd5e1;font-size:12px;">${esc(ra.ramAdvice)}</span>`;
  } else if (ramStrip) {
    ramStrip.style.display = 'none';
  }

  // Render prominent "Run Complete — Next Steps" Hero Card when status === COMPLETED and hardware matches
  const nextCard = document.getElementById('nextStepsCard');
  const cores = d.cores || [];
  if (nextCard && st === 'COMPLETED' && cores.length > 0 && !cpuMismatchActive) {
    nextCard.style.display = 'block';
    const dialTag = latestUserSafetyAdd > 0 ? (` + Dial +${latestUserSafetyAdd}`) : '';
    document.getElementById('nextStepsProfileBadge').textContent = (d.profileName || 'Completed') + ' Verified (+' + (d.safetyBufferCo ?? 1) + ' buf' + dialTag + ')';
    const bootBadge = document.getElementById('bootAutoBadge');
    const bootInst = document.getElementById('bootInstallBtn');
    const bootUninst = document.getElementById('bootUninstallBtn');
    const bootDetailEl = document.getElementById('bootGuardDetail');
    const sevClass = (bSt && bSt.severity && bSt.severity !== 'muted') ? bSt.severity : (d.bootAutoApplyEnabled ? 'ok' : '');
    bootBadge.className = 'badge ' + sevClass;
    bootBadge.textContent = (bSt && bSt.statusLabel) ? bSt.statusLabel : (d.bootAutoApplyEnabled ? 'ACTIVE ON EVERY BOOT' : 'Not Installed');
    if (bootDetailEl) { bootDetailEl.textContent = (bSt && bSt.detail) ? bSt.detail : ''; }
    if (!isLocalHost) {
      bootInst.style.display = 'none';
      bootUninst.style.display = 'none';
    } else {
      const canInstallOrReenable = (!bSt || !bSt.isActive);
      bootInst.style.display = canInstallOrReenable ? 'inline-flex' : 'none';
      bootInst.textContent = (bSt && bSt.installed && !bSt.isActive) ? 'Re-Enable / Repair Boot Auto-Apply' : 'Enable Auto-Apply on Windows Boot';
      bootUninst.style.display = (bSt && bSt.installed) ? 'inline-flex' : 'none';
    }
    const dialBadge = document.getElementById('safetyDialBadge');
    if (dialBadge) {
      dialBadge.textContent = latestUserSafetyAdd > 0 ? (`+${latestUserSafetyAdd} Safer`) : '+0 Exact';
      dialBadge.className = 'badge ' + (latestUserSafetyAdd > 0 ? 'ok' : '');
    }
    document.querySelectorAll('#safetyDialPills .dial-pill[data-add]').forEach(el => {
      el.classList.toggle('active', Number(el.dataset.add) === latestUserSafetyAdd);
      el.disabled = !isLocalHost;
    });

    const bg = d.biosGuide || {};
    const pbo = d.pboEnvelope || {};
    const vName = bg.vendor || hw?.biosGuideVendor || 'AM5';
    document.getElementById('biosPathTitle').textContent = `Option B: Permanent ${vName} UEFI BIOS Entry`;
    document.getElementById('biosMenuNote').textContent = bg.menuNote || '';
    const hasTdcVal = (pbo.tdc !== null && pbo.tdc !== undefined && Number(pbo.tdc) > 0);
    const hasEdcVal = (pbo.edc !== null && pbo.edc !== undefined && Number(pbo.edc) > 0);
    const tdcDisp = hasTdcVal ? `${pbo.tdc}A` : 'Auto (Motherboard)';
    const edcDisp = hasEdcVal ? `${pbo.edc}A` : 'Auto (Motherboard)';
    const isThermalSteppedBios = /^ThermalStepped_/i.test(String(pbo.selectedName || ''));
    const pboTxtLine = pbo.ppt
      ? `Set <strong>PBO Limits</strong> = <code>Manual</code> (PPT <code>${pbo.ppt}W</code>, TDC <code>${tdcDisp}</code>, EDC <code>${edcDisp}</code>)${isThermalSteppedBios ? ' <em>(Prime95 thermal step-down — PBO Limits can stay on Auto / Motherboard if daily temps stay &lt;90&deg;C)</em>' : ''}`
      : `Set <strong>PBO Limits</strong> = <code>Motherboard</code>`;
    document.getElementById('biosStepsList').innerHTML = `
      <li>Reboot and press <strong>${esc(bg.entryKey || 'Del / F2')}</strong> &rarr; open <code>${esc(bg.pboPath || 'Advanced -> AMD Overclocking -> Precision Boost Overdrive')}</code>.</li>
      <li>Set <strong>Precision Boost Overdrive</strong> = <code>Advanced / Manual</code>. ${pboTxtLine}.</li>
      <li>Set <strong>Platform Thermal Throttle Limit</strong> = <code>${Math.round(effectiveMaxTempC)}&deg;C</code>${hw?.isX3d ? ' <em>(X3D V-Cache protection)</em>' : ''}.</li>
      <li>Open <code>${esc(bg.curveOptimizerPath || 'Curve Optimizer')}</code> &rarr; set <strong>Per Core</strong> and enter each core's Sign &amp; Magnitude below, then press <strong>${esc(bg.saveKey || 'F10')}</strong> to Save &amp; Exit.</li>`;
    document.getElementById('biosCoChips').innerHTML = cores.map(c =>
      `<span class="co-chip">C${c.logicalCore}: ${esc(c.biosSign === 'Negative' ? 'Neg' : 'Pos')} ${c.biosMagnitude}</span>`
    ).join('');
    latestBiosCheatSheet = d.biosCheatSheetText || '';
    const qrWrap = document.getElementById('biosQrWrap');
    if (d.biosCheatSheetQrSvg) {
      qrWrap.style.display = 'block';
      const qrBox = document.getElementById('biosQrSvgBox');
      if (d.biosCheatSheetQrUrl && d.biosCheatSheetQrUrl.startsWith('http')) {
        qrBox.innerHTML = `<a href="${esc(d.biosCheatSheetQrUrl)}" target="_blank" rel="noopener noreferrer" style="display:block;">${d.biosCheatSheetQrSvg}</a>`;
      } else {
        qrBox.innerHTML = d.biosCheatSheetQrSvg;
      }
    } else {
      qrWrap.style.display = 'none';
    }
  } else if (nextCard) {
    nextCard.style.display = 'none';
  }
  const verifiedCores = cores.filter(c => c.finalCo !== null && c.finalCo !== undefined);
  const isAbortedUi = String(st || '').startsWith('ABORTED');
  const avgCo = (!isAbortedUi && verifiedCores.length)
    ? (verifiedCores.reduce((a,c)=>a+c.finalCo, 0) / verifiedCores.length).toFixed(1)
    : '—';
  const coSubTxt = (!isAbortedUi && verifiedCores.length)
    ? `Range: ${Math.min(...verifiedCores.map(c=>c.finalCo))} to ${Math.max(...verifiedCores.map(c=>c.finalCo))}`
    : (isAbortedUi ? 'Run aborted — silicon at CO=0' : 'Pending verification');
  const soakHrs = ((d.soak?.cleanSecondsElapsed || 0) / 3600).toFixed(2);
  const pboModeName = d.pboEnvelope?.selectedName || 'Phase 1 sweep';
  const isThermalStepped = /^ThermalStepped_/i.test(pboModeName);
  const pboTxt = d.pboEnvelope ? `${d.pboEnvelope.ppt ? (d.pboEnvelope.ppt + 'W') : 'BIOS Auto'} / ${Math.round(effectiveMaxTempC)}°C` : 'Pending';
  const pboSub = isThermalStepped ? `${pboModeName} (Thermal Cap — Unlock Auto in App)` : pboModeName;
  const acFin = d.finalBench?.allCoreBench?.totalScoreOpsPerSec || d.baseline?.allCoreBench?.totalScoreOpsPerSec || 0;
  const acBase = d.baseline?.allCoreBench?.totalScoreOpsPerSec || 0;
  const acGainTxt = (d.finalBench && acBase > 0 && acFin > 0)
    ? (`${(((acFin - acBase) / acBase) * 100 >= 0 ? '+' : '')}${(((acFin - acBase) / acBase) * 100).toFixed(2)}% vs CO=0`)
    : (d.finalBench ? 'Final verified' : (d.baseline ? 'Baseline CO=0' : 'Awaiting Phase 0'));
  const coreHardSum = cores.reduce((a, c) => a + (Number(c.hardCrashes) || 0), 0);
  const coreSoftSum = cores.reduce((a, c) => a + (Number(c.softErrors) || 0), 0);
  const crashArrLen = Array.isArray(d.crashHistory) ? d.crashHistory.length : (d.crashHistory && typeof d.crashHistory === 'object' ? 1 : 0);
  const totalEv = Number(d.totalStabilityEvents ?? ((coreHardSum + coreSoftSum) || (((Number(d.hardCrashes) || 0) + (Number(d.softErrors) || 0)) || crashArrLen))) || 0;
  const kpis = [
    { l: 'Average Final CO', v: avgCo, s: coSubTxt },
    { l: 'Peak Temp & Power Mode', v: pboTxt, s: pboSub },
    { l: 'Performance Gain', v: acFin ? Math.round(acFin).toLocaleString() + ' ops/s' : 'Pending', s: acGainTxt },
    { l: 'Soak & Safety', v: soakHrs + 'h', s: `${totalEv} events • Boot: ${(bSt && bSt.statusLabel) ? bSt.statusLabel : (d.bootAutoApplyEnabled ? 'ON' : 'OFF')}` }
  ];
  document.getElementById('kpiGrid').innerHTML = kpis.map(k =>
    `<div class="card"><div class="kpi-lbl">${esc(k.l)}</div><div class="kpi-val">${esc(k.v)}</div><div class="kpi-sub">${esc(k.s)}</div></div>`
  ).join('');

  renderCorePillStrip(cores, stageLabelNow, isRunningNow, d);
  const tbody = document.querySelector('#coreTable tbody');
  if (cores.length) {
    tbody.innerHTML = cores.map(c => {
      const ccdLbl = String(c.ccdLabel || '');
      const ccdHtml = ccdLbl.includes('V-Cache')
        ? `<span class="badge vcache">${esc(ccdLbl)}</span>`
        : `<span class="badge ccd-freq">${esc(ccdLbl)}</span>`;
      const hasVerCo = (c.finalCo !== null && c.finalCo !== undefined);
      const adjTag = (hasVerCo && c.discoveredFinalCo !== null && c.discoveredFinalCo !== undefined && c.discoveredFinalCo !== c.finalCo)
        ? ` <span style="color:var(--muted);font-size:11px;">(disc ${fmtCo(c.discoveredFinalCo)})</span>`
        : '';
      const biosCell = hasVerCo ? `${esc(c.biosSign)} ${c.biosMagnitude}` : 'Unverified';
      return `<tr>
        <td><strong>Core ${c.logicalCore}</strong></td>
        <td>${ccdHtml}</td>
        <td class="num">${c.physicalSlot}</td>
        <td class="num">${c.cppcPerfRank}</td>
        <td class="num mono">${fmtCo(c.roughLimit)}</td>
        <td class="num mono">${fmtCo(c.perfKnee)}</td>
        <td class="num mono">${fmtCo(c.deepIsolatedLimit)}</td>
        <td class="num mono">${fmtCo(c.combinedLimit)}</td>
        <td class="num"><span class="co-pill mono">${fmtCo(c.finalCo)}</span>${adjTag}</td>
        <td class="mono">${biosCell}</td>
        <td class="num">${c.hardCrashes} / ${c.softErrors}</td>
      </tr>`;
    }).join('');
  } else {
    tbody.innerHTML = '<tr><td colspan="11" style="text-align:center;color:var(--muted);padding:18px;">No active or saved run state yet.</td></tr>';
  }

  const benchCard = document.getElementById('benchCard');
  if (benchCard) {
    const bAcBase = Number(d.baseline?.allCoreBench?.totalScoreOpsPerSec || d.baseline?.allCoreBench?.scoreOpsPerSec || 0);
    const bAcFin = Number(d.finalBench?.allCoreBench?.totalScoreOpsPerSec || d.finalBench?.allCoreBench?.scoreOpsPerSec || 0);
    const bScBase = Number(d.baseline?.singleCoreBench?.totalScoreOpsPerSec || d.baseline?.singleCoreBench?.scoreOpsPerSec || 0);
    const bScFin = Number(d.finalBench?.singleCoreBench?.totalScoreOpsPerSec || d.finalBench?.singleCoreBench?.scoreOpsPerSec || 0);
    const bPkBase = Number(d.abSummary?.basePeakSingleCoreMhz || 0);
    const bPkFin = Number(d.abSummary?.peakSingleCoreMhz || 0);
    const bCbBase = Number(d.baseline?.cinebenchMulti?.avgScore || 0);
    const bCbFin = Number(d.finalBench?.cinebenchMulti?.avgScore || 0);
    const bCb1Base = Number(d.baseline?.cinebenchSingle?.avgScore || 0);
    const bCb1Fin = Number(d.finalBench?.cinebenchSingle?.avgScore || 0);
    const bYcBase = Number(d.baseline?.ycruncherMulti?.computeTimeSec || 0);
    const bYcFin = Number(d.finalBench?.ycruncherMulti?.computeTimeSec || 0);
    const bYc1Base = Number(d.baseline?.ycruncherSingle?.computeTimeSec || 0);
    const bYc1Fin = Number(d.finalBench?.ycruncherSingle?.computeTimeSec || 0);
    const bRows = [];
    if (bAcBase > 0 || bAcFin > 0) bRows.push(['Built-in All-Core MicroBench (ops/s)', bAcBase, bAcFin, false, true, false]);
    if (bScBase > 0 || bScFin > 0) bRows.push(['Built-in Single-Core MicroBench (ops/s)', bScBase, bScFin, false, true, false]);
    if (bPkBase > 0 || bPkFin > 0) bRows.push(['Peak Single-Core Boost (MHz)', bPkBase, bPkFin, false, false, false]);
    if (bCbBase > 0 || bCbFin > 0) bRows.push(['Cinebench 2024 Multi-Core (pts)', bCbBase, bCbFin, false, false, true]);
    if (bCb1Base > 0 || bCb1Fin > 0) bRows.push(['Cinebench 2024 Single-Core (pts)', bCb1Base, bCb1Fin, false, false, true]);
    if (bYcBase > 0 || bYcFin > 0) bRows.push(['y-cruncher 250m Multi (s)', bYcBase, bYcFin, true, false, false]);
    if (bYc1Base > 0 || bYc1Fin > 0) bRows.push(['y-cruncher 50m Single (s)', bYc1Base, bYc1Fin, true, false, false]);
    if (bRows.length > 0) {
      benchCard.style.display = 'block';
      const fmtBenchPct = (b, f, low) => {
        if (!(b > 0) || !(f > 0)) return '—';
        const delta = low ? ((b - f) / b) * 100 : ((f - b) / b) * 100;
        return (delta >= 0 ? '+' : '') + delta.toFixed(2) + '%';
      };
      document.querySelector('#benchTable tbody').innerHTML = bRows.map(([name, b, f, low, isInt, isCb]) => {
        const fmtVal = v => v > 0 ? (isInt ? Math.round(v).toLocaleString() : Number(v).toFixed(2)) : '—';
        const finHtml = (isCb && b > 0 && !(f > 0))
          ? `<span style="color:var(--amber)">Deferred (Session 0)</span>`
          : fmtVal(f);
        const deltaHtml = (isCb && (!(b > 0) || !(f > 0)))
          ? `<span style="color:var(--muted);font-weight:500">Run &#39;A/B Bench&#39; on desktop</span>`
          : `<span style="color:var(--green);font-weight:600">${fmtBenchPct(b, f, low)}</span>`;
        return `<tr><td>${esc(name)}</td><td class="num mono">${fmtVal(b)}</td><td class="num mono">${finHtml}</td><td class="num">${deltaHtml}</td></tr>`;
      }).join('');
    } else {
      benchCard.style.display = 'none';
    }
  }

  const histCard = document.getElementById('historyCard');
  const histRows = Array.isArray(d.runHistory) ? d.runHistory : [];
  if (histCard && histRows.length > 0) {
    histCard.style.display = 'block';
    document.querySelector('#historyTable tbody').innerHTML = histRows.map(h => {
      const dt = fmtLocalDateTime(h.completedUtc);
      const cpuLbl = esc(formatShortCpuName(h.cpuName || '—') || (h.cpuName || '—'));
      const profLbl = h.upgradedFromProfile
        ? `${esc(h.profileName)} <span style="color:var(--muted);font-size:11px;">(from ${esc(h.upgradedFromProfile)})</span>`
        : esc(h.profileName || '');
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
      const coMapFmt = String(h.coMap || '').replace(/,\s*/g, ', ');
      return `<tr>
        <td class="mono">${esc(dt)}</td>
        <td style="font-size:12px;">${cpuLbl}</td>
        <td><strong>${profLbl}</strong></td>
        <td class="num">${esc(h.soakHours ?? 0)}h</td>
        <td class="num"><span class="co-pill mono">${fmtCo(h.avgFinalCo)}</span></td>
        <td class="mono hist-comap" style="font-size:12px;">${esc(coMapFmt)}</td>
        <td>${rankLbl}</td>
        <td class="num mono">${acVal}</td>
        <td class="num mono">${ycVal}</td>
        <td class="num">${esc(h.hardCrashes ?? 0)} / ${esc(h.softErrors ?? 0)}</td>
      </tr>`;
    }).join('');
  } else if (histCard) {
    histCard.style.display = 'none';
  }
}

async function loadTelemetry() {
  const d = await fetchJsonWithTimeout('/api/telemetry', 8500);
  const rows = d.rows || [];
  if (rows.length > 0) {
    const temps = rows.map(r => parseFloat(r.TctlC) || 0);
    const effs = rows.map(r => parseFloat(r.EffectiveMhz) || 0);
    const reps = rows.map(r => parseFloat(r.ReportedMhz) || 0);
    const last = rows[rows.length - 1];
    const lastTemp = parseFloat(last.TctlC) || 0;
    const lastEff = parseFloat(last.EffectiveMhz) || 0;
    const lastRep = parseFloat(last.ReportedMhz) || 0;
    latestTempC = lastTemp;
    latestEffMhz = lastEff;
    latestSensorSummary = `${lastTemp.toFixed(1)}°C • ${lastEff.toFixed(0)} MHz`;
    renderHeroVitals(null);
    document.getElementById('tempLatest').textContent = `Latest: ${lastTemp.toFixed(1)}°C (Cap ${effectiveMaxTempC}°C)`;
    document.getElementById('clkLatest').textContent = `Eff ${lastEff.toFixed(0)} / Rep ${lastRep.toFixed(0)} MHz`;
    renderSparkline('tempChart', temps, { color: '#f97316', unit: '°C', refLine: effectiveMaxTempC, refLabel: 'Cap ' + effectiveMaxTempC + '°C', minV: 30 });
    renderSparkline('clkChart', effs, { color: '#38bdf8', values2: reps, color2: '#a78bfa', unit: '' });
  } else {
    latestTempC = null;
    latestEffMhz = null;
    latestSensorSummary = '';
    renderHeroVitals(null);
    document.getElementById('tempLatest').textContent = '—';
    document.getElementById('clkLatest').textContent = '—';
    document.getElementById('tempChart').innerHTML = '<div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples for this run yet.</div>';
    document.getElementById('clkChart').innerHTML = '<div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples for this run yet.</div>';
  }
}

async function loadEvents() {
  const d = await fetchJsonWithTimeout('/api/events', 8500);
  const evs = (d.events || []).slice().reverse();
  document.getElementById('eventCount').textContent = `${evs.length} events`;
  const logEl = document.getElementById('eventLog');
  if (!evs.length) {
    logEl.textContent = 'No events logged yet.';
    return;
  }
  logEl.innerHTML = evs.map(e => {
    const ts = fmtLocalTime(e.timestampUtc);
    const lvl = e.level || 'INFO';
    const ph = e.phase ? `[${e.phase}] ` : '';
    return `<div class="ev-${esc(lvl)}">[${esc(ts)}][${esc(lvl)}] ${esc(ph)}${esc(e.message || '')}</div>`;
  }).join('');
}

async function loadDoctor(force) {
  const url = force ? '/api/doctor?refresh=1' : '/api/doctor';
  const res = await fetch(url);
  const d = await res.json();
  const sb = document.getElementById('doctorScoreBadge');
  const modeTag = d.elevated ? '' : ' (Read-Only)';
  sb.textContent = `Score: ${d.score ?? 0}/100${modeTag}`;
  sb.className = 'badge ' + (d.ok ? (d.elevated && d.score >= 95 ? 'ok' : 'warn') : 'err');
  const list = d.checks || [];
  document.getElementById('doctorList').innerHTML = list.map(c =>
    `<div class="doctor-item">
      <div class="st-tag st-${esc(c.status)}">${esc(c.status)}</div>
      <div class="doctor-body">
        <div><strong>${esc(c.name)}</strong> &mdash; <span style="color:#cbd5e1">${esc(c.detail)}</span></div>
        ${c.fix ? `<div class="fix-line">Fix: ${esc(c.fix)}</div>` : ''}
      </div>
    </div>`
  ).join('');
}

async function refreshAll(isManual) {
  if (refreshInFlight && refreshInFlightPromise) {
    if (isManual) {
      const pill = document.getElementById('syncPill');
      const txt = document.getElementById('syncText');
      if (pill && txt) {
        syncPillShowingFetching = true;
        pill.className = 'sync-pill syncing';
        txt.textContent = 'Syncing...';
        setPullRingMode('fetching');
      }
    }
    return refreshInFlightPromise;
  }
  refreshInFlight = true;
  syncPillShowingFetching = false;
  let slowTimer = null;
  const pill = document.getElementById('syncPill');
  const txt = document.getElementById('syncText');
  if (pill && txt) {
    const showPullingNow = () => {
      if (!refreshInFlight) return;
      syncPillShowingFetching = true;
      pill.className = 'sync-pill syncing';
      txt.textContent = 'Syncing...';
      setPullRingMode('fetching');
    };
    if (isManual || lastPullOkMs === 0) showPullingNow();
    else slowTimer = setTimeout(showPullingNow, 650);
  }
  const runPromise = (async () => {
    try {
      const [stRes] = await Promise.allSettled([loadStatus(), loadTelemetry(), loadEvents(), activeView === 'gpu' ? loadGpuStatus() : Promise.resolve()]);
      if (stRes.status !== 'fulfilled') throw stRes.reason || new Error('Status fetch failed');
      lastPullOkMs = Date.now();
      lastPullTimeStr = fmtLocalTime(new Date(lastPullOkMs).toISOString());
      pullCount++;
      consecutivePullFailures = 0;
      syncPillShowingFetching = false;
      updateSyncUi(true);
      const offNote = document.getElementById('bpOfflineNote');
      if (offNote) {
        offNote.className = 'bp-offline-note';
        offNote.textContent = 'Live synced — stays open on your phone while your PC restarts into BIOS.';
      }
    } catch (err) {
      consecutivePullFailures++;
      syncPillShowingFetching = false;
      updateSyncUi(false);
      const offNote = document.getElementById('bpOfflineNote');
      if (offNote && consecutivePullFailures >= 2) {
        offNote.className = 'bp-offline-note rebooting';
        offNote.textContent = 'PC is restarting or in BIOS — your guide stays cached right here on your phone.';
      }
    } finally {
      if (slowTimer) clearTimeout(slowTimer);
      syncPillShowingFetching = false;
      refreshInFlight = false;
      refreshInFlightPromise = null;
      scheduleNextPoll();
    }
  })();
  refreshInFlightPromise = runPromise;
  return runPromise;
}

(function initInitialView() {
  try {
    const params = new URLSearchParams(window.location.search || '');
    const initFromDom = document.body ? document.body.getAttribute('data-initial-view') : '';
    const v = (params.get('view') || initFromDom || 'dashboard').toLowerCase();
    setActiveView(v === 'bios' ? 'bios' : (v === 'gpu' ? 'gpu' : 'dashboard'), false);
    const bpView = document.getElementById('biosPocketView');
    if (bpView) {
      const initMode = bpView.getAttribute('data-bp-mode');
      if (initMode === 'final' || initMode === 'prep') pocketMode = initMode;
      const initSave = bpView.getAttribute('data-save-key');
      if (initSave) pocketSaveKey = initSave;
    }
    const cachedRaw = localStorage.getItem('undervolty_last_status_v1');
    if (cachedRaw) {
      const cachedObj = JSON.parse(cachedRaw);
      if (cachedObj && cachedObj.ok) renderBiosPocket(cachedObj);
    } else {
      updatePocketProgressUi();
    }
  } catch {}
  applyAdaptiveLayout('IDLE');
  syncPullRingGeometry();
  try {
    const pullBtn = document.getElementById('pullNowBtn');
    if (pullBtn && typeof ResizeObserver !== 'undefined') {
      new ResizeObserver(() => syncPullRingGeometry()).observe(pullBtn);
    } else {
      window.addEventListener('resize', syncPullRingGeometry);
    }
  } catch {}
})();
refreshAll(false);
loadDoctor(false);
setInterval(() => { updateSyncUi(false); }, 1000);
</script>
</body>
</html>
'@

function Send-HttpResponse {
    param(
        [Parameter(Mandatory)]$Response,
        [int]$StatusCode = 200,
        [string]$ContentType = 'application/json; charset=utf-8',
        [string]$Body = ''
    )
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.Headers['X-Frame-Options'] = 'DENY'
    $Response.Headers['Cache-Control'] = 'no-store'
    if ($ContentType -like 'text/html*') {
        $Response.Headers['Content-Security-Policy'] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Invoke-HandleRequest {
    param([Parameter(Mandatory)]$Context)
    $req = $Context.Request
    $res = $Context.Response
    $method = $req.HttpMethod.ToUpperInvariant()
    $path = $req.Url.AbsolutePath.TrimEnd('/')
    if ([string]::IsNullOrEmpty($path)) { $path = '/' }

    try {
        # Anti-DNS-rebinding guard: strictly allow loopback or private RFC1918 LAN IP Host headers only
        if (-not (Test-AllowedHost -Request $req)) {
            Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden Host header (loopback or private LAN IP only).' } | ConvertTo-Json -Compress)
            return
        }

        if ($method -eq 'GET' -and $path -eq '/') {
            $viewParam = [string]$req.QueryString['view']
            $htmlBody = $script:SpaHtml
            if ($viewParam -ieq 'bios') {
                $biosSnap = Get-StatusApiPayload
                $htmlBody = Format-BiosPocketHtml -BaseHtml $script:SpaHtml -StatusPayload $biosSnap
            }
            elseif ($viewParam -ieq 'gpu') {
                $htmlBody = $script:SpaHtml.Replace('data-initial-view="dashboard"', 'data-initial-view="gpu"')
            }
            Send-HttpResponse -Response $res -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Body $htmlBody
            return
        }
        if ($method -eq 'GET' -and $path -eq '/report') {
            $dashPath = Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
            if (Test-Path -Path $dashPath) {
                $html = Read-TextShared -Path $dashPath
                Send-HttpResponse -Response $res -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Body $html
            }
            else {
                Send-HttpResponse -Response $res -StatusCode 404 -ContentType 'text/plain; charset=utf-8' -Body 'Static dashboard report has not been generated yet.'
            }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/status') {
            $payload = Get-StatusApiPayload
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 10 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/predict') {
            $bclkQ = [string]$req.QueryString['bclk']
            $profQ = [string]$req.QueryString['profile']
            $result = Invoke-PredictApi -BclkParam $bclkQ -ProfileParam $profQ
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/events') {
            $payload = Get-EventsApiPayload
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/telemetry') {
            $payload = Get-TelemetryApiPayload
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 6 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/telemetry/preview') {
            $result = Invoke-TelemetryPreviewApi
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/telemetry/consent') {
            if (-not (Test-IsLoopbackClient -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Telemetry settings can only be changed on the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-TelemetryConsentApi -BodyText $bodyText
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 6 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/telemetry/submit') {
            if (-not (Test-IsLoopbackClient -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Telemetry submission can only be triggered on the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-TelemetrySubmitApi -BodyText $bodyText
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/profiles') {
            $savedProfs = @(Get-SavedProfiles -Config $cfg)
            $liveHwP = Get-LiveProcessorIdentity
            $profOut = [System.Collections.Generic.List[object]]::new()
            foreach ($sp in $savedProfs) {
                $spState = Get-Prop $sp 'state' $null
                $spMatch = if ($null -ne $spState) { Test-StateMatchesHardware -State $spState -LiveIdentity $liveHwP } else { $null }
                $profOut.Add([ordered]@{
                    id               = [string](Get-Prop $sp 'id' '')
                    name             = [string](Get-Prop $sp 'name' '')
                    notes            = [string](Get-Prop $sp 'notes' '')
                    bclkMhz          = ConvertTo-SafeBclkMhz -Value (Get-Prop $sp 'bclkMhz' 100.0)
                    savedUtc         = Convert-IsoUtcString (Get-Prop $sp 'savedUtc' '')
                    cloudSyncedUtc   = $( $csRaw = Get-Prop $sp 'cloudSyncedUtc' $null; if ($null -ne $csRaw -and (-not [string]::IsNullOrWhiteSpace([string]$csRaw))) { Convert-IsoUtcString $csRaw } else { $null } )
                    cpuName          = [string](Get-Prop $sp 'cpuName' '')
                    tuningProfile    = [string](Get-Prop $sp 'tuningProfile' '')
                    avgCo            = [double](Get-Prop $sp 'avgCo' 0.0)
                    coSummary        = [string](Get-Prop $sp 'coSummary' '')
                    allCoreOpsPerSec = Get-Prop $sp 'allCoreOpsPerSec' $null
                    peakTempC        = Get-Prop $sp 'peakTempC' $null
                    matchesLiveCpu   = if ($null -ne $spMatch) { [bool]$spMatch.Matches } else { $false }
                })
            }
            $profPayload = [ordered]@{ ok = $true; count = $profOut.Count; profiles = $profOut.ToArray() }
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($profPayload | ConvertTo-Json -Depth 6 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/doctor') {
            $refresh = ($req.QueryString['refresh'] -eq '1')
            $payload = Get-DoctorApiPayload -ForceRefresh:$refresh
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/launch') {
            if (-not (Test-IsLoopbackClient -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Launching new runs is restricted to local browser sessions on the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-LaunchApi -BodyText $bodyText
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 6 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/boot-profile') {
            if (-not (Test-IsLoopbackClient -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Boot Auto-Apply can only be configured from the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-BootProfileApi -BodyText $bodyText
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/safety-dial') {
            if (-not (Test-IsLoopbackClient -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Safety Margin Dial can only be changed from the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-SafetyDialApi -BodyText $bodyText
            Clear-BootAutoApplyStatusCache
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/stop') {
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $result = Invoke-StopApi
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 6 -Compress)
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/gpu/status') {
            $payload = Get-GpuStatusApiPayload -IsLoopback (Test-IsLoopbackClient -Request $req)
            Send-HttpResponse -Response $res -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 10 -Compress)
            return
        }
        if ($method -eq 'POST' -and $path -match '^/api/gpu/(start|stop|apply|reset|save|startup|smart)$') {
            $gpuAct = $Matches[1]
            if ($gpuAct -ne 'stop' -and (-not (Test-IsLoopbackClient -Request $req))) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'GPU tuning changes are restricted to the host PC.' } | ConvertTo-Json -Compress)
                return
            }
            if (-not (Test-PostCsrfSafe -Request $req)) {
                Send-HttpResponse -Response $res -StatusCode 403 -Body (@{ ok = $false; error = 'Forbidden cross-origin or unauthenticated POST request.' } | ConvertTo-Json -Compress)
                return
            }
            $sr = [System.IO.StreamReader]::new($req.InputStream, [System.Text.Encoding]::UTF8)
            $bodyText = try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            $result = Invoke-GpuActionApi -Action $gpuAct -BodyText $bodyText
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 8 -Compress)
            return
        }

        Send-HttpResponse -Response $res -StatusCode 404 -Body (@{ ok = $false; error = "Route not found: $method $path" } | ConvertTo-Json -Compress)
    }
    catch {
        try {
            $safeErr = ConvertTo-SanitizedGpuApiText -Text ([string]$_.Exception.Message)
            Send-HttpResponse -Response $res -StatusCode 500 -Body (@{ ok = $false; error = $safeErr } | ConvertTo-Json -Compress)
        } catch {}
    }
}

if ($SelfTest) {
    # Bind an ephemeral free loopback port (no Admin needed, zero port conflicts!)
    $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $tcp.Start()
    $testPort = ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
    $tcp.Stop()

    $prefix = "http://127.0.0.1:$testPort/"
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($prefix)
    $listener.Start()

    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $httpClient = [System.Net.Http.HttpClient]::new($handler)
    $httpClient.Timeout = [TimeSpan]::FromSeconds(15)

    try {
        $invokeTest = {
            param([string]$Method, [string]$RelPath, [string]$JsonBody = '', [hashtable]$ExtraHeaders = @{}, [string]$OverrideHost = '')
            $uri = "http://127.0.0.1:$testPort$RelPath"
            $msg = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $uri)
            if (-not [string]::IsNullOrWhiteSpace($OverrideHost)) {
                $msg.Headers.Host = $OverrideHost
            }
            foreach ($hk in $ExtraHeaders.Keys) {
                [void]$msg.Headers.TryAddWithoutValidation($hk, [string]$ExtraHeaders[$hk])
            }
            if (-not [string]::IsNullOrEmpty($JsonBody)) {
                $msg.Content = [System.Net.Http.StringContent]::new($JsonBody, [System.Text.Encoding]::UTF8, 'application/json')
            }
            $ctxTask = $listener.GetContextAsync()
            $sendTask = $httpClient.SendAsync($msg)
            if (-not $ctxTask.Wait(5000)) { throw "SelfTest timeout waiting for HttpListener on $Method $RelPath" }
            Invoke-HandleRequest -Context $ctxTask.Result
            if (-not $sendTask.Wait(10000)) { throw "SelfTest timeout waiting for HTTP response on $Method $RelPath" }
            $resp = $sendTask.Result
            $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $hdrMap = @{}
            foreach ($h in $resp.Headers) { $hdrMap[$h.Key] = ($h.Value -join ', ') }
            return [PSCustomObject]@{
                StatusCode = [int]$resp.StatusCode
                Headers    = $hdrMap
                Body       = $body
            }
        }

        $rRoot = & $invokeTest 'GET' '/'
        if ($rRoot.StatusCode -ne 200 -or $rRoot.Body -notmatch 'Undervolty') {
            throw "SelfTest GET / failed (HTTP $($rRoot.StatusCode))"
        }
        foreach ($uiMarker in @('minmax(0,', 'table-scroll', 'doctor-body', 'syncStrip', 'pull-ring-svg', 'pullRingProg', 'adaptiveStack', 'corePillStrip', 'am5UnlocksWebCard', 'am5UnlocksWebList', 'unlock-cat-hdr', 'Needs Attention', 'Bonus Unlocks', 'Looks Good!', 'ram_expo', 'secondaryDivider', 'manualPullNow', 'siliconVfCard', 'vfBclkSlider', 'vfCorePills', 'optSmartVfSeed', '/api/predict', 'biosPocketView', 'navTabBios', '.brand > div:not(.logo)', 'resolveActiveCoreAndCo', 'uvLogoBolt', 'hw-spec-bar', 'renderHardwareBar', 'Pause Run', 'hist-comap', 'ccd-freq', 'heroToast', 'scheduleNextPoll', 'refreshInFlightPromise')) {
            if ($rRoot.Body -notmatch [regex]::Escape($uiMarker)) {
                throw "SelfTest GET / missing mobile/sync/vf/bios UI marker '$uiMarker'"
            }
        }
        foreach ($removedMarker in @('sync-sweep-track', 'syncSweepBar', 'bpUnlocksCard', 'bpUnlocksList', '<div class="logo">AM5</div>', 'Pause / Stop Run', 'Host Rebooting / Recovering — Auto-Reconnecting...')) {
            if ($rRoot.Body -match [regex]::Escape($removedMarker)) {
                throw "SelfTest GET / still contains removed marker '$removedMarker'"
            }
        }
        if ((Get-Prop $rRoot.Headers 'X-Frame-Options' '') -ne 'DENY' -or -not (Get-Prop $rRoot.Headers 'Content-Security-Policy' '')) {
            throw "SelfTest GET / missing security headers (X-Frame-Options / Content-Security-Policy)"
        }

        $rBiosView = & $invokeTest 'GET' '/?view=bios'
        if ($rBiosView.StatusCode -ne 200) {
            throw "SelfTest GET /?view=bios failed (HTTP $($rBiosView.StatusCode), body=$($rBiosView.Body))"
        }
        foreach ($biosMarker in @('view-bios', 'biosPocketView', 'bpHowToEnterCard', 'bpModeSwitch', 'bpPrepPanel', 'bpFinalPanel', 'bpPrepCounter', 'bpWatchdogTip', 'Core Watchdog Timer = 2.68s', 'bpPrepFinishBar', 'bpFinalFinishBar', 'biosPocketChecklist', 'bp-step', 'bp-crumb', 'bp-target', 'BIOS Pocket Guide', 'How to Open BIOS', '1. Before Tuning', '2. Enter Final Undervolt')) {
            if ($rBiosView.Body -notmatch [regex]::Escape($biosMarker)) {
                throw "SelfTest GET /?view=bios missing upgraded BIOS Pocket Guide marker '$biosMarker'"
            }
        }
        foreach ($removedBiosMarker in @('bpUnlocksCard', 'bpUnlocksList', 'bp-unlock-row')) {
            if ($rBiosView.Body -match [regex]::Escape($removedBiosMarker)) {
                throw "SelfTest GET /?view=bios must NOT contain removed unlocks marker '$removedBiosMarker'"
            }
        }
        if ((Get-Prop $rBiosView.Headers 'X-Frame-Options' '') -ne 'DENY' -or -not (Get-Prop $rBiosView.Headers 'Content-Security-Policy' '')) {
            throw "SelfTest GET /?view=bios missing security headers (X-Frame-Options / Content-Security-Policy)"
        }

        $rStatus = & $invokeTest 'GET' '/api/status'
        $jStatus = $rStatus.Body | ConvertFrom-Json
        $jSi = Get-Prop $jStatus 'siliconIntelligence' $null
        $jAdv = Get-Prop $jStatus 'advisor' $null
        $jAdvSteps = @(Get-Prop $jAdv 'biosChecklist' @())
        $jAdvUnlocks = @(Get-Prop $jAdv 'unlocks' @())
        if ($rStatus.StatusCode -ne 200 -or -not (Get-Prop $jStatus 'ok' $false) -or $null -eq $jStatus.PSObject.Properties['activeRunUpdatedUtc'] -or $null -eq $jSi -or $null -eq $jSi.PSObject.Properties['hasHistory'] -or $null -eq $jAdv -or $jAdvSteps.Count -lt 3 -or $jAdvUnlocks.Count -lt 2 -or $null -eq $jAdv.PSObject.Properties['biosEntryKey'] -or $null -eq $jAdv.PSObject.Properties['biosSaveKey']) {
            throw "SelfTest GET /api/status failed or missing siliconIntelligence/advisor (HTTP $($rStatus.StatusCode))"
        }

        $rPredOk = & $invokeTest 'GET' '/api/predict?bclk=104.0'
        $jPredOk = $rPredOk.Body | ConvertFrom-Json
        if ($rPredOk.StatusCode -ne 200 -or -not (Get-Prop $jPredOk 'ok' $false) -or [Math]::Abs([double](Get-Prop $jPredOk 'targetBclkMhz' 0) - 104.0) -gt 0.01) {
            throw "SelfTest GET /api/predict?bclk=104.0 failed (HTTP $($rPredOk.StatusCode), body=$($rPredOk.Body))"
        }

        $rPredBad = & $invokeTest 'GET' '/api/predict?bclk=999'
        if ($rPredBad.StatusCode -ne 400) {
            throw "SelfTest GET /api/predict?bclk=999 expected HTTP 400, got $($rPredBad.StatusCode)"
        }
        $rPredNaN = & $invokeTest 'GET' '/api/predict?bclk=abc'
        if ($rPredNaN.StatusCode -ne 400) {
            throw "SelfTest GET /api/predict?bclk=abc expected HTTP 400, got $($rPredNaN.StatusCode)"
        }
        $rPredMiss = & $invokeTest 'GET' '/api/predict'
        if ($rPredMiss.StatusCode -ne 400) {
            throw "SelfTest GET /api/predict (missing bclk) expected HTTP 400, got $($rPredMiss.StatusCode)"
        }
        $rPredBadProf = & $invokeTest 'GET' '/api/predict?bclk=104.0&profile=BadProfile'
        if ($rPredBadProf.StatusCode -ne 400) {
            throw "SelfTest GET /api/predict invalid profile expected HTTP 400, got $($rPredBadProf.StatusCode)"
        }

        $rEvents = & $invokeTest 'GET' '/api/events'
        $jEvents = $rEvents.Body | ConvertFrom-Json
        if ($rEvents.StatusCode -ne 200 -or -not (Get-Prop $jEvents 'ok' $false)) {
            throw "SelfTest GET /api/events failed (HTTP $($rEvents.StatusCode))"
        }

        $rTelem = & $invokeTest 'GET' '/api/telemetry'
        $jTelem = $rTelem.Body | ConvertFrom-Json
        if ($rTelem.StatusCode -ne 200 -or -not (Get-Prop $jTelem 'ok' $false)) {
            throw "SelfTest GET /api/telemetry failed (HTTP $($rTelem.StatusCode))"
        }

        $rTelemPrev = & $invokeTest 'GET' '/api/telemetry/preview'
        $jTelemPrev = $rTelemPrev.Body | ConvertFrom-Json
        if ($rTelemPrev.StatusCode -ne 200 -or -not (Get-Prop $jTelemPrev 'ok' $false)) {
            throw "SelfTest GET /api/telemetry/preview failed (HTTP $($rTelemPrev.StatusCode))"
        }

        $rConsentNoCsrf = & $invokeTest 'POST' '/api/telemetry/consent' '{"optedIn":true}' @{}
        if ($rConsentNoCsrf.StatusCode -ne 403) {
            throw "SelfTest POST /api/telemetry/consent without CSRF expected HTTP 403, got $($rConsentNoCsrf.StatusCode)"
        }

        $rSubmitNoCsrf = & $invokeTest 'POST' '/api/telemetry/submit' '{"optIn":true}' @{}
        if ($rSubmitNoCsrf.StatusCode -ne 403) {
            throw "SelfTest POST /api/telemetry/submit without CSRF expected HTTP 403, got $($rSubmitNoCsrf.StatusCode)"
        }

        $rBootNoCsrf = & $invokeTest 'POST' '/api/boot-profile' '{"action":"install"}' @{}
        if ($rBootNoCsrf.StatusCode -ne 403) {
            throw "SelfTest POST /api/boot-profile without CSRF expected HTTP 403, got $($rBootNoCsrf.StatusCode)"
        }

        $rBootBadAct = & $invokeTest 'POST' '/api/boot-profile' '{"action":"malicious"}' @{ 'X-Undervolty-UI' = '1' }
        if ($rBootBadAct.StatusCode -ne 400) {
            throw "SelfTest POST /api/boot-profile invalid action expected HTTP 400, got $($rBootBadAct.StatusCode)"
        }

        $rDialNoCsrf = & $invokeTest 'POST' '/api/safety-dial' '{"action":"set","userSafetyAddCo":2,"noLiveApply":true}' @{}
        if ($rDialNoCsrf.StatusCode -ne 403) {
            throw "SelfTest POST /api/safety-dial without CSRF expected HTTP 403, got $($rDialNoCsrf.StatusCode)"
        }

        $rDialBadVal = & $invokeTest 'POST' '/api/safety-dial' '{"action":"set","userSafetyAddCo":99,"noLiveApply":true}' @{ 'X-Undervolty-UI' = '1' }
        if ($rDialBadVal.StatusCode -ne 400) {
            throw "SelfTest POST /api/safety-dial out-of-range margin expected HTTP 400, got $($rDialBadVal.StatusCode)"
        }

        $rDialBadMap = & $invokeTest 'POST' '/api/safety-dial' '{"action":"set","userSafetyAddCo":2,"coreAdjustMap":"bad;cmd","noLiveApply":true}' @{ 'X-Undervolty-UI' = '1' }
        if ($rDialBadMap.StatusCode -ne 400) {
            throw "SelfTest POST /api/safety-dial invalid coreAdjustMap expected HTTP 400, got $($rDialBadMap.StatusCode)"
        }

        $rDoc = & $invokeTest 'GET' '/api/doctor'
        $jDoc = $rDoc.Body | ConvertFrom-Json
        $docChecks = @(Get-Prop $jDoc 'checks' @())
        if ($rDoc.StatusCode -ne 200 -or $docChecks.Count -lt 5) {
            throw "SelfTest GET /api/doctor failed (HTTP $($rDoc.StatusCode), checks=$($docChecks.Count))"
        }

        # Security check 1: DNS rebinding spoofed Host header must be rejected with HTTP 403 (even when LAN mode is active)
        $script:LanBound = $true
        $rLanHost = & $invokeTest 'GET' '/api/status' '' @{} "192.168.1.50:$testPort"
        if ($rLanHost.StatusCode -ne 200) {
            throw "SelfTest private LAN RFC1918 Host expected HTTP 200 when LanBound=true, got $($rLanHost.StatusCode)"
        }
        $rBadHost = & $invokeTest 'GET' '/api/status' '' @{} "evil.example.com:$testPort"
        $script:LanBound = $false
        if ($rBadHost.StatusCode -ne 403) {
            throw "SelfTest spoofed Host expected HTTP 403, got $($rBadHost.StatusCode)"
        }

        # Security check 2: Cross-origin POST must be rejected with HTTP 403
        $rBadOrigin = & $invokeTest 'POST' '/api/launch' '{"profile":"Express"}' @{ 'Origin' = 'https://evil.example.com'; 'X-Undervolty-UI' = '1' }
        if ($rBadOrigin.StatusCode -ne 403) {
            throw "SelfTest cross-origin POST expected HTTP 403, got $($rBadOrigin.StatusCode)"
        }

        # Security check 3: Unauthenticated POST without UI header or loopback Origin must be rejected with HTTP 403
        $rNoCsrf = & $invokeTest 'POST' '/api/launch' '{"profile":"Express"}' @{}
        if ($rNoCsrf.StatusCode -ne 403) {
            throw "SelfTest POST without CSRF header/Origin expected HTTP 403, got $($rNoCsrf.StatusCode)"
        }

        # Security check 4: Strict allowlist rejects invalid launch profiles & bad useSmartVfSeed types with HTTP 400
        $rBadLaunch = & $invokeTest 'POST' '/api/launch' '{"profile":"InvalidProfile"}' @{ 'X-Undervolty-UI' = '1' }
        if ($rBadLaunch.StatusCode -ne 400) {
            throw "SelfTest POST /api/launch invalid profile expected HTTP 400, got $($rBadLaunch.StatusCode)"
        }
        $rBadSmartSeed = & $invokeTest 'POST' '/api/launch' '{"profile":"Standard","useSmartVfSeed":"notabool"}' @{ 'X-Undervolty-UI' = '1' }
        if ($rBadSmartSeed.StatusCode -ne 400) {
            throw "SelfTest POST /api/launch non-boolean useSmartVfSeed expected HTTP 400, got $($rBadSmartSeed.StatusCode)"
        }
        $argsDefaultSeed = Get-LaunchArgumentsList -OrchestratorScriptPath 'C:\test\Start-OverclockFinder.ps1' -ProfileName 'Standard' -UseSmartVfSeed $true
        $argsNoSeed = Get-LaunchArgumentsList -OrchestratorScriptPath 'C:\test\Start-OverclockFinder.ps1' -ProfileName 'Standard' -UseSmartVfSeed $false
        if (($argsDefaultSeed -contains '-IgnoreSiliconHistory') -or ($argsNoSeed -notcontains '-IgnoreSiliconHistory')) {
            throw "SelfTest Get-LaunchArgumentsList failed -IgnoreSiliconHistory toggle check"
        }

        # Stop, Safety Dial & Multi-BCLK Silicon V/F Predictor checks: isolated temp state dir (zero repo pollution!)
        $origStateDir = $cfg.Paths.StateDir
        $origStateFile = $cfg.Paths.StateFile
        $origReportsDir = $cfg.Paths.ReportsDir
        $origProfilesDir = $cfg.Paths.ProfilesDir
        $tmpStopDir = Join-Path ([System.IO.Path]::GetTempPath()) "uf-webstop-selftest-$PID"
        try {
            $cfg.Paths.StateDir = $tmpStopDir
            $cfg.Paths.StateFile = Join-Path $tmpStopDir 'state.json'
            $cfg.Paths.ReportsDir = Join-Path $tmpStopDir 'reports'
            $cfg.Paths.ProfilesDir = Join-Path $tmpStopDir 'profiles'
            New-Item -ItemType Directory -Force -Path $tmpStopDir, $cfg.Paths.ReportsDir, $cfg.Paths.ProfilesDir | Out-Null

            $rStop = & $invokeTest 'POST' '/api/stop' '' @{ 'X-Undervolty-UI' = '1' }
            $jStop = $rStop.Body | ConvertFrom-Json
            if ($rStop.StatusCode -ne 200 -or -not (Get-Prop $jStop 'stopRequested' $false) -or -not (Test-Path (Join-Path $tmpStopDir 'stop.requested'))) {
                throw "SelfTest POST /api/stop failed to write stop.requested (HTTP $($rStop.StatusCode))"
            }

            # Verify POST /api/safety-dial (noLiveApply) updates state.json preserving discoveredFinalCo & clamping at 0!
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true
                startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 9 9950X3D'; cpuid = '0x00B40F40'; physicalCores = 2; isX3d = $true; archGeneration = 'Zen5'; coMax = 5; effectiveMaxTempC = 90.0 }
                cores = [ordered]@{
                    '0' = [ordered]@{ logicalCore = 0; ccd = 0; physicalSlot = 0; cppcPerfRank = 200; finalRecommendedCo = -30; hardCrashes = 0; softErrors = 0 }
                    '1' = [ordered]@{ logicalCore = 1; ccd = 0; physicalSlot = 1; cppcPerfRank = 190; finalRecommendedCo = -1; hardCrashes = 0; softErrors = 0 }
                }
            })
            $rDialOk = & $invokeTest 'POST' '/api/safety-dial' '{"action":"set","userSafetyAddCo":3,"coreAdjustMap":"0:2","noLiveApply":true}' @{ 'X-Undervolty-UI' = '1' }
            $jDialOk = $rDialOk.Body | ConvertFrom-Json
            if ($rDialOk.StatusCode -ne 200 -or (-not (Get-Prop $jDialOk 'ok' $false)) -or [string](Get-Prop $jDialOk 'coMap' '') -ne '0:-25,1:0') {
                throw "SelfTest POST /api/safety-dial expected coMap='0:-25,1:0', got HTTP $($rDialOk.StatusCode) body=$($rDialOk.Body)"
            }

            # Verify ABORTED_BASELINE_UNSTABLE safety: GET /api/status hides roughLimit & applyScript/QR,
            # and POST /api/safety-dial + POST /api/boot-profile (install) both return HTTP 400!
            Set-Content -Path (Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1') -Value '# stale apply script' -Encoding utf8NoBOM
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                status = 'ABORTED_BASELINE_UNSTABLE'; abortCategory = 'ECLK_FREQUENCY_CEILING'
                abortReason = 'Core 0 failed at CO=+15'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $true
                bclkMhz = 105.5; startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'; physicalCores = 2; isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 105.5; initialFmaxMhz = 4950; truePeakFmaxMhz = 5222; effectiveMaxTempC = 92.0 }
                cores = [ordered]@{
                    '0' = [ordered]@{ logicalCore = 0; ccd = 0; physicalSlot = 0; cppcPerfRank = 200; roughLimit = -8; deepIsolatedLimit = $null; combinedLimit = $null; finalRecommendedCo = $null; hardCrashes = 10; softErrors = 0 }
                    '1' = [ordered]@{ logicalCore = 1; ccd = 0; physicalSlot = 1; cppcPerfRank = 190; roughLimit = -12; deepIsolatedLimit = $null; combinedLimit = $null; finalRecommendedCo = $null; hardCrashes = 0; softErrors = 0 }
                }
            })
            $rAbSt = & $invokeTest 'GET' '/api/status'
            $jAbSt = $rAbSt.Body | ConvertFrom-Json
            $abHw = Get-Prop $jAbSt 'hardware' $null
            if ($rAbSt.StatusCode -ne 200 -or [string](Get-Prop $jAbSt 'status' '') -ne 'ABORTED_BASELINE_UNSTABLE' -or [bool](Get-Prop $jAbSt 'applyScriptAvailable' $true) -or [string](Get-Prop $jAbSt 'abortCategory' '') -ne 'ECLK_FREQUENCY_CEILING' -or [Math]::Abs([double](Get-Prop $abHw 'bclkMhz' 0) - 105.5) -gt 0.01 -or $null -ne $jAbSt.cores[0].finalCo -or [string]$jAbSt.cores[0].biosSign -ne 'Unverified' -or -not [string]::IsNullOrWhiteSpace([string](Get-Prop $jAbSt 'biosCheatSheetQrSvg' ''))) {
                throw "SelfTest GET /api/status on ABORTED state failed safety checks: body=$($rAbSt.Body)"
            }
            $rAbDial = & $invokeTest 'POST' '/api/safety-dial' '{"action":"set","userSafetyAddCo":2,"noLiveApply":true}' @{ 'X-Undervolty-UI' = '1' }
            if ($rAbDial.StatusCode -ne 400) {
                throw "SelfTest POST /api/safety-dial on ABORTED state expected HTTP 400, got $($rAbDial.StatusCode)"
            }
            $rAbBoot = & $invokeTest 'POST' '/api/boot-profile' '{"action":"install"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rAbBoot.StatusCode -ne 400) {
                throw "SelfTest POST /api/boot-profile install on ABORTED state expected HTTP 400, got $($rAbBoot.StatusCode)"
            }

            # Verify multi-BCLK Silicon V/F Memory & Sweet-Spot Predictor via /api/status and /api/predict
            $mkSimState = {
                param([double]$bclk, [int[]]$cos, [string]$profName)
                $cDict = [ordered]@{}
                for ($ci = 0; $ci -lt $cos.Length; $ci++) {
                    $fv = $cos[$ci]
                    $cDict["$ci"] = [ordered]@{
                        logicalCore = $ci; ccd = 0; physicalSlot = $ci; cppcPerfRank = (200 - ($ci * 5))
                        roughLimit = ($fv - 4); deepIsolatedLimit = ($fv - 1); combinedLimit = ($fv - 1)
                        discoveredFinalCo = $fv; finalRecommendedCo = $fv; hardCrashes = 0; softErrors = 0
                    }
                }
                return [ordered]@{
                    status = 'COMPLETED'; profileName = $profName; safetyBufferCo = 1; simulated = $true; bclkMhz = $bclk
                    startedUtc = [DateTime]::UtcNow.AddHours(-4).ToString('O'); completedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                    hardware = [ordered]@{
                        cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'; physicalCores = $cos.Length; logicalThreads = ($cos.Length * 2)
                        isX3d = $false; archGeneration = 'Zen4'; coMax = $(if ($bclk -gt 100.5) { 15 } else { 5 })
                        bclkMhz = $bclk; initialFmaxMhz = 4950; truePeakFmaxMhz = [int][Math]::Round(4950 * ($bclk / 100.0), [System.MidpointRounding]::AwayFromZero)
                        effectiveMaxTempC = 92.0
                    }
                    cores = $cDict
                }
            }
            $st100 = & $mkSimState 100.0 @(-33, -38, -35, -38, -37, -35) 'Overnight'
            $st103 = & $mkSimState 103.5 @(-5, -9, -8, -9, -10, -7) 'Overnight'
            $st105 = & $mkSimState 105.5 @(15, 14, 14, 14, 15, 14) 'Overnight'
            Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'sim-100.json') -Data ([ordered]@{ id = 'sim-100'; name = 'Stock 100'; bclkMhz = 100.0; savedUtc = [DateTime]::UtcNow.AddHours(-6).ToString('O'); state = $st100 })
            Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'sim-1035.json') -Data ([ordered]@{ id = 'sim-1035'; name = 'eCLK 103.5'; bclkMhz = 103.5; savedUtc = [DateTime]::UtcNow.AddHours(-3).ToString('O'); state = $st103 })
            Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'sim-1055.json') -Data ([ordered]@{ id = 'sim-1055'; name = 'eCLK 105.5'; bclkMhz = 105.5; savedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); state = $st105 })
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data $st105

            $rVfStatus = & $invokeTest 'GET' '/api/status'
            $jVfStatus = $rVfStatus.Body | ConvertFrom-Json
            $vfSi = Get-Prop $jVfStatus 'siliconIntelligence' $null
            if ($rVfStatus.StatusCode -ne 200 -or $null -eq $vfSi -or (-not [bool](Get-Prop $vfSi 'hasHistory' $false)) -or [int](Get-Prop $vfSi 'knotCount' 0) -ne 3 -or [Math]::Abs([double](Get-Prop $vfSi 'sweetSpotZeroWeakestBclk' 0) - 104.0) -gt 0.05) {
                throw "SelfTest multi-BCLK /api/status siliconIntelligence check failed: body=$($rVfStatus.Body)"
            }

            $rVfPred104 = & $invokeTest 'GET' '/api/predict?bclk=104.0'
            $jVfPred104 = $rVfPred104.Body | ConvertFrom-Json
            $pCores104 = @(Get-Prop $jVfPred104 'predictedCores' @())
            $finMap104 = ($pCores104 | ForEach-Object { [int]$_.predFinal }) -join ','
            if ($rVfPred104.StatusCode -ne 200 -or (-not [bool](Get-Prop $jVfPred104 'ok' $false)) -or (-not [bool](Get-Prop $jVfPred104 'hasHistory' $false)) -or ($null -ne (Get-Prop $jVfPred104 'profileName' $null)) -or [int](Get-Prop $jVfPred104 'predictedPeakFmaxMhz' 0) -ne 5148 -or [string](Get-Prop $jVfPred104 'confidence' '') -ne 'High' -or [int](Get-Prop $jVfPred104 'exceedsCeilingCores' -1) -ne 0 -or $finMap104 -ne '0,-4,-3,-4,-4,-2') {
                throw "SelfTest /api/predict?bclk=104.0 (no profile) expected finMap='0,-4,-3,-4,-4,-2', profileName=null, peakFmax=5148, High, got finMap='$finMap104', body=$($rVfPred104.Body)"
            }

            # Verify Standard-profile state.json does NOT shift default /api/predict?bclk=104.0 (+1 CO), while explicit &profile=Standard DOES shift +1 CO!
            $stStdPaused = [ordered]@{
                status = 'PAUSED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true; bclkMhz = 103.5
                startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 5 8400F'; cpuid = '0x00A70F52'; physicalCores = 6; logicalThreads = 12; isX3d = $false; archGeneration = 'Zen4'; coMax = 15; bclkMhz = 103.5; initialFmaxMhz = 4950; truePeakFmaxMhz = 5123; effectiveMaxTempC = 92.0 }
                cores = [ordered]@{}
            }
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data $stStdPaused
            $rVfPredNoShift = & $invokeTest 'GET' '/api/predict?bclk=104.0'
            $jVfPredNoShift = $rVfPredNoShift.Body | ConvertFrom-Json
            $finMapNoShift = (@(Get-Prop $jVfPredNoShift 'predictedCores' @()) | ForEach-Object { [int]$_.predFinal }) -join ','
            if ($rVfPredNoShift.StatusCode -ne 200 -or $finMapNoShift -ne '0,-4,-3,-4,-4,-2') {
                throw "SelfTest /api/predict?bclk=104.0 under Standard state.json must stay unshifted '0,-4,-3,-4,-4,-2', got '$finMapNoShift'"
            }
            $rVfPredStd = & $invokeTest 'GET' '/api/predict?bclk=104.0&profile=Standard'
            $jVfPredStd = $rVfPredStd.Body | ConvertFrom-Json
            $finMapStd = (@(Get-Prop $jVfPredStd 'predictedCores' @()) | ForEach-Object { [int]$_.predFinal }) -join ','
            if ($rVfPredStd.StatusCode -ne 200 -or [string](Get-Prop $jVfPredStd 'profileName' '') -ne 'Standard' -or $finMapStd -ne '1,-3,-2,-3,-3,-1') {
                throw "SelfTest /api/predict?bclk=104.0&profile=Standard expected shifted '1,-3,-2,-3,-3,-1', got '$finMapStd', body=$($rVfPredStd.Body)"
            }

            # Verify absent state.json with live-matching Overnight profiles also stays unshifted (C0 == 0 at 104.0)
            $liveIdentSt = Get-LiveProcessorIdentity
            if ($null -ne $liveIdentSt -and (-not [string]::IsNullOrWhiteSpace($liveIdentSt.CpuName)) -and $liveIdentSt.PhysicalCores -gt 0) {
                Remove-Item -Path $cfg.Paths.StateFile -Force -ErrorAction SilentlyContinue
                Get-ChildItem -Path $cfg.Paths.ProfilesDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
                $liveN = [int]$liveIdentSt.PhysicalCores
                $pat100 = @(-33, -38, -35, -38, -37, -35)
                $pat103 = @(-5, -9, -8, -9, -10, -7)
                $pat105 = @(15, 14, 14, 14, 15, 14)
                $mkLiveProf = {
                    param([double]$bclk, [int[]]$pat)
                    $cDict = [ordered]@{}
                    for ($ci = 0; $ci -lt $liveN; $ci++) {
                        $fv = $pat[$ci % $pat.Length]
                        $cDict["$ci"] = [ordered]@{ logicalCore = $ci; ccd = 0; physicalSlot = $ci; cppcPerfRank = (200 - $ci); roughLimit = ($fv - 4); deepIsolatedLimit = ($fv - 1); combinedLimit = ($fv - 1); discoveredFinalCo = $fv; finalRecommendedCo = $fv; hardCrashes = 0; softErrors = 0 }
                    }
                    return [ordered]@{
                        status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $false; bclkMhz = $bclk
                        startedUtc = [DateTime]::UtcNow.AddHours(-4).ToString('O'); completedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                        hardware = [ordered]@{ cpuName = $liveIdentSt.CpuName; cpuid = $liveIdentSt.Cpuid; physicalCores = $liveN; logicalThreads = $liveIdentSt.LogicalThreads; isX3d = [bool]$liveIdentSt.IsX3d; archGeneration = 'Zen4'; coMax = $(if ($bclk -gt 100.5) { 15 } else { 5 }); bclkMhz = $bclk; initialFmaxMhz = 4950; effectiveMaxTempC = 92.0 }
                        cores = $cDict
                    }
                }
                Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'live-100.json') -Data ([ordered]@{ id = 'live-100'; name = 'Live 100'; bclkMhz = 100.0; savedUtc = [DateTime]::UtcNow.AddHours(-6).ToString('O'); state = (& $mkLiveProf 100.0 $pat100) })
                Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'live-1035.json') -Data ([ordered]@{ id = 'live-1035'; name = 'Live 103.5'; bclkMhz = 103.5; savedUtc = [DateTime]::UtcNow.AddHours(-3).ToString('O'); state = (& $mkLiveProf 103.5 $pat103) })
                Save-JsonAtomic -Path (Join-Path $cfg.Paths.ProfilesDir 'live-1055.json') -Data ([ordered]@{ id = 'live-1055'; name = 'Live 105.5'; bclkMhz = 105.5; savedUtc = [DateTime]::UtcNow.AddHours(-1).ToString('O'); state = (& $mkLiveProf 105.5 $pat105) })
                $rAbsent = & $invokeTest 'GET' '/api/predict?bclk=104.0'
                $jAbsent = $rAbsent.Body | ConvertFrom-Json
                $absCores = @(Get-Prop $jAbsent 'predictedCores' @())
                if ($rAbsent.StatusCode -ne 200 -or (-not [bool](Get-Prop $jAbsent 'hasHistory' $false)) -or ($null -ne (Get-Prop $jAbsent 'profileName' $null)) -or $absCores.Count -ne $liveN -or [int]$absCores[0].predFinal -ne 0) {
                    throw "SelfTest /api/predict?bclk=104.0 with absent state.json expected C0=0 (unshifted), got body=$($rAbsent.Body)"
                }
            }

            $rVfPred106 = & $invokeTest 'GET' '/api/predict?bclk=106.0'
            $jVfPred106 = $rVfPred106.Body | ConvertFrom-Json
            if ($rVfPred106.StatusCode -ne 200 -or [int](Get-Prop $jVfPred106 'exceedsCeilingCores' 0) -le 0) {
                throw "SelfTest /api/predict?bclk=106.0 expected exceedsCeilingCores > 0, got body=$($rVfPred106.Body)"
            }

            # Verify upgraded BIOS Pocket Guide auto-mode & Blissful Ignorance across states/boards
            Remove-Item -Path $cfg.Paths.StateFile -Force -ErrorAction SilentlyContinue
            $rBiosPrep = & $invokeTest 'GET' '/?view=bios'
            if ($rBiosPrep.StatusCode -ne 200 -or $rBiosPrep.Body -notmatch 'data-bp-mode="prep"' -or $rBiosPrep.Body -notmatch 'bpHowToEnterCard' -or $rBiosPrep.Body -notmatch 'bpModeSwitch' -or $rBiosPrep.Body -match 'bpUnlocksCard') {
                throw "SelfTest GET /?view=bios (IDLE) failed prep auto-mode / zero-unlocks checks"
            }

            if ($null -ne $liveIdentSt -and (-not [string]::IsNullOrWhiteSpace($liveIdentSt.CpuName)) -and $liveIdentSt.PhysicalCores -gt 0) {
                $liveCoresN = [int]$liveIdentSt.PhysicalCores
                $finDict = [ordered]@{}
                for ($ci = 0; $ci -lt $liveCoresN; $ci++) {
                    $fv = -1 - ($ci * 3)
                    $finDict["$ci"] = [ordered]@{ logicalCore = $ci; ccd = 0; physicalSlot = $ci; cppcPerfRank = (200 - $ci); finalRecommendedCo = $fv; discoveredFinalCo = $fv; hardCrashes = 0; softErrors = 0 }
                }
                Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                    status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true; bclkMhz = 100.0
                    startedUtc = [DateTime]::UtcNow.AddHours(-2).ToString('O'); completedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                    hardware = [ordered]@{ cpuName = $liveIdentSt.CpuName; cpuid = $liveIdentSt.Cpuid; physicalCores = $liveCoresN; logicalThreads = $liveIdentSt.LogicalThreads; isX3d = [bool]$liveIdentSt.IsX3d; archGeneration = 'Zen4'; mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'; bclkMhz = 100.0; effectiveMaxTempC = 92.0 }
                    cores = $finDict
                })
                $rBiosFin = & $invokeTest 'GET' '/?view=bios'
                if ($rBiosFin.StatusCode -ne 200 -or $rBiosFin.Body -notmatch 'data-bp-mode="final"' -or $rBiosFin.Body -notmatch ([regex]::Escape("0 of $liveCoresN Cores Entered")) -or $rBiosFin.Body -notmatch 'Negative 1' -or $rBiosFin.Body -notmatch 'Per Core' -or $rBiosFin.Body -notmatch 'Press <kbd class="bp-kbd">F7</kbd>' -or $rBiosFin.Body -match 'bpUnlocksCard') {
                    throw "SelfTest GET /?view=bios (COMPLETED ASUS) failed final auto-mode / core card / F7 checks"
                }
                if (-not [string]::IsNullOrWhiteSpace($SelfTestDumpBiosPath)) {
                    [System.IO.File]::WriteAllText($SelfTestDumpBiosPath, $rBiosFin.Body, [System.Text.UTF8Encoding]::new($false))
                }
            }

            # Blissful Ignorance check: Sync Zen4 1-CCD (7800X3D + MSI B650) emits ONLY 2 unlocks (no async_eclk/zen5/dual-ccd)
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                status = 'PAUSED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true; bclkMhz = 100.0
                startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 7 7800X3D'; cpuid = '0x00A60F12'; physicalCores = 8; logicalThreads = 16; isX3d = $true; ccds = 1; archGeneration = 'Zen4'; mbVendor = 'Micro-Star International Co., Ltd.'; mbName = 'MAG B650 TOMAHAWK WIFI'; bclkMhz = 100.0; effectiveMaxTempC = 87.0 }
                cores = [ordered]@{}
            })
            $rSyncSt = & $invokeTest 'GET' '/api/status'
            $jSyncSt = $rSyncSt.Body | ConvertFrom-Json
            $syncAdv = Get-Prop $jSyncSt 'advisor' $null
            $syncUnlIds = @(@(Get-Prop $syncAdv 'unlocks' @()) | ForEach-Object { [string]$_.id })
            if ($syncUnlIds.Count -ne 2 -or ($syncUnlIds -contains 'async_eclk') -or ($syncUnlIds -contains 'zen5_curve_shaper') -or ($syncUnlIds -contains 'x3d_dual_ccd_parking')) {
                throw "SelfTest Blissful Ignorance failed for 7800X3D+MSI B650: got unlock IDs '$($syncUnlIds -join ',')'"
            }

            # Gigabyte board omits F7 Advanced Mode pill on /?view=bios
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                status = 'PAUSED'; profileName = 'Standard'; safetyBufferCo = 2; simulated = $true; bclkMhz = 100.0
                startedUtc = [DateTime]::UtcNow.ToString('O'); updatedUtc = [DateTime]::UtcNow.ToString('O')
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 7 9800X3D'; cpuid = '0x00B40F40'; physicalCores = 8; logicalThreads = 16; isX3d = $true; ccds = 1; archGeneration = 'Zen5'; mbVendor = 'Gigabyte Technology Co., Ltd.'; mbName = 'X870 AORUS ELITE WIFI7'; bclkMhz = 100.0; effectiveMaxTempC = 90.0 }
                cores = [ordered]@{}
            })
            $rBiosGb = & $invokeTest 'GET' '/?view=bios'
            $gbEnterMatch = [regex]::Match($rBiosGb.Body, '(?s)id="bpHowToEnterPills">(.*?)</div>\s*</div>')
            $gbEnterHtml = if ($gbEnterMatch.Success) { $gbEnterMatch.Groups[1].Value } else { '' }
            if ($rBiosGb.StatusCode -ne 200 -or $gbEnterHtml -notmatch 'Tap <kbd class="bp-kbd">Del</kbd> repeatedly' -or $gbEnterHtml -match 'Press <kbd class="bp-kbd">F7</kbd>') {
                throw "SelfTest GET /?view=bios (Gigabyte) expected Del key and NO F7 pill in bpHowToEnterPills, got '$gbEnterHtml'"
            }

            # Verify read-only in-memory completed-run history backfill in /api/status (never creates/mutates run_history.json on disk)
            $histFileTmp = Join-Path $cfg.Paths.StateDir 'run_history.json'
            Remove-Item -Path $histFileTmp -Force -ErrorAction SilentlyContinue
            $synthCompUtc = [DateTime]::UtcNow.AddMinutes(-12).ToString('O')
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data ([ordered]@{
                status = 'COMPLETED'; profileName = 'Overnight'; safetyBufferCo = 1; simulated = $false; bclkMhz = 100.0
                startedUtc = [DateTime]::UtcNow.AddHours(-4).ToString('O'); completedUtc = $synthCompUtc; updatedUtc = $synthCompUtc
                hardware = [ordered]@{ cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; physicalCores = 2; logicalThreads = 4; isX3d = $true; ccds = 2; archGeneration = 'Zen5'; coMax = 5; bclkMhz = 100.0; effectiveMaxTempC = 90.0 }
                cores = [ordered]@{
                    '0' = [ordered]@{ logicalCore = 0; ccd = 0; physicalSlot = 0; cppcPerfRank = 200; discoveredFinalCo = -28; finalRecommendedCo = -28; hardCrashes = 0; softErrors = 0 }
                    '1' = [ordered]@{ logicalCore = 1; ccd = 1; physicalSlot = 1; cppcPerfRank = 190; discoveredFinalCo = -24; finalRecommendedCo = -24; hardCrashes = 0; softErrors = 0 }
                }
            })
            $rSynthSt = & $invokeTest 'GET' '/api/status'
            $jSynthSt = $rSynthSt.Body | ConvertFrom-Json
            $synthHistArr = @(Get-Prop $jSynthSt 'runHistory' @())
            if ($rSynthSt.StatusCode -ne 200 -or (Test-Path -Path $histFileTmp) -or $synthHistArr.Count -ne 1 -or [string]$synthHistArr[0].coMap -ne '0:-28,1:-24' -or [string]$synthHistArr[0].cpuName -notmatch '9950X3D') {
                throw "SelfTest /api/status read-only completed-run history backfill failed (diskExists=$(Test-Path $histFileTmp), count=$($synthHistArr.Count), body=$($rSynthSt.Body))"
            }
            # Duplicate prevention when run_history.json already contains an entry with the same CPU + CO map (and prepends when older different run exists)
            Save-JsonAtomic -Path $histFileTmp -Data @([ordered]@{
                id = 'Standard|2026-12-01T00:00:00|0:-35,1:-32'; completedUtc = '2026-12-01T00:00:00.0000000Z'; profileName = 'Standard'
                cpuName = 'AMD Ryzen 5 8400F 6-Core Processor'; physicalCores = 2; bclkMhz = 100.0; avgFinalCo = -33.5; coMap = '0:-35,1:-32'; soakHours = 1.0
            })
            $rSynthPrepend = & $invokeTest 'GET' '/api/status'
            $jSynthPrepend = $rSynthPrepend.Body | ConvertFrom-Json
            $prependArr = @(Get-Prop $jSynthPrepend 'runHistory' @())
            if ($rSynthPrepend.StatusCode -ne 200 -or $prependArr.Count -ne 2 -or [string]$prependArr[0].coMap -ne '0:-28,1:-24' -or [string]$prependArr[1].coMap -ne '0:-35,1:-32') {
                throw "SelfTest /api/status completed-run history prepend order failed (count=$($prependArr.Count))"
            }
            Save-JsonAtomic -Path $histFileTmp -Data @([ordered]@{
                id = 'Overnight|2026-12-20T00:00:00|0:-28,1:-24'; completedUtc = '2026-12-20T00:00:00.0000000Z'; profileName = 'Overnight'
                cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; physicalCores = 2; bclkMhz = 100.0; avgFinalCo = -26.0; coMap = '0:-28,1:-24'; soakHours = 4.0
            })
            $rSynthDedup = & $invokeTest 'GET' '/api/status'
            $jSynthDedup = $rSynthDedup.Body | ConvertFrom-Json
            $dedupArr = @(Get-Prop $jSynthDedup 'runHistory' @())
            if ($rSynthDedup.StatusCode -ne 200 -or $dedupArr.Count -ne 1) {
                throw "SelfTest /api/status completed-run history dedup failed (expected 1, got $($dedupArr.Count))"
            }
            Remove-Item -Path $histFileTmp -Force -ErrorAction SilentlyContinue

            # Verify tail-chunk log/telemetry reader returns exact header & trailing rows even when file >> TailBytes
            $bigEvFile = Join-Path $tmpStopDir 'big_events.jsonl'
            $bigCsvFile = Join-Path $tmpStopDir 'big_telemetry.csv'
            $evSb = [System.Text.StringBuilder]::new()
            for ($ei = 1; $ei -le 400; $ei++) {
                [void]$evSb.AppendLine("{`"idx`":$ei,`"msg`":`"$(('x' * 80))`"}")
            }
            [System.IO.File]::WriteAllText($bigEvFile, $evSb.ToString(), [System.Text.UTF8Encoding]::new($false))
            $evTail = Read-TailLinesShared -Path $bigEvFile -MaxLines 5 -TailBytes 4096
            if ($evTail.Lines.Count -ne 5 -or $evTail.Lines[0] -notmatch '"idx":396' -or $evTail.Lines[4] -notmatch '"idx":400') {
                throw "SelfTest Read-TailLinesShared (events) expected idx 396..400, got count=$($evTail.Lines.Count) first='$($evTail.Lines[0])' last='$($evTail.Lines[-1])'"
            }
            $csvSb = [System.Text.StringBuilder]::new()
            [void]$csvSb.AppendLine('TimestampUtc,TctlC,EffectiveMhz,ReportedMhz')
            for ($ti = 1; $ti -le 400; $ti++) {
                [void]$csvSb.AppendLine("2026-12-23T00:00:00Z,$ti.0,5500,5520")
            }
            [System.IO.File]::WriteAllText($bigCsvFile, $csvSb.ToString(), [System.Text.UTF8Encoding]::new($false))
            $csvTail = Read-TailLinesShared -Path $bigCsvFile -MaxLines 5 -TailBytes 4096 -IncludeHeaderLine
            if ($csvTail.Header -ne 'TimestampUtc,TctlC,EffectiveMhz,ReportedMhz' -or $csvTail.Lines.Count -ne 5 -or $csvTail.Lines[0] -notmatch ',396\.0,' -or $csvTail.Lines[4] -notmatch ',400\.0,') {
                throw "SelfTest Read-TailLinesShared (telemetry) expected header + rows 396..400, got hdr='$($csvTail.Header)' count=$($csvTail.Lines.Count)"
            }

            # GPU Control Center API & Security SelfTests (read-only + isolated temp dir — zero live GPU clock mutations)
            $rGpuView = & $invokeTest 'GET' '/?view=gpu'
            if ($rGpuView.StatusCode -ne 200 -or $rGpuView.Body -notmatch 'data-initial-view="gpu"' -or $rGpuView.Body -notmatch 'id="gpuView"') {
                throw "SelfTest GET /?view=gpu failed (HTTP $($rGpuView.StatusCode))"
            }
            $rGpuSt = & $invokeTest 'GET' '/api/gpu/status'
            $jGpuSt = $rGpuSt.Body | ConvertFrom-Json
            if ($rGpuSt.StatusCode -ne 200 -or (-not (Get-Prop $jGpuSt 'ok' $false)) -or $null -eq (Get-Prop $jGpuSt 'capabilities' $null)) {
                throw "SelfTest GET /api/gpu/status failed (HTTP $($rGpuSt.StatusCode))"
            }

            # LAN Privacy Guard: seed mock saved GPU profiles (0, 1, 2 + malformed), discovery state (with nested steps[] & hardware.error),
            # and boot startup metadata with local paths, and verify GET /api/gpu/status strips all local filesystem paths
            # across loopback & LAN responses while internal helpers still retain full paths
            if ([string]$rGpuSt.Body -notmatch '"profiles":\[\]') {
                throw "SelfTest GET /api/gpu/status (empty) expected JSON array 'profiles':[], got: $($rGpuSt.Body)"
            }
            $mockGpuProfDir = Join-Path $cfg.Paths.ProfilesDir 'gpu'
            New-Item -ItemType Directory -Force -Path $mockGpuProfDir | Out-Null
            $mockGpuProfFile = Join-Path $mockGpuProfDir 'mock-rtx5080-sweet.uvgpu.json'
            $mockGpuProfFile2 = Join-Path $mockGpuProfDir 'mock-rtx5080-quiet.uvgpu.json'
            $mockGpuBadArrFile = Join-Path $mockGpuProfDir 'malformed-array.uvgpu.json'
            $mockGpuBadVerFile = Join-Path $mockGpuProfDir 'malformed-ver.uvgpu.json'
            $mockSecretPath = 'C:\Users\secretuser\AppData\Local\Undervolty\profiles\gpu\mock-rtx5080-sweet.uvgpu.json'
            Save-JsonAtomic -Path $mockGpuProfFile -Data ([ordered]@{
                schemaVersion       = 1
                id                  = 'mock-rtx5080-sweet'
                name                = 'RTX 5080 SweetSpot (C:\Users\Jane Doe\AppData\Local\Undervolty\sweet.uvgpu.json)'
                fileName            = 'C:\Users\alice\spoofed.uvgpu.json'
                sourcePath          = 'C:\Users\secretuser\usb\from_usb.uvgpu.json'
                savedUtc            = [DateTime]::UtcNow.ToString('O')
                sourcePlatform      = 'Undervolty-Windows'
                goalPreset          = 'SweetSpot'
                gpuVendor           = 'NVIDIA'
                gpuName             = 'NVIDIA GeForce RTX 5080'
                pciDeviceId         = '0x2C0210DE'
                driverVersion       = '616.56'
                method              = 'nvml_clock_offset_v1_locked_cap'
                coreClockOffsetMhz  = 240
                maxLockedClockMhz   = 2820
                memClockOffsetMhz   = 1250
                powerLimitWatts     = 360.0
                safetyMarginCoreMhz = -15
                safetyMarginMemMhz  = -250
                capabilities        = [ordered]@{ error = 'Could not open C:\Program Files (x86)\NVIDIA Corporation\NVSMI\nvml.dll in Phase 1/4' }
                notes               = "Imported from '$mockSecretPath' via https://undervolty.dev/gpu"
            })
            $mockGpuStateFile = Join-Path $cfg.Paths.StateDir 'gpu_state.json'
            Save-JsonAtomic -Path $mockGpuStateFile -Data ([ordered]@{
                schemaVersion       = 1
                status              = 'ABORTED'
                isSimulated         = $true
                goalPreset          = 'SweetSpot'
                tuneProfile         = 'Standard'
                phaseIndex          = 4
                totalPhases         = 5
                currentPhase        = 'Aborted'
                percentComplete     = 85.0
                stageLabel          = 'Failed reading C:\Users\Jane Doe\AppData\Local\Undervolty\state\gpu_state.json in Phase 4/4'
                abortReason         = 'Access denied to C:\ and (C:\Users\secretuser\gpu_state.json)'
                activeProfileId     = 'mock-rtx5080-sweet'
                activeProfileName   = 'RTX 5080 SweetSpot'
                activeProfilePath   = $mockSecretPath
                hardware            = [ordered]@{ error = 'NVML probe failed at \\?\C:\Users\Jane Doe\nvml.dll'; loadedLibraryPath = 'C:\Windows\System32\nvml.dll' }
                steps               = @(
                    [ordered]@{ phaseIndex = 4; outcome = 'FAIL'; detail = 'Write failed: C:\Users\Jane Doe\AppData\Local\Undervolty\profiles\gpu\mock-rtx5080-sweet.uvgpu.json' }
                )
            })
            $mockGpuBootFile = Join-Path $cfg.Paths.StateDir 'gpu_boot_auto_apply.json'
            Save-JsonAtomic -Path $mockGpuBootFile -Data ([ordered]@{
                schemaVersion      = 1
                enabled            = $true
                taskInstalled      = $true
                status             = 'ACTIVE'
                profileId          = 'mock-rtx5080-sweet'
                profileName        = 'RTX 5080 SweetSpot'
                profilePath        = $mockSecretPath
                goalPreset         = 'SweetSpot'
                coreClockOffsetMhz = 240
                maxLockedClockMhz  = 2820
                memClockOffsetMhz  = 1250
                powerLimitWatts    = 360.0
                abortReason        = 'Guard file /tmp/uf-webstop-selftest-1/guard.json and /mnt/c/Users/secretuser/a.json and file:///C:/Users/secretuser/b.json'
            })

            # 1-profile + 1-step check (ensures both profiles and discovery.steps serialize as JSON arrays, not single objects)
            $rGpuPriv1 = & $invokeTest 'GET' '/api/gpu/status'
            $privBody1 = [string]$rGpuPriv1.Body
            if ($rGpuPriv1.StatusCode -ne 200 -or $privBody1 -notmatch '"profiles":\[\{' -or $privBody1 -notmatch '"steps":\[\{') {
                throw "SelfTest GET /api/gpu/status (1 profile / 1 step) expected JSON arrays for profiles & steps: body=$privBody1"
            }

            # Add 2nd valid profile + 2 malformed .uvgpu.json files and verify simulated LAN Host + non-loopback payload
            Save-JsonAtomic -Path $mockGpuProfFile2 -Data ([ordered]@{
                schemaVersion       = 1
                id                  = 'mock-rtx5080-quiet'
                name                = 'RTX 5080 Quiet'
                savedUtc            = [DateTime]::UtcNow.AddMinutes(-5).ToString('O')
                sourcePlatform      = 'Undervolty-Windows'
                goalPreset          = 'Quiet'
                gpuVendor           = 'NVIDIA'
                gpuName             = 'NVIDIA GeForce RTX 5080'
                pciDeviceId         = '0x2C0210DE'
                driverVersion       = '616.56'
                method              = 'nvml_clock_offset_v1_locked_cap'
                coreClockOffsetMhz  = 195
                maxLockedClockMhz   = 2550
                memClockOffsetMhz   = 1000
                powerLimitWatts     = 288.0
                notes               = 'Quiet preset (C:\Users\secretuser\quiet.uvgpu.json) · https://undervolty.dev/gpu'
            })
            Set-Content -Path $mockGpuBadArrFile -Value '[1, 2, 3]' -Encoding utf8NoBOM
            Set-Content -Path $mockGpuBadVerFile -Value '{"schemaVersion":"invalid"}' -Encoding utf8NoBOM

            $script:LanBound = $true
            try {
                $rGpuPriv = & $invokeTest 'GET' '/api/gpu/status' '' @{} "192.168.1.50:$testPort"
            } finally {
                $script:LanBound = $false
            }
            $jGpuPriv = $rGpuPriv.Body | ConvertFrom-Json
            $privProfs = @((Get-Prop $jGpuPriv 'profiles' @()))
            $privDisc = Get-Prop $jGpuPriv 'discovery' $null
            $privBoot = Get-Prop $jGpuPriv 'bootStartup' $null
            $privBody = [string]$rGpuPriv.Body
            if ($rGpuPriv.StatusCode -ne 200 -or $privProfs.Count -ne 2) {
                throw "SelfTest GET /api/gpu/status (LAN 2 valid + 2 malformed) expected 2 profiles, got HTTP $($rGpuPriv.StatusCode) count=$($privProfs.Count) body=$privBody"
            }
            $sweetProf = $privProfs | Where-Object { [string]$_.id -eq 'mock-rtx5080-sweet' } | Select-Object -First 1
            if ($null -eq $sweetProf -or
                [string](Get-Prop $sweetProf 'fileName' '') -ne 'mock-rtx5080-sweet.uvgpu.json' -or
                $null -ne $sweetProf.PSObject.Properties['filePath'] -or
                $null -ne $sweetProf.PSObject.Properties['sourcePath'] -or
                $null -ne $privDisc.PSObject.Properties['activeProfilePath'] -or
                $null -ne $privBoot.PSObject.Properties['profilePath']) {
                throw "SelfTest GET /api/gpu/status failed path-field omission/authoritative basename check: body=$privBody"
            }
            $lanPayloadDirect = Get-GpuStatusApiPayload -IsLoopback $false
            $lanJsonDirect = $lanPayloadDirect | ConvertTo-Json -Depth 10 -Compress
            if ([bool]$lanPayloadDirect['canMutate'] -ne $false -or $lanJsonDirect -match 'secretuser|Jane Doe|\bDoe\b|spoofed\.uvgpu\.json') {
                throw "SelfTest Get-GpuStatusApiPayload -IsLoopback `$false failed canMutate/privacy check: $lanJsonDirect"
            }
            if ($privBody -match '"(?:filePath|activeProfilePath|profilePath|sourcePath|destinationPath|loadedLibraryPath)"\s*:' -or
                $privBody -match '(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|/(?!/))' -or
                $privBody -match 'secretuser|Jane Doe|\bDoe\b|Program Files|spoofed\.uvgpu\.json|uf-webstop-selftest|file://|/tmp/|/mnt/c') {
                throw "SelfTest GET /api/gpu/status leaked local filesystem path in JSON response: body=$privBody"
            }
            if ([string](Get-Prop $sweetProf 'notes' '') -notmatch 'https://undervolty\.dev/gpu' -or
                [string](Get-Prop $privDisc 'stageLabel' '') -notmatch 'Phase 4/4' -or
                [string](Get-Prop $privDisc 'abortReason' '') -notmatch '\(\[path\]\)' -or
                [string](Get-Prop $sweetProf 'pciDeviceId' '') -ne '0x2C0210DE') {
                throw "SelfTest GET /api/gpu/status corrupted legitimate URL/Phase/paren/PCI text: body=$privBody"
            }
            # Edge cases: deep non-mutation, spoofed fileName without filePath rejected, trailing-slash dir path, UNC/POSIX/spaced paths in text
            $origMemObj = [ordered]@{
                id          = 'x'
                fileName    = '../evil/spoofed.uvgpu.json'
                filePath    = 'C:\Users\secretuser\AppData\Local\Undervolty\profiles\gpu\x.uvgpu.json'
                hardware    = [ordered]@{ error = 'Failed loading C:\Users\Jane Doe\nvml.dll' }
                steps       = @([ordered]@{ detail = 'Saved C:\Users\John Doe\My Profiles\rtx 5080.uvgpu.json, retrying.' })
                abortReason = 'Failed reading "C:\Users\John Doe\secret.json" or \\nas\share\dump.bin or /home/secretuser/gpu.json (see https://undervolty.dev/gpu)'
            }
            $sanMemObj = Copy-GpuSanitizedApiObject -Source $origMemObj -KeepFileName
            if ($sanMemObj.Contains('filePath') -or $sanMemObj['fileName'] -ne 'x.uvgpu.json' -or
                $origMemObj['filePath'] -notmatch 'secretuser' -or
                $origMemObj['hardware']['error'] -notmatch 'Jane Doe' -or
                $origMemObj['steps'][0]['detail'] -notmatch 'John Doe' -or
                $sanMemObj['hardware']['error'] -match 'Jane Doe|\bDoe\b' -or
                $sanMemObj['steps'][0]['detail'] -match 'John Doe|My Profiles|5080\.uvgpu\.json' -or
                $sanMemObj['steps'][0]['detail'] -notmatch '\[path\], retrying\.' -or
                $sanMemObj['abortReason'] -match 'John Doe|nas|secretuser|(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|/(?!/))' -or
                $sanMemObj['abortReason'] -notmatch 'https://undervolty\.dev/gpu') {
                throw "SelfTest Copy-GpuSanitizedApiObject failed deep non-mutation or nested/spaced-path redaction: $($sanMemObj | ConvertTo-Json -Depth 10 -Compress)"
            }
            $spoofOnlySan = Copy-GpuSanitizedApiObject -Source ([ordered]@{ id = 'x'; fileName = '../evil/spoofed.uvgpu.json' }) -KeepFileName
            if ($spoofOnlySan.Contains('fileName')) {
                throw "SelfTest Copy-GpuSanitizedApiObject accepted traversal fileName when filePath absent"
            }
            $dirOnlySan = Copy-GpuSanitizedApiObject -Source ([ordered]@{ id = 'x'; filePath = 'C:\Users\secretuser\' }) -KeepFileName
            if ($dirOnlySan.Contains('fileName') -or $dirOnlySan.Contains('filePath')) {
                throw "SelfTest Copy-GpuSanitizedApiObject leaked fileName/filePath for trailing-slash dir path"
            }
            # Internal PowerShell callers (e.g. Invoke-GpuActionApi) must still retain full local paths
            $intDisc = Get-GpuDiscoveryState -Config $cfg
            $intBoot = Get-GpuBootAutoApplyStatus -Config $cfg
            $intProfs = @(Get-SavedGpuProfiles -Config $cfg)
            $intSweet = $intProfs | Where-Object { [string]$_['id'] -eq 'mock-rtx5080-sweet' } | Select-Object -First 1
            if ([string]$intDisc['activeProfilePath'] -ne $mockSecretPath -or
                [string]$intBoot['profilePath'] -ne $mockSecretPath -or
                $intProfs.Count -ne 2 -or $null -eq $intSweet -or [string]$intSweet['filePath'] -ne $mockGpuProfFile) {
                throw "SelfTest internal GPU helpers lost full paths after /api/gpu/status sanitization"
            }
            # Malformed gpu_state.json / gpu_boot_auto_apply.json must not crash GET /api/gpu/status
            Set-Content -Path $mockGpuStateFile -Value '[1, 2, 3]' -Encoding utf8NoBOM
            Set-Content -Path $mockGpuBootFile -Value '[1, 2, 3]' -Encoding utf8NoBOM
            $rGpuMalformed = & $invokeTest 'GET' '/api/gpu/status'
            $jGpuMalformed = $rGpuMalformed.Body | ConvertFrom-Json
            if ($rGpuMalformed.StatusCode -ne 200 -or [string](Get-Prop (Get-Prop $jGpuMalformed 'discovery' $null) 'status' '') -ne 'IDLE' -or [string](Get-Prop (Get-Prop $jGpuMalformed 'bootStartup' $null) 'status' '') -ne 'NOT_INSTALLED') {
                throw "SelfTest GET /api/gpu/status crashed or failed fallback on malformed state/boot JSON: HTTP $($rGpuMalformed.StatusCode) body=$($rGpuMalformed.Body)"
            }
            Remove-Item -Path $mockGpuStateFile, $mockGpuBootFile, $mockGpuProfFile, $mockGpuProfFile2, $mockGpuBadArrFile, $mockGpuBadVerFile -Force -ErrorAction SilentlyContinue

            $rGpuNoCsrf = & $invokeTest 'POST' '/api/gpu/start' '{"goal":"SweetSpot","profile":"Quick"}' @{}
            if ($rGpuNoCsrf.StatusCode -ne 403) {
                throw "SelfTest POST /api/gpu/start without CSRF expected HTTP 403, got $($rGpuNoCsrf.StatusCode)"
            }
            $rGpuBadGoal = & $invokeTest 'POST' '/api/gpu/start' '{"goal":"BogusGoal","profile":"Quick"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuBadGoal.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/start invalid goal expected HTTP 400, got $($rGpuBadGoal.StatusCode)"
            }
            $rGpuBadApply = & $invokeTest 'POST' '/api/gpu/apply' '{"coreClockOffsetMhz":9999}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuBadApply.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/apply out-of-range expected HTTP 400, got $($rGpuBadApply.StatusCode)"
            }
            $rGpuBadSave = & $invokeTest 'POST' '/api/gpu/save' '{"coreClockOffsetMhz":9999,"goalPreset":"SweetSpot"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuBadSave.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/save out-of-range expected HTTP 400, got $($rGpuBadSave.StatusCode)"
            }
            $rGpuZeroSave = & $invokeTest 'POST' '/api/gpu/save' '{"coreClockOffsetMhz":0,"maxLockedClockMhz":0,"memClockOffsetMhz":0,"goalPreset":"SweetSpot"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuZeroSave.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/save stock-zero no-op expected HTTP 400, got $($rGpuZeroSave.StatusCode)"
            }
            $rGpuBadStartup = & $invokeTest 'POST' '/api/gpu/startup' '{"enable":true,"memClockOffsetMhz":99999,"goalPreset":"SweetSpot"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuBadStartup.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/startup out-of-range expected HTTP 400, got $($rGpuBadStartup.StatusCode)"
            }
            $rGpuZeroStartup = & $invokeTest 'POST' '/api/gpu/startup' '{"enable":true,"coreClockOffsetMhz":0,"maxLockedClockMhz":0,"memClockOffsetMhz":0,"goalPreset":"SweetSpot"}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuZeroStartup.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/startup stock-zero no-op expected HTTP 400, got $($rGpuZeroStartup.StatusCode)"
            }
            $rGpuStop = & $invokeTest 'POST' '/api/gpu/stop' '{}' @{ 'X-Undervolty-UI' = '1' }
            if ($rGpuStop.StatusCode -ne 200 -or (-not (Test-Path (Join-Path $cfg.Paths.StateDir 'gpu_stop.flag')))) {
                throw "SelfTest POST /api/gpu/stop failed to write gpu_stop.flag (HTTP $($rGpuStop.StatusCode))"
            }

            # Smart Auto-Pilot API validation (rejects path traversal/backslash .exe, persists clean leaf rules, zero path leaks)
            $rSmartBadExe = & $invokeTest 'POST' '/api/gpu/smart' '{"action":"saveConfig","appRules":[{"exeName":"C:\\bad\\cs2.exe","targetTier":"Quiet"}]}' @{ 'X-Undervolty-UI' = '1' }
            if ($rSmartBadExe.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/smart path-injection expected HTTP 400, got $($rSmartBadExe.StatusCode)"
            }
            $rSmartBadTier = & $invokeTest 'POST' '/api/gpu/smart' '{"action":"saveConfig","appRules":[{"exeName":"cs2.exe","targetTier":"BogusTier"}]}' @{ 'X-Undervolty-UI' = '1' }
            if ($rSmartBadTier.StatusCode -ne 400) {
                throw "SelfTest POST /api/gpu/smart invalid targetTier expected HTTP 400, got $($rSmartBadTier.StatusCode)"
            }
            $rSmartSave = & $invokeTest 'POST' '/api/gpu/smart' '{"action":"saveConfig","quietProfileId":"mock-rtx5080-quiet","sweetSpotProfileId":"mock-rtx5080-sweet","maxFpsProfileId":"mock-rtx5080-max","appRules":[{"exeName":"cs2.exe","targetTier":"Quiet"}]}' @{ 'X-Undervolty-UI' = '1' }
            if ($rSmartSave.StatusCode -ne 200) {
                throw "SelfTest POST /api/gpu/smart valid saveConfig expected HTTP 200, got $($rSmartSave.StatusCode) body=$($rSmartSave.Body)"
            }
            $rSmartVerify = & $invokeTest 'GET' '/api/gpu/status'
            $smartVerifyBody = [string]$rSmartVerify.Body
            if ($rSmartVerify.StatusCode -ne 200 -or $smartVerifyBody -notmatch '"smartSwitcher":\{' -or $smartVerifyBody -notmatch '"appRules":\[\{"exeName":"cs2\.exe","targetTier":"Quiet"\}\]' -or $smartVerifyBody -match '(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|/(?!/))') {
                throw "SelfTest GET /api/gpu/status missing smartSwitcher rules or leaked path: body=$smartVerifyBody"
            }
        }
        finally {
            Clear-BootAutoApplyStatusCache
            $cfg.Paths.StateDir = $origStateDir
            $cfg.Paths.StateFile = $origStateFile
            $cfg.Paths.ReportsDir = $origReportsDir
            $cfg.Paths.ProfilesDir = $origProfilesDir
            Remove-Item -Path $tmpStopDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        Write-Host "[PASS] Web Control Center SelfTest passed on $prefix (GET /, GET /?view=bios, CSP/XFO, /api/status + siliconIntelligence + advisor, /api/predict 200/400 + multi-BCLK sweet-spot, /api/events, /api/telemetry, /api/doctor [score=$($jDoc.score)], DNS-rebinding/CSRF 403 guards, POST /api/launch allowlist + IgnoreSiliconHistory, POST /api/safety-dial, POST /api/stop sentinel)." -ForegroundColor Green
        exit 0
    }
    finally {
        $httpClient.Dispose()
        if ($listener.IsListening) { $listener.Stop() }
        $listener.Close()
    }
}

$localUrl = "http://localhost:$Port/"
$lanIp = $script:CachedLanIp

# If a dashboard instance is already listening on $Port, simply display URLs and open browser cleanly
if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 250) {
    Write-Host ""
    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host "  UNDERVOLTY LIVE WEB DASHBOARD (ALREADY RUNNING)" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host "  This PC  : $localUrl" -ForegroundColor Green
    if (-not [string]::IsNullOrWhiteSpace($lanIp)) {
        Write-Host "  Same LAN : http://${lanIp}:$Port/  (Open on phone/laptop on same network)" -ForegroundColor Yellow
    }
    Write-Host "=================================================================" -ForegroundColor Cyan
    if (-not $NoBrowser) {
        try { Start-Process $localUrl } catch {}
    }
    exit 0
}

# Pre-warm immutable hardware & boot-profile caches before accepting traffic so the very first /api/status poll is instant (<100ms)
try {
    $warmHw = Get-LiveProcessorIdentity
    [void](Get-CachedOsLastBootUtc)
    [void](Get-CachedMotherboardInfo)
    [void](Get-CachedRamAdvisory)
    [void](Get-CachedBootAutoApplyStatus -LiveIdentity $warmHw)
    [void](Get-CachedVcacheParkingStatus)
} catch {}

$listener = $null
if (-not $NoLan) {
    try {
        $lanListener = [System.Net.HttpListener]::new()
        $lanListener.Prefixes.Add("http://+:$Port/")
        $lanListener.Start()
        $listener = $lanListener
        $script:LanBound = $true
    }
    catch {
        try { $lanListener.Close() } catch {}
        $script:LanBound = $false
    }
}

if ($null -eq $listener) {
    $loopUrl = "http://127.0.0.1:$Port/"
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add($loopUrl)
    try {
        $listener.Start()
    }
    catch {
        throw "Failed to bind Web Dashboard to $loopUrl ($($_.Exception.Message)). Is another app using port $Port? Try -Port 8485."
    }
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host "  UNDERVOLTY LIVE WEB CONTROL CENTER" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host "  This PC  : $localUrl" -ForegroundColor Green
if ($script:LanBound -and -not [string]::IsNullOrWhiteSpace($lanIp)) {
    $lanFullUrl = "http://${lanIp}:$Port"
    Write-Host "  Same LAN : $lanFullUrl  (Access from phone/laptop on same network)" -ForegroundColor Yellow
    if (-not $NoBrowser) {
        Write-Host "  Scan with your phone camera (same Wi-Fi):" -ForegroundColor White
        Write-Host ""
        try { Write-TerminalQrCode -Text $lanFullUrl -Indent '    ' } catch {}
        Write-Host ""
    }
}
else {
    Write-Host "  Same LAN : Local-only right now (LAN access auto-enables on first elevated run)" -ForegroundColor Gray
}
Write-Host "  Stop     : Press Ctrl+C in this window to shut down cleanly" -ForegroundColor Gray
Write-Host "=================================================================" -ForegroundColor Cyan

if (-not $NoBrowser) {
    try { Start-Process $localUrl } catch {}
}

try {
    $pendingTask = $listener.GetContextAsync()
    while ($listener.IsListening) {
        if ($pendingTask.Wait(250)) {
            $ctx = $pendingTask.Result
            Invoke-HandleRequest -Context $ctx
            $pendingTask = $listener.GetContextAsync()
        }
    }
}
finally {
    if ($listener.IsListening) { $listener.Stop() }
    $listener.Close()
    Write-Host "`nWeb Control Center stopped cleanly." -ForegroundColor Yellow
}

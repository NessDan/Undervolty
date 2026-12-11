#Requires -Version 7.0
<#
.SYNOPSIS
    Zero-dependency local Web Control Center for Undervolty (AM5 Ryzen Per-Core Tuning).
.DESCRIPTION
    Starts a loopback-only (http://127.0.0.1:<Port>/) System.Net.HttpListener web server serving:
      - GET  /              : Sleek dark AM5 Ryzen Control Center SPA (live telemetry, per-core CO, Doctor, Launch/Stop)
      - GET  /api/status    : Live state.json + hardware/X3D/CCD/progress/ETA + active run detection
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
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\QrCode.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')

$cfg = Get-UndervoltConfig
if (-not [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
    $cfg.Paths.StateDir                 = Join-Path $RuntimeRootOverride 'state'
    $cfg.Paths.StateFile                = Join-Path $RuntimeRootOverride 'state\state.json'
    $cfg.Paths.TelemetryConsentFile     = Join-Path $RuntimeRootOverride 'state\telemetry_consent.json'
    $cfg.Paths.LogsDir                  = Join-Path $RuntimeRootOverride 'logs'
    $cfg.Paths.EventsLog                = Join-Path $RuntimeRootOverride 'logs\events.jsonl'
    $cfg.Paths.TelemetryCsv             = Join-Path $RuntimeRootOverride 'logs\telemetry.csv'
    $cfg.Paths.TelemetryLastPayloadFile = Join-Path $RuntimeRootOverride 'logs\telemetry_last_payload.json'
    $cfg.Paths.ReportsDir               = Join-Path $RuntimeRootOverride 'reports'
}

$script:DoctorCache = $null
$script:DoctorCacheUtc = [DateTime]::MinValue
$script:RamAdvisoryCache = $null
$script:RamAdvisoryCacheUtc = [DateTime]::MinValue
$script:AllowedProfiles = @('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')

function Get-CachedRamAdvisory {
    $ageSec = ([DateTime]::UtcNow - $script:RamAdvisoryCacheUtc).TotalSeconds
    if ($null -ne $script:RamAdvisoryCache -and $ageSec -lt 60) {
        return $script:RamAdvisoryCache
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
        try { return $sr.ReadToEnd() }
        finally { $sr.Dispose() }
    }
    finally {
        $fs.Dispose()
    }
}

function Get-ActiveOrchestratorProcesses {
    return @(Get-LiveOrchestratorWmiProcesses -Config $cfg)
}

function Get-StatusApiPayload {
    $statePath = $cfg.Paths.StateFile
    $dashPath = Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
    $mdPath = Join-Path $cfg.Paths.ReportsDir 'FINAL_REPORT.md'
    $applyPath = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
    $activeProcs = @(Get-ActiveOrchestratorProcesses)
    $activeInfo = Get-ActiveRunInfo -Config $cfg
    $isRunActive = ($activeProcs.Count -gt 0 -or [bool]$activeInfo.IsActive)
    $activePidsList = if ($activeProcs.Count -gt 0) {
        @($activeProcs | ForEach-Object { [int]$_.ProcessId })
    } else {
        @($activeInfo.Pids)
    }

    $bootTask = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
    if ($null -eq $bootTask) {
        $bootTask = Get-ScheduledTask -TaskName 'UndervoltFinder-ApplyBootProfile' -ErrorAction SilentlyContinue
    }
    $bootMetaObj = $null
    $bootMetaInstalled = $false
    $bootMetaFile = Join-Path $cfg.Paths.StateDir 'boot_auto_apply.json'
    if (Test-Path -Path $bootMetaFile) {
        try {
            $bmRaw = Read-TextShared -Path $bootMetaFile
            if (-not [string]::IsNullOrWhiteSpace($bmRaw)) {
                $bootMetaObj = $bmRaw | ConvertFrom-Json
                $bootMetaInstalled = [bool](Get-Prop $bootMetaObj 'installed' $false)
            }
        } catch {}
    }
    $bootAutoEnabled = ($null -ne $bootTask -or $bootMetaInstalled)
    $runHistoryList = @(Get-CompletedRunHistory -Config $cfg)

    $lanUrlVal = if ($script:LanBound -and -not [string]::IsNullOrWhiteSpace($script:CachedLanIp)) {
        "http://$($script:CachedLanIp):$($script:ListenPort)"
    } else { '' }
    $consent = Get-TelemetryConsent -Config $cfg

    if (-not (Test-Path -Path $statePath)) {
        $initStatus = if ($isRunActive) { 'RUNNING' } else { 'IDLE' }
        $initProf   = if ($isRunActive -and $activeInfo.ProfileName) { $activeInfo.ProfileName } else { '' }
        $initStage  = if ($isRunActive -and $activeInfo.Stage) { $activeInfo.Stage } else { 'Ready to start' }
        return [ordered]@{
            ok                    = $true
            hasState              = $false
            status                = $initStatus
            currentPhase          = if ($isRunActive) { 'Initializing' } else { 'Idle' }
            profileName           = $initProf
            upgradedFromProfile   = ''
            upgradableTargets     = @()
            completedSourceProfile = ''
            lanBound              = [bool]$script:LanBound
            lanUrl                = $lanUrlVal
            activeProcessRunning  = $isRunActive
            activePids            = $activePidsList
            staticReportAvailable = (Test-Path -Path $dashPath)
            finalReportAvailable  = (Test-Path -Path $mdPath)
            applyScriptAvailable  = (Test-Path -Path $applyPath)
            bootAutoApplyEnabled  = $bootAutoEnabled
            bootAutoApplyMeta     = $bootMetaObj
            runHistory            = $runHistoryList
            telemetryConsent      = [ordered]@{ hasDecision = $consent.HasDecision; optedIn = $consent.OptedIn; decidedUtc = $consent.DecidedUtc }
            siliconLottery        = $null
            canSubmitTelemetry    = $false
            publicStatsUrl        = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
            ramAdvisory           = Get-CachedRamAdvisory
            biosGuide             = $null
            biosCheatSheetText    = ''
            biosCheatSheetQrUrl   = ''
            biosCheatSheetQrSvg   = ''
            timestampUtc          = [DateTime]::UtcNow.ToString('O')
            progress              = [ordered]@{
                phaseIndex            = 0
                totalPhases           = 8
                percentComplete       = 0
                estimatedRemainingMin = $null
                etaText               = if ($isRunActive) { 'Starting...' } else { 'Ready' }
                activeStageLabel      = $initStage
            }
            hardware              = $null
            cores                 = @()
            pboEnvelope           = $null
            soak                  = $null
            baseline              = $null
            finalBench            = $null
            crashHistory          = @()
            abortReason           = ''
        }
    }

    $rawJson = Read-TextShared -Path $statePath
    $state = $rawJson | ConvertFrom-Json -AsHashtable
    $hw = Get-Prop $state 'hardware' $null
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
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $cfg.Safety 'coMax' 5))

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
        $finalCo = if ($null -ne $finalRec) { [int]$finalRec }
                   elseif ($null -ne $combLim) { [Math]::Min($coMax, [int]$combLim + $buf) }
                   elseif ($null -ne $deepLim) { [Math]::Min($coMax, [int]$deepLim + $buf) }
                   elseif ($null -ne $roughLim) { [int]$roughLim }
                   else { 0 }

        $coreList.Add([ordered]@{
            logicalCore       = $i
            ccd               = $ccdNum
            ccdLabel          = $ccdLabel
            physicalSlot      = [int](Get-Prop $cs 'physicalSlot' $i)
            cppcPerfRank      = [int](Get-Prop $cs 'cppcPerfRank' 0)
            roughLimit        = $roughLim
            perfKnee          = Get-Prop $cs 'perfKnee' $null
            deepIsolatedLimit = $deepLim
            combinedLimit     = $combLim
            finalCo           = $finalCo
            biosSign          = if ($finalCo -le 0) { 'Negative' } else { 'Positive' }
            biosMagnitude     = [Math]::Abs($finalCo)
            hardCrashes       = [int](Get-Prop $cs 'hardCrashes' 0)
            softErrors        = [int](Get-Prop $cs 'softErrors' 0)
        })
    }

    $prog = Get-RunProgressSummary -State $state
    $mbVendor = [string](Get-Prop $hw 'mbVendor' '')
    $mbName = [string](Get-Prop $hw 'mbName' 'AM5 Motherboard')
    $biosGuide = Get-VendorBiosGuide -MbVendor $mbVendor -MbName $mbName

    $crashesAll = @(Get-Prop $state 'crashHistory' @())
    $recentCrashes = if ($crashesAll.Count -gt 20) { @($crashesAll[($crashesAll.Count - 20)..($crashesAll.Count - 1)]) } else { $crashesAll }

    $upgTargets = [System.Collections.Generic.List[string]]::new()
    $upgSrcProf = ''
    foreach ($candProf in @('Standard', 'Overnight', 'FullWeek')) {
        $uc = Test-CanUpgradeStateToProfile -State $state -TargetProfile $candProf
        if ($uc.CanUpgrade) {
            $upgTargets.Add($candProf)
            if ([string]::IsNullOrWhiteSpace($upgSrcProf)) { $upgSrcProf = $uc.SourceProfile }
        }
    }
    $stCodeNow = [string](Get-Prop $state 'status' 'RUNNING')
    $canSubmitTelem = ($stCodeNow -eq 'COMPLETED' -and (-not [bool](Get-Prop $state 'simulated' $false)))
    $pboNow = Get-Prop $state 'pboEnvelope' $null
    $cheatText = ''
    $cheatQrUrl = ''
    $cheatQrSvg = ''
    if ($coreList.Count -gt 0) {
        try {
            $coArr = [int[]]@($coreList | ForEach-Object { [int]$_['finalCo'] })
            $cheatText = Get-BiosCheatSheetQrPayload -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pboNow 'ppt' $null) -ThermalCapC ([int]$effMaxTemp)
            $cheatQrUrl = Get-BiosCheatSheetQrUrl -Vendor $biosGuide.Vendor -CoreOffsets $coArr -PboPpt (Get-Prop $pboNow 'ppt' $null) -ThermalCapC ([int]$effMaxTemp)
            $cheatQrSvg = Get-QrCodeSvg -Text $cheatQrUrl -QuietZone 2
        } catch {}
    }

    return [ordered]@{
        ok                     = $true
        hasState               = $true
        status                 = $stCodeNow
        currentPhase           = [string](Get-Prop $state 'currentPhase' '')
        profileName            = [string](Get-Prop $state 'profileName' '')
        upgradedFromProfile    = [string](Get-Prop $state 'upgradedFromProfile' '')
        upgradableTargets      = $upgTargets.ToArray()
        completedSourceProfile = $upgSrcProf
        startedUtc             = [string](Get-Prop $state 'startedUtc' '')
        updatedUtc             = [string](Get-Prop $state 'updatedUtc' '')
        abortReason            = [string](Get-Prop $state 'abortReason' '')
        safetyBufferCo         = $buf
        lanBound               = [bool]$script:LanBound
        lanUrl                 = $lanUrlVal
        activeProcessRunning   = $isRunActive
        activePids             = $activePidsList
        staticReportAvailable  = (Test-Path -Path $dashPath)
        finalReportAvailable   = (Test-Path -Path $mdPath)
        applyScriptAvailable   = (Test-Path -Path $applyPath)
        bootAutoApplyEnabled   = $bootAutoEnabled
        bootAutoApplyMeta      = $bootMetaObj
        runHistory             = $runHistoryList
        telemetryConsent       = [ordered]@{ hasDecision = $consent.HasDecision; optedIn = $consent.OptedIn; decidedUtc = $consent.DecidedUtc }
        siliconLottery         = Get-Prop $state 'siliconLottery' $null
        canSubmitTelemetry     = $canSubmitTelem
        publicStatsUrl         = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
        ramAdvisory            = Get-CachedRamAdvisory
        biosGuide              = [ordered]@{
            vendor             = $biosGuide.Vendor
            entryKey           = $biosGuide.EntryKey
            pboPath            = $biosGuide.PboPath
            curveOptimizerPath = $biosGuide.CurveOptimizerPath
            menuNote           = $biosGuide.MenuNote
            saveKey            = $biosGuide.SaveKey
        }
        biosCheatSheetText     = $cheatText
        biosCheatSheetQrUrl    = $cheatQrUrl
        biosCheatSheetQrSvg    = $cheatQrSvg
        timestampUtc           = [DateTime]::UtcNow.ToString('O')
        progress              = [ordered]@{
            phaseIndex            = $prog.PhaseIndex
            totalPhases           = $prog.TotalPhases
            percentComplete       = $prog.PercentComplete
            estimatedRemainingMin = $prog.EstimatedRemainingMin
            etaText               = $prog.EtaText
            activeStageLabel      = $prog.ActiveStageLabel
        }
        hardware              = [ordered]@{
            cpuName           = $cpuName
            codeName          = [string](Get-Prop $hw 'codeName' '')
            archGeneration    = $archGen
            isX3d             = $isX3d
            ccds              = $ccds
            physicalCores     = $physCores
            logicalThreads    = [int](Get-Prop $hw 'logicalThreads' ($physCores * 2))
            mbVendor          = $mbVendor
            mbName            = $mbName
            biosVersion       = [string](Get-Prop $hw 'biosVersion' '')
            agesaVersion      = [string](Get-Prop $hw 'agesaVersion' '')
            effectiveMaxTempC = $effMaxTemp
            biosGuideVendor   = $biosGuide.Vendor
            biosGuidePath     = $biosGuide.PboPath
        }
        cores                 = $coreList.ToArray()
        pboEnvelope           = Get-Prop $state 'pboEnvelope' $null
        soak                  = Get-Prop $state 'soak' $null
        baseline              = Get-Prop $state 'baseline' $null
        finalBench            = Get-Prop $state 'finalBench' $null
        crashHistory          = $recentCrashes
    }
}

function Get-EventsApiPayload {
    $path = $cfg.Paths.EventsLog
    if (-not (Test-Path -Path $path)) {
        return [ordered]@{ ok = $true; count = 0; events = @() }
    }
    $text = Read-TextShared -Path $path
    if ([string]::IsNullOrWhiteSpace($text)) {
        return [ordered]@{ ok = $true; count = 0; events = @() }
    }
    $lines = @($text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $tail = if ($lines.Count -gt 80) { @($lines[($lines.Count - 80)..($lines.Count - 1)]) } else { $lines }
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
    $text = Read-TextShared -Path $path
    if ([string]::IsNullOrWhiteSpace($text)) {
        return [ordered]@{ ok = $true; count = 0; rows = @() }
    }
    $lines = @($text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -le 1) {
        return [ordered]@{ ok = $true; count = 0; rows = @() }
    }
    $header = $lines[0]
    $dataLines = @($lines[1..($lines.Count - 1)])
    if ($dataLines.Count -gt 120) {
        $dataLines = @($dataLines[($dataLines.Count - 120)..($dataLines.Count - 1)])
    }
    $csvSubset = (@($header) + $dataLines) -join "`n"
    $rows = @($csvSubset | ConvertFrom-Csv)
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

    $active = @(Get-ActiveOrchestratorProcesses)
    if ($active.Count -gt 0) {
        return @{
            StatusCode = 409
            Payload    = [ordered]@{
                ok    = $false
                error = "An Undervolty run is already active (PID: $(($active | ForEach-Object { $_.ProcessId }) -join ', '))."
            }
        }
    }

    $pwshPath = (Get-Command pwsh).Source
    $orchScript = Join-Path $PSScriptRoot 'Start-OverclockFinder.ps1'
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('-NoProfile')
    $argsList.Add('-ExecutionPolicy')
    $argsList.Add('Bypass')
    $argsList.Add('-NoExit')
    $argsList.Add('-File')
    $argsList.Add("`"$orchScript`"")
    $argsList.Add('-Profile')
    $argsList.Add($profile)
    $argsList.Add('-SkipBootGrace')
    if ($fresh) { $argsList.Add('-Fresh') }
    elseif ($upgradeFromPrev) { $argsList.Add('-UpgradeFromPrevious') }
    if ($includeCb) { $argsList.Add('-IncludeCinebench') }
    if ($startFromCo -and (-not $upgradeFromPrev)) { $argsList.Add('-StartFromCurrentCo') }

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
                ok      = $true
                profile = $profile
                fresh   = $fresh
                message = "Launched elevated $profile run! Approve the Windows UAC prompt if shown."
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
                message       = "Graceful stop signal written to state\stop.requested for active run$pidSuffix. Watchdog will halt the current workload, reset SMU CO to 0, pause safely, and disable auto-resume within a few seconds."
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
            message       = 'Stop signal written (state\stop.requested). No active local run detected; if a background SYSTEM run is active it will pause safely.'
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
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok             = $true
                siliconLottery = $res.SiliconLottery
                message        = "Silicon Lottery Rank unlocked: $($res.SiliconLottery['tier']) — Top $($res.SiliconLottery['topPercent'])%!"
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
    if ($action -eq 'install' -and (-not (Test-Path -Path $applyPath))) {
        return @{ StatusCode = 400; Payload = [ordered]@{ ok = $false; error = 'No completed reports\Apply-FinalOverclock.ps1 script found yet. Finish a tuning run first.' } }
    }

    $bootScript = Join-Path $PSScriptRoot 'Install-BootOverclock.ps1'
    if (-not (Test-Path -Path $bootScript)) {
        return @{ StatusCode = 500; Payload = [ordered]@{ ok = $false; error = 'Install-BootOverclock.ps1 not found.' } }
    }

    $pwshPath = (Get-Command pwsh).Source
    $flag = if ($action -eq 'install') { '-Install' } else { '-Uninstall' }
    try {
        Start-Process -FilePath $pwshPath -Verb RunAs -Wait -WindowStyle Hidden `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$bootScript`" $flag" | Out-Null
        $tNow = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
        $enabled = ($null -ne $tNow)
        $msg = if ($action -eq 'install') {
            if ($enabled) { 'Boot Auto-Apply ENABLED! Your verified per-core CO & thermal cap will apply silently on every Windows startup (3-min anti-bootloop guard armed).' }
            else { 'Elevated setup exited without registering Undervolty-ApplyBootProfile (UAC may have been cancelled).' }
        } else {
            if (-not $enabled) { 'Boot Auto-Apply DISABLED & removed cleanly.' }
            else { 'Task still present (UAC may have been cancelled).' }
        }
        return @{
            StatusCode = 200
            Payload    = [ordered]@{
                ok                   = ($action -eq 'install' -and $enabled) -or ($action -eq 'uninstall' -and (-not $enabled))
                bootAutoApplyEnabled = $enabled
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

$script:SpaHtml = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Undervolty — AMD Ryzen AM5 Control Center</title>
<style>
  :root {
    --bg: #080c14; --surface: #111827; --surface2: #172033; --border: #24324a;
    --text: #e6edf7; --muted: #8ea4c2; --accent: #38bdf8; --accent2: #818cf8;
    --green: #34d399; --amber: #fbbf24; --red: #f87171; --purple: #a78bfa;
  }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: 'Segoe UI', system-ui, -apple-system, sans-serif; background: radial-gradient(circle at top right, #111c33 0%, var(--bg) 52%); color: var(--text); min-height: 100vh; }
  .shell { max-width: 1380px; margin: 0 auto; padding: 20px 24px 40px; }
  .topbar { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 14px; padding-bottom: 18px; border-bottom: 1px solid var(--border); margin-bottom: 20px; }
  .brand { display: flex; align-items: center; gap: 12px; }
  .logo { width: 38px; height: 38px; border-radius: 10px; background: linear-gradient(135deg, #f97316, #ef4444); display: grid; place-items: center; font-weight: 800; font-size: 16px; color: #fff; box-shadow: 0 0 22px rgba(249,115,22,.35); }
  h1 { margin: 0; font-size: 21px; letter-spacing: -.02em; }
  .subtitle { font-size: 12px; color: var(--muted); }
  .badges { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  .badge { display: inline-flex; align-items: center; gap: 6px; padding: 4px 11px; border-radius: 999px; font-size: 12px; font-weight: 600; background: var(--surface2); border: 1px solid var(--border); }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); }
  .badge.run { color: var(--accent); border-color: rgba(56,189,248,.45); }
  .badge.warn { color: var(--amber); border-color: rgba(251,191,36,.45); }
  .badge.err { color: var(--red); border-color: rgba(248,113,113,.5); }
  .badge.x3d { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.45); }
  .badge.vcache { color: var(--purple); background: rgba(167,139,250,.14); border-color: rgba(167,139,250,.4); font-size: 11px; padding: 2px 7px; }
  .pulse { width: 8px; height: 8px; border-radius: 50%; background: var(--green); box-shadow: 0 0 10px var(--green); }
  .btn { cursor: pointer; border: 1px solid var(--border); background: var(--surface2); color: var(--text); border-radius: 8px; padding: 8px 14px; font-size: 13px; font-weight: 600; transition: all .15s; text-decoration: none; display: inline-flex; align-items: center; gap: 6px; }
  .btn:hover { border-color: var(--accent); background: #1e2c44; }
  .btn.primary { background: linear-gradient(135deg, #0ea5e9, #6366f1); border-color: transparent; color: #fff; }
  .btn.primary:hover { filter: brightness(1.1); }
  .btn.danger { background: rgba(248,113,113,.15); border-color: rgba(248,113,113,.45); color: #fecaca; }
  .btn.danger:hover { background: rgba(248,113,113,.25); }
  .btn:disabled { opacity: .45; cursor: not-allowed; }
  .card { background: var(--surface); border: 1px solid var(--border); border-radius: 14px; padding: 16px 18px; }
  .card h2 { margin: 0 0 12px; font-size: 15px; font-weight: 700; display: flex; justify-content: space-between; align-items: center; gap: 8px; }
  .progress-box { margin-bottom: 18px; }
  .progress-row { display: flex; justify-content: space-between; font-size: 13px; color: var(--muted); margin-bottom: 8px; flex-wrap: wrap; gap: 6px; }
  .bar-bg { height: 9px; background: #1c263a; border-radius: 999px; overflow: hidden; }
  .bar-fill { height: 100%; width: 0%; background: linear-gradient(90deg, var(--accent), var(--green)); border-radius: 999px; transition: width .4s ease; }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 14px; margin-bottom: 18px; }
  .kpi-lbl { font-size: 11px; text-transform: uppercase; letter-spacing: .07em; color: var(--muted); }
  .kpi-val { font-size: 23px; font-weight: 700; margin-top: 4px; }
  .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 2px; }
  .grid-2 { display: grid; grid-template-columns: 1.25fr 1fr; gap: 16px; margin-bottom: 18px; }
  .grid-equal { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; margin-bottom: 18px; }
  @media (max-width: 980px) { .grid-2, .grid-equal { grid-template-columns: 1fr; } }
  .profiles { display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px; margin-bottom: 14px; }
  @media (max-width: 720px) { .profiles { grid-template-columns: repeat(2, 1fr); } }
  .prof-opt { cursor: pointer; background: var(--surface2); border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; transition: all .15s; }
  .prof-opt:hover { border-color: var(--accent); }
  .prof-opt.active { border-color: var(--accent); background: rgba(56,189,248,.13); box-shadow: inset 0 0 0 1px rgba(56,189,248,.35); }
  .prof-name { font-weight: 700; font-size: 14px; }
  .prof-time { font-size: 12px; color: var(--accent); margin-top: 2px; }
  .prof-desc { font-size: 11px; color: var(--muted); margin-top: 3px; }
  .toggles { display: flex; flex-wrap: wrap; gap: 16px; align-items: center; margin-bottom: 14px; font-size: 13px; color: #cbd5e1; }
  .toggles label { display: inline-flex; align-items: center; gap: 6px; cursor: pointer; }
  .actions { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
  .toast { margin-top: 10px; font-size: 13px; padding: 9px 12px; border-radius: 8px; display: none; }
  .toast.ok { display: block; background: rgba(52,211,153,.13); border: 1px solid rgba(52,211,153,.4); color: #a7f3d0; }
  .toast.err { display: block; background: rgba(248,113,113,.13); border: 1px solid rgba(248,113,113,.45); color: #fecaca; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 8px 9px; text-align: left; border-bottom: 1px solid var(--border); }
  th { font-size: 11px; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); }
  tr:hover td { background: rgba(56,189,248,.05); }
  .num { text-align: right; font-variant-numeric: tabular-nums; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
  .co-pill { display: inline-block; padding: 2px 8px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.15); color: var(--green); }
  .doctor-item { display: flex; gap: 10px; padding: 8px 0; border-bottom: 1px solid rgba(36,50,74,.65); font-size: 13px; }
  .doctor-item:last-child { border-bottom: none; }
  .st-tag { min-width: 48px; text-align: center; height: 22px; line-height: 20px; border-radius: 6px; font-size: 11px; font-weight: 700; border: 1px solid transparent; }
  .st-PASS { color: var(--green); background: rgba(52,211,153,.12); border-color: rgba(52,211,153,.35); }
  .st-WARN { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.35); }
  .st-FAIL { color: var(--red); background: rgba(248,113,113,.12); border-color: rgba(248,113,113,.4); }
  .st-INFO { color: var(--accent); background: rgba(56,189,248,.12); border-color: rgba(56,189,248,.35); }
  .fix-line { color: var(--amber); font-size: 12px; margin-top: 2px; }
  .event-log { max-height: 310px; overflow-y: auto; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; font-family: Consolas, monospace; font-size: 12px; line-height: 1.55; }
  .ev-SUCCESS { color: var(--green); }
  .ev-WARN { color: var(--amber); }
  .ev-ERROR { color: var(--red); }
  .ev-INFO { color: #cbd5e1; }
  svg { width: 100%; height: auto; display: block; }
  .alert-abort { background: rgba(248,113,113,.13); border: 1px solid rgba(248,113,113,.45); color: #fecaca; border-radius: 12px; padding: 13px 16px; margin-bottom: 16px; display: none; }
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
  .json-preview { display: none; margin-top: 12px; max-height: 260px; overflow: auto; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; font-family: Consolas, monospace; font-size: 11px; color: #93c5fd; white-space: pre; }
  .next-card { background: linear-gradient(135deg, rgba(52,211,153,.11), rgba(56,189,248,.10)); border: 1px solid rgba(52,211,153,.45); margin-bottom: 18px; display: none; }
  .next-grid { display: grid; grid-template-columns: 1fr 1.35fr; gap: 16px; }
  @media (max-width: 960px) { .next-grid { grid-template-columns: 1fr; } }
  .path-box { background: rgba(11,17,30,.85); border: 1px solid var(--border); border-radius: 12px; padding: 14px 16px; }
  .path-box h3 { margin: 0 0 6px; font-size: 14px; color: #f8fafc; display: flex; justify-content: space-between; align-items: center; gap: 8px; flex-wrap: wrap; }
  .path-box ol { margin: 8px 0 0; padding-left: 18px; font-size: 12.5px; color: #cbd5e1; line-height: 1.55; }
  .path-box li { margin-bottom: 5px; }
  .bios-flex { display: flex; gap: 16px; align-items: flex-start; flex-wrap: wrap; }
  .bios-qr-box { width: 132px; flex-shrink: 0; text-align: center; background: #090e18; border: 1px solid var(--border); border-radius: 10px; padding: 8px; }
  .bios-qr-box svg { width: 112px; height: 112px; margin: 0 auto 6px; border-radius: 6px; }
  .bios-qr-cap { font-size: 10.5px; color: var(--muted); line-height: 1.3; }
  .co-chips { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
  .co-chip { font-family: Consolas, monospace; font-size: 11.5px; padding: 2px 7px; border-radius: 6px; background: rgba(52,211,153,.14); border: 1px solid rgba(52,211,153,.35); color: #a7f3d0; }
  .ram-strip { display: none; margin-bottom: 12px; padding: 9px 12px; border-radius: 9px; font-size: 12.5px; border: 1px solid var(--border); background: #0c1322; }
  .ram-strip.OK { border-color: rgba(52,211,153,.35); color: #a7f3d0; }
  .ram-strip.TIP { border-color: rgba(56,189,248,.4); color: #bae6fd; }
  .ram-strip.WARN { border-color: rgba(251,191,36,.45); color: #fde68a; background: rgba(251,191,36,.07); }
</style>
</head>
<body>
<div class="shell">
  <div class="topbar">
    <div class="brand">
      <div class="logo">AM5</div>
      <div>
        <h1>Undervolty &mdash; AM5 Control Center</h1>
        <div class="subtitle" id="hwLine">Local Loopback Web UI (127.0.0.1) &bull; Zero-AutoLogon SYSTEM Recovery</div>
      </div>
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

  <div class="alert-abort" id="abortBox"></div>

  <div class="card progress-box">
    <div class="progress-row">
      <span><strong id="phaseTitle">Waiting for telemetry...</strong></span>
      <span id="etaLabel">0% &bull; ETA: Ready</span>
    </div>
    <div class="bar-bg"><div class="bar-fill" id="progressFill"></div></div>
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
        <div class="toast" id="bootToast"></div>
      </div>
      <div class="path-box">
        <h3>
          <span id="biosPathTitle">Option B: Permanent UEFI BIOS Entry</span>
          <button class="btn" style="padding:4px 10px;font-size:11.5px;" onclick="copyBiosCheatSheet()">Copy BIOS Values</button>
        </h3>
        <div class="bios-flex">
          <div style="flex:1;min-width:240px;">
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

  <div class="card" style="margin-bottom:18px;">
    <h2>
      <span id="controlTitle">Launch &amp; Run Control</span>
      <span class="subtitle" id="controlSub">Loopback-only elevated launcher &bull; Zero AutoLogon needed</span>
    </h2>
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
        <div class="prof-desc">Enthusiast 42h soak + Cinebench</div>
      </div>
    </div>
    <div class="toggles" id="launchToggles">
      <label id="optUpgradeWrap" style="display:none;color:var(--green);font-weight:600;"><input type="checkbox" id="optUpgrade" checked onchange="syncUpgradeFresh('upgrade')" /> Build on completed <span id="upgSrcName">Express</span> tune (<code>-UpgradeFromPrevious</code>, skips Phases 0-3!)</label>
      <label><input type="checkbox" id="optFresh" onchange="syncUpgradeFresh('fresh')" /> Start Fresh (<code>-Fresh</code>, archives old state)</label>
      <label><input type="checkbox" id="optCb" /> Include Cinebench 2024 (<code>-IncludeCinebench</code>)</label>
      <label id="optRefineWrap"><input type="checkbox" id="optRefine" /> Refine from current BIOS CO (<code>-StartFromCurrentCo</code>)</label>
    </div>
    <div class="actions">
      <button class="btn primary" id="launchBtn" onclick="launchRun()">Launch Elevated Run (Standard)</button>
      <button class="btn danger" id="stopBtn" onclick="stopRun()">Stop Active Run</button>
      <span class="subtitle" id="runStateHint"></span>
    </div>
    <div class="toast" id="actionToast"></div>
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

  <div class="grid-equal">
    <div class="card">
      <h2><span>Live Temperature Sparkline (Tctl)</span><span class="subtitle" id="tempLatest">—</span></h2>
      <div id="tempChart"><div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples yet.</div></div>
    </div>
    <div class="card">
      <h2><span>Effective vs Reported Clock Sparkline</span><span class="subtitle" id="clkLatest">—</span></h2>
      <div id="clkChart"><div class="subtitle" style="padding:28px 0;text-align:center;">No telemetry samples yet.</div></div>
    </div>
  </div>

  <div class="card" style="margin-bottom:18px;overflow-x:auto;">
    <h2>
      <span>Per-Core Curve Optimizer Matrix</span>
      <span class="subtitle" id="biosPathHint"></span>
    </h2>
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

  <div class="card" id="historyCard" style="margin-bottom:18px;overflow-x:auto;display:none;">
    <h2>
      <span>Saved Local Tune History</span>
      <span class="subtitle">Archived permanently in <code>state\run_history.json</code> (never lost when starting fresh)</span>
    </h2>
    <table id="historyTable">
      <thead>
        <tr>
          <th>Completed (UTC)</th><th>Profile</th><th class="num">Soak</th>
          <th class="num">Avg CO</th><th>Per-Core CO Map</th>
          <th class="num">All-Core</th><th class="num">yC-250m</th><th class="num">Crashes / Err</th>
        </tr>
      </thead>
      <tbody></tbody>
    </table>
  </div>

  <div class="grid-2">
    <div class="card">
      <h2>
        <span>AM5 Pre-Flight System Doctor</span>
        <div>
          <span class="badge" id="doctorScoreBadge">Score: —</span>
          <button class="btn" style="padding:4px 10px;font-size:12px;" onclick="loadDoctor(true)">Re-Run Doctor</button>
        </div>
      </h2>
      <div id="doctorList"><div class="subtitle">Loading diagnostics...</div></div>
    </div>
    <div class="card">
      <h2><span>Live Event Feed (Last 80)</span><span class="subtitle" id="eventCount">0 events</span></h2>
      <div class="event-log" id="eventLog">Waiting for events...</div>
    </div>
  </div>
</div>

<script>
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
let effectiveMaxTempC = 92;
let latestBiosCheatSheet = '';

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
const fmtCo = v => (v === null || v === undefined) ? '—' : (v > 0 ? '+' + v : '' + v);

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

function showToast(msg, isOk) {
  const el = document.getElementById('actionToast');
  el.textContent = msg;
  el.className = 'toast ' + (isOk ? 'ok' : 'err');
}

function togglePolling() {
  pollingActive = !pollingActive;
  document.getElementById('pausePollBtn').textContent = pollingActive ? 'Pause Live Refresh' : 'Resume Live Refresh';
  if (pollingActive) refreshAll();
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
  const payload = {
    profile: selectedProfile,
    fresh: isFresh,
    upgradeFromPrevious: canUpg,
    includeCinebench: document.getElementById('optCb').checked,
    startFromCurrentCo: canUpg ? false : document.getElementById('optRefine').checked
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
  if (!confirm('Stop the currently running Undervolty session?')) return;
  try {
    const res = await fetch('/api/stop', {
      method: 'POST',
      headers: { 'X-Undervolty-UI': '1' }
    });
    const data = await res.json();
    showToast(data.message || data.error || 'Stop processed.', !!data.ok);
    setTimeout(refreshAll, 1200);
  } catch (err) {
    showToast('Stop failed: ' + err.message, false);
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

async function loadStatus() {
  const res = await fetch('/api/status');
  const d = await res.json();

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
  const nextDeeperProf = (st === 'COMPLETED') ? getNextDeeperProfile(activeProf) : '';

  if (isRunningNow && activeProf) {
    userPickedProfile = false;
    selectProfile(activeProf, true);
  } else if (!userPickedProfile) {
    if (st === 'COMPLETED') {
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
    el.classList.toggle('is-done', !isRunningNow && st === 'COMPLETED' && pName === activeProf);
    el.classList.toggle('is-next', !isRunningNow && st === 'COMPLETED' && !!nextDeeperProf && pName === nextDeeperProf);
    el.classList.toggle('dimmed', (isRunningNow && !isThisLive) || (!isLocalHost && !isThisLive && pName !== selectedProfile));
  });

  const ctrlTitle = document.getElementById('controlTitle');
  const ctrlSub = document.getElementById('controlSub');
  const togglesEl = document.getElementById('launchToggles');
  const lb = document.getElementById('launchBtn');
  if (isRunningNow) {
    ctrlTitle.textContent = 'Active Run Control';
    ctrlSub.textContent = 'Currently running: ' + (activeProf || 'Active Profile') + ' • Stop gracefully anytime (resets CO=0)';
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
  if (sl && sl.percentile !== undefined) {
    const pctNum = Math.max(1, Math.min(99, Number(sl.percentile) || 50));
    const topPct = sl.topPercent ?? Math.max(1, 100 - pctNum);
    const top10Co = sl.cohortTop10Co ?? sl.cohortP10Co ?? '—';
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
    slBtn.style.display = (isLocalHost && d.canSubmitTelemetry) ? 'inline-flex' : 'none';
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
    ? ('Active process running' + ((d.activePids && d.activePids.length) ? (' (PID ' + d.activePids.join(', ') + ')') : ''))
    : 'No orchestrator process currently running';

  const abortEl = document.getElementById('abortBox');
  if (d.abortReason) {
    abortEl.style.display = 'block';
    abortEl.innerHTML = `<strong>RUN ABORTED:</strong> ${esc(d.abortReason)}`;
  } else {
    abortEl.style.display = 'none';
  }

  const prog = d.progress || {};
  document.getElementById('phaseTitle').textContent = (prog.activeStageLabel || d.currentPhase || 'Idle');
  document.getElementById('etaLabel').textContent = `${prog.percentComplete ?? 0}% • ETA: ${prog.etaText || 'Ready'}`;
  document.getElementById('progressFill').style.width = `${Math.max(0, Math.min(100, prog.percentComplete || 0))}%`;

  const hw = d.hardware;
  if (hw) {
    effectiveMaxTempC = hw.effectiveMaxTempC || 92;
    document.getElementById('hwLine').textContent = `${hw.cpuName} (${hw.archGeneration || hw.codeName || 'AM5'}, ${hw.physicalCores}C/${hw.logicalThreads}T, ${hw.ccds} CCD) • ${hw.mbName} (BIOS ${hw.biosVersion})`;
    const x3dEl = document.getElementById('x3dBadge');
    x3dEl.style.display = 'inline-flex';
    x3dEl.className = hw.isX3d ? 'badge x3d' : 'badge';
    x3dEl.textContent = hw.isX3d ? `X3D Auto Cap: ${hw.effectiveMaxTempC}°C` : `Thermal Cap: ${hw.effectiveMaxTempC}°C`;
    document.getElementById('biosPathHint').textContent = `${hw.biosGuideVendor} BIOS: ${hw.biosGuidePath}`;
  }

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

  // Render prominent "Run Complete — Next Steps" Hero Card when status === COMPLETED
  const nextCard = document.getElementById('nextStepsCard');
  const cores = d.cores || [];
  if (nextCard && st === 'COMPLETED' && cores.length > 0) {
    nextCard.style.display = 'block';
    document.getElementById('nextStepsProfileBadge').textContent = (d.profileName || 'Completed') + ' Verified (+' + (d.safetyBufferCo ?? 1) + ' buf)';
    const bootBadge = document.getElementById('bootAutoBadge');
    const bootInst = document.getElementById('bootInstallBtn');
    const bootUninst = document.getElementById('bootUninstallBtn');
    bootBadge.className = 'badge ' + (d.bootAutoApplyEnabled ? 'ok' : '');
    bootBadge.textContent = d.bootAutoApplyEnabled ? 'ACTIVE ON EVERY BOOT' : 'Not Installed';
    if (!isLocalHost) {
      bootInst.style.display = 'none';
      bootUninst.style.display = 'none';
    } else {
      bootInst.style.display = d.bootAutoApplyEnabled ? 'none' : 'inline-flex';
      bootUninst.style.display = d.bootAutoApplyEnabled ? 'inline-flex' : 'none';
    }

    const bg = d.biosGuide || {};
    const pbo = d.pboEnvelope || {};
    const vName = bg.vendor || hw?.biosGuideVendor || 'AM5';
    document.getElementById('biosPathTitle').textContent = `Option B: Permanent ${vName} UEFI BIOS Entry`;
    document.getElementById('biosMenuNote').textContent = bg.menuNote || '';
    const pboTxtLine = pbo.ppt
      ? `Set <strong>PBO Limits</strong> = <code>Manual</code> (PPT <code>${pbo.ppt}W</code>, TDC <code>${pbo.tdc}A</code>, EDC <code>${pbo.edc}A</code>)`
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
  const avgCo = cores.length ? (cores.reduce((a,c)=>a+c.finalCo, 0) / cores.length).toFixed(1) : '—';
  const soakHrs = ((d.soak?.cleanSecondsElapsed || 0) / 3600).toFixed(2);
  const pboTxt = d.pboEnvelope ? `${d.pboEnvelope.ppt || 'BIOS'}W / ${d.pboEnvelope.fmaxMhz || 'Auto'}MHz` : 'Pending';
  const acFin = d.finalBench?.allCoreBench?.totalScoreOpsPerSec || d.baseline?.allCoreBench?.totalScoreOpsPerSec || 0;
  const kpis = [
    { l: 'Average Final CO', v: avgCo, s: cores.length ? `Range: ${Math.min(...cores.map(c=>c.finalCo))} to ${Math.max(...cores.map(c=>c.finalCo))}` : 'Start a run to discover' },
    { l: 'PBO Envelope', v: pboTxt, s: d.pboEnvelope?.selectedName || 'Phase 1 sweep' },
    { l: 'All-Core MicroBench', v: acFin ? Math.round(acFin).toLocaleString() + ' ops/s' : 'Pending', s: d.finalBench ? 'Final verified' : (d.baseline ? 'Baseline CO=0' : 'Awaiting Phase 0') },
    { l: 'Soak & Safety', v: soakHrs + 'h', s: `${(d.crashHistory||[]).length} events • Boot Auto-Apply: ${d.bootAutoApplyEnabled ? 'ON' : 'OFF'}` }
  ];
  document.getElementById('kpiGrid').innerHTML = kpis.map(k =>
    `<div class="card"><div class="kpi-lbl">${esc(k.l)}</div><div class="kpi-val">${esc(k.v)}</div><div class="kpi-sub">${esc(k.s)}</div></div>`
  ).join('');

  const tbody = document.querySelector('#coreTable tbody');
  if (cores.length) {
    tbody.innerHTML = cores.map(c => {
      const ccdHtml = String(c.ccdLabel||'').includes('V-Cache')
        ? `<span class="badge vcache">${esc(c.ccdLabel)}</span>`
        : `<span class="mono" style="color:var(--muted)">${esc(c.ccdLabel)}</span>`;
      return `<tr>
        <td><strong>Core ${c.logicalCore}</strong></td>
        <td>${ccdHtml}</td>
        <td class="num">${c.physicalSlot}</td>
        <td class="num">${c.cppcPerfRank}</td>
        <td class="num mono">${fmtCo(c.roughLimit)}</td>
        <td class="num mono">${fmtCo(c.perfKnee)}</td>
        <td class="num mono">${fmtCo(c.deepIsolatedLimit)}</td>
        <td class="num mono">${fmtCo(c.combinedLimit)}</td>
        <td class="num"><span class="co-pill mono">${fmtCo(c.finalCo)}</span></td>
        <td class="mono">${esc(c.biosSign)} ${c.biosMagnitude}</td>
        <td class="num">${c.hardCrashes} / ${c.softErrors}</td>
      </tr>`;
    }).join('');
  }

  const histCard = document.getElementById('historyCard');
  const histRows = Array.isArray(d.runHistory) ? d.runHistory : [];
  if (histCard && histRows.length > 0) {
    histCard.style.display = 'block';
    document.querySelector('#historyTable tbody').innerHTML = histRows.map(h => {
      const dt = String(h.completedUtc || '').replace('T', ' ').slice(0, 19);
      const profLbl = h.upgradedFromProfile
        ? `${esc(h.profileName)} <span style="color:var(--muted);font-size:11px;">(from ${esc(h.upgradedFromProfile)})</span>`
        : esc(h.profileName || '');
      const acVal = h.allCoreOpsPerSec ? Math.round(Number(h.allCoreOpsPerSec)).toLocaleString() : '—';
      const ycVal = h.yc250mSec ? Number(h.yc250mSec).toFixed(3) + 's' : '—';
      return `<tr>
        <td class="mono">${esc(dt)}</td>
        <td><strong>${profLbl}</strong></td>
        <td class="num">${esc(h.soakHours ?? 0)}h</td>
        <td class="num"><span class="co-pill mono">${fmtCo(h.avgFinalCo)}</span></td>
        <td class="mono" style="font-size:12px;">${esc(h.coMap || '')}</td>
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
  const res = await fetch('/api/telemetry');
  const d = await res.json();
  const rows = d.rows || [];
  if (rows.length > 0) {
    const temps = rows.map(r => parseFloat(r.TctlC) || 0);
    const effs = rows.map(r => parseFloat(r.EffectiveMhz) || 0);
    const reps = rows.map(r => parseFloat(r.ReportedMhz) || 0);
    const last = rows[rows.length - 1];
    document.getElementById('tempLatest').textContent = `Latest: ${(parseFloat(last.TctlC)||0).toFixed(1)}°C (Cap ${effectiveMaxTempC}°C)`;
    document.getElementById('clkLatest').textContent = `Eff ${(parseFloat(last.EffectiveMhz)||0).toFixed(0)} / Rep ${(parseFloat(last.ReportedMhz)||0).toFixed(0)} MHz`;
    renderSparkline('tempChart', temps, { color: '#f97316', unit: '°C', refLine: effectiveMaxTempC, refLabel: 'Cap ' + effectiveMaxTempC + '°C', minV: 30 });
    renderSparkline('clkChart', effs, { color: '#38bdf8', values2: reps, color2: '#a78bfa', unit: '' });
  }
}

async function loadEvents() {
  const res = await fetch('/api/events');
  const d = await res.json();
  const evs = (d.events || []).slice().reverse();
  document.getElementById('eventCount').textContent = `${evs.length} events`;
  const logEl = document.getElementById('eventLog');
  if (!evs.length) {
    logEl.textContent = 'No events logged yet.';
    return;
  }
  logEl.innerHTML = evs.map(e => {
    const ts = String(e.timestampUtc || '').replace('T', ' ').slice(11, 19);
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
      <div>
        <div><strong>${esc(c.name)}</strong> &mdash; <span style="color:#cbd5e1">${esc(c.detail)}</span></div>
        ${c.fix ? `<div class="fix-line">Fix: ${esc(c.fix)}</div>` : ''}
      </div>
    </div>`
  ).join('');
}

async function refreshAll() {
  try {
    await Promise.all([loadStatus(), loadTelemetry(), loadEvents()]);
  } catch {}
}

refreshAll();
loadDoctor(false);
pollTimer = setInterval(() => { if (pollingActive) refreshAll(); }, 2500);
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
            Send-HttpResponse -Response $res -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Body $script:SpaHtml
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
            Send-HttpResponse -Response $res -StatusCode $result.StatusCode -Body ($result.Payload | ConvertTo-Json -Depth 6 -Compress)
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

        Send-HttpResponse -Response $res -StatusCode 404 -Body (@{ ok = $false; error = "Route not found: $method $path" } | ConvertTo-Json -Compress)
    }
    catch {
        try {
            Send-HttpResponse -Response $res -StatusCode 500 -Body (@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Compress)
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
        if ((Get-Prop $rRoot.Headers 'X-Frame-Options' '') -ne 'DENY' -or -not (Get-Prop $rRoot.Headers 'Content-Security-Policy' '')) {
            throw "SelfTest GET / missing security headers (X-Frame-Options / Content-Security-Policy)"
        }

        $rStatus = & $invokeTest 'GET' '/api/status'
        $jStatus = $rStatus.Body | ConvertFrom-Json
        if ($rStatus.StatusCode -ne 200 -or -not (Get-Prop $jStatus 'ok' $false)) {
            throw "SelfTest GET /api/status failed (HTTP $($rStatus.StatusCode))"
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

        # Security check 4: Strict allowlist rejects invalid launch profiles with HTTP 400
        $rBadLaunch = & $invokeTest 'POST' '/api/launch' '{"profile":"InvalidProfile"}' @{ 'X-Undervolty-UI' = '1' }
        if ($rBadLaunch.StatusCode -ne 400) {
            throw "SelfTest POST /api/launch invalid profile expected HTTP 400, got $($rBadLaunch.StatusCode)"
        }

        # Stop check: Verify POST /api/stop writes stop.requested into an isolated temp state dir (zero repo pollution!)
        $origStateDir = $cfg.Paths.StateDir
        $tmpStopDir = Join-Path ([System.IO.Path]::GetTempPath()) "uf-webstop-selftest-$PID"
        try {
            $cfg.Paths.StateDir = $tmpStopDir
            $rStop = & $invokeTest 'POST' '/api/stop' '' @{ 'X-Undervolty-UI' = '1' }
            $jStop = $rStop.Body | ConvertFrom-Json
            if ($rStop.StatusCode -ne 200 -or -not (Get-Prop $jStop 'stopRequested' $false) -or -not (Test-Path (Join-Path $tmpStopDir 'stop.requested'))) {
                throw "SelfTest POST /api/stop failed to write stop.requested (HTTP $($rStop.StatusCode))"
            }
        }
        finally {
            $cfg.Paths.StateDir = $origStateDir
            Remove-Item -Path $tmpStopDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        Write-Host "[PASS] Web Control Center SelfTest passed on $prefix (GET /, CSP/XFO, /api/status, /api/events, /api/telemetry, /api/doctor [score=$($jDoc.score)], DNS-rebinding/CSRF 403 guards, POST /api/launch 400 allowlist, POST /api/stop sentinel)." -ForegroundColor Green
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

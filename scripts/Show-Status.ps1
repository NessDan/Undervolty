#Requires -Version 7.0
<#
.SYNOPSIS
    Displays live progress of an active or completed Undervolty run and regenerates the HTML dashboard.
#>
[CmdletBinding()]
param(
    [switch]$OpenDashboard,
    [switch]$Watch,
    [switch]$NoAutoResume,
    [int]$Port = 8484
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\QrCode.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')

$cfg = Get-UndervoltConfig
if (-not (Test-Path $cfg.Paths.StateFile)) {
    Write-Host "No run state found yet at $($cfg.Paths.StateFile). Start a run with scripts\Start-OverclockFinder.ps1 or scripts\Start-WebDashboard.ps1." -ForegroundColor Yellow
    exit 0
}

$state = Read-JsonShared -Path $cfg.Paths.StateFile -AsHashtable
if ($null -eq $state) {
    Write-Host "Could not read run state from $($cfg.Paths.StateFile)." -ForegroundColor Yellow
    exit 0
}
$hw = Get-Prop $state 'hardware' $null
$statusStr = [string](Get-Prop $state 'status' 'RUNNING')

# Avoid racing with an active orchestrator writing reports/* and run_history.json while RUNNING (unless -OpenDashboard was requested)
$artifacts = if ($statusStr -ne 'RUNNING' -or $OpenDashboard) {
    Export-FinalArtifacts -Config $cfg -State $state
} else {
    [PSCustomObject]@{
        MarkdownReport = Join-Path $cfg.Paths.ReportsDir 'FINAL_REPORT.md'
        HtmlDashboard  = Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
        ApplyScript    = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
        CoreCyclerIni  = Join-Path $cfg.Paths.ReportsDir 'CoreCycler-Export.ini'
    }
}
$cpuName = [string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')
$isX3d = [bool](Get-Prop $hw 'isX3d' ($cpuName -match 'X3D'))
$archGen = [string](Get-Prop $hw 'archGeneration' '')
$physCores = [int](Get-Prop $hw 'physicalCores' 0)
$ccds = [int](Get-Prop $hw 'ccds' 0)
if ($ccds -le 0) {
    $distinctCcds = [System.Collections.Generic.HashSet[int]]::new()
    $coresMapTmp = Get-Prop $state 'cores' $null
    for ($i = 0; $i -lt $physCores; $i++) {
        [void]$distinctCcds.Add([int](Get-Prop (Get-Prop $coresMapTmp "$i" $null) 'ccd' 0))
    }
    $ccds = [Math]::Max(1, $distinctCcds.Count)
}

$effMaxTemp = [double](Get-Prop $hw 'effectiveMaxTempC' 0)
if ($effMaxTemp -le 0) {
    $recMax = [double](Get-Prop $hw 'recommendedMaxTempC' 0)
    $effMaxTemp = if ($recMax -gt 0) { [Math]::Min([double]$cfg.Safety.maxTempC, $recMax) } else { [double]$cfg.Safety.maxTempC }
}

$prog = Get-RunProgressSummary -State $state
$soakObj = Get-Prop $state 'soak' $null
$soakHrs = [Math]::Round(([double](Get-Prop $soakObj 'cleanSecondsElapsed' 0.0)) / 3600.0, 2)
$pbo = Get-Prop $state 'pboEnvelope' $null
$crashCount = @(Get-Prop $state 'crashHistory' @()).Count
$actBanner = Get-ActiveRunInfo -Config $cfg
$bclkVal = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $state 'bclkMhz' 100.0))
$peakFmaxVal = [int](Get-Prop $hw 'truePeakFmaxMhz' 0)

function Get-BootTimeUtcForStatus {
    try {
        $osObj = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $osObj -and $null -ne $osObj.LastBootUpTime) { return $osObj.LastBootUpTime.ToUniversalTime() }
    } catch {}
    return [DateTime]::UtcNow.AddMilliseconds(-[Environment]::TickCount64)
}

function Get-FreshTelemetrySuffix {
    param([string]$CsvPath, [DateTime]$BootUtc, [int]$MaxAgeSec = 20)
    if (-not (Test-Path -Path $CsvPath)) { return '' }
    try {
        $lastTelLine = Get-Content -Path $CsvPath -Tail 1 -ErrorAction SilentlyContinue
        if ($lastTelLine -and $lastTelLine -notlike 'TimestampUtc*') {
            $cols = $lastTelLine -split ','
            if ($cols.Count -ge 8) {
                $sampleDt = ConvertFrom-UtcTimestamp -Value $cols[0]
                if ($sampleDt -le [DateTime]::MinValue) { return '' }
                if ($sampleDt -lt $BootUtc) { return '' }
                $ageSec = ([DateTime]::UtcNow - $sampleDt).TotalSeconds
                if ($ageSec -gt $MaxAgeSec) { return '' }
                $tC = $cols[$cols.Count - 5]
                $eMhz = $cols[$cols.Count - 3]
                return " | ${tC}C ${eMhz}MHz"
            }
        }
    } catch {}
    return ''
}

function Get-RecentRunEvents {
    param([string]$EventsPath, [int]$Count = 5)
    $list = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -Path $EventsPath)) { return @() }
    try {
        $rawLines = @(Get-Content -Path $EventsPath -Tail $Count -ErrorAction SilentlyContinue)
        foreach ($ln in $rawLines) {
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            try { $list.Add(($ln | ConvertFrom-Json)) } catch {}
        }
    } catch {}
    return $list.ToArray()
}

Write-Host ""
Write-Host "================ UNDERVOLTY AM5 STATUS ================" -ForegroundColor Cyan
$statusColor = if ($statusStr -eq 'COMPLETED') { 'Green' } elseif ($statusStr -like 'ABORTED*') { 'Red' } else { 'Yellow' }
Write-Host "Status        : $statusStr" -ForegroundColor $statusColor
if ($actBanner.IsActive) {
    $sessDesc = if ($actBanner.SessionId -eq 0) { 'Session 0 / SYSTEM' } elseif ($actBanner.SessionId -gt 0) { "Session $($actBanner.SessionId)" } else { $actBanner.Source }
    $pidDesc = if (@($actBanner.Pids).Count -gt 0) { "PID $($actBanner.Pids -join ',')" } else { $actBanner.Source }
    $hbStageDesc = if (-not [string]::IsNullOrWhiteSpace($actBanner.Stage)) { " | $($actBanner.Stage)" } else { '' }
    Write-Host "Runner        : ACTIVE ($sessDesc, $pidDesc)$hbStageDesc" -ForegroundColor Green
}
elseif ($statusStr -eq 'RUNNING') {
    Write-Host "Runner        : NOT ACTIVE (waiting for auto-resume or paused)" -ForegroundColor Yellow
}
$pauseReasonStr = [string](Get-Prop $state 'pauseReason' '')
if ($statusStr -eq 'PAUSED' -and $pauseReasonStr -eq 'USER_LOGGED_IN') {
    Write-Host "Pause Reason  : Auto-paused at CO=0 when you logged in (click Resume in Undervolty to continue)" -ForegroundColor Yellow
}
$abortReason = [string](Get-Prop $state 'abortReason' '')
if (-not [string]::IsNullOrWhiteSpace($abortReason)) {
    Write-Host "Abort Reason  : $abortReason" -ForegroundColor Red
}
Write-Host "Current Phase : $(Get-Prop $state 'currentPhase' '') (Stage: $($prog.ActiveStageLabel))" -ForegroundColor White
Write-Host ("Progress      : {0}%  |  ETA: {1}  (Phase {2}/{3})" -f $prog.PercentComplete, $prog.EtaText, ([Math]::Min($prog.TotalPhases, $prog.PhaseIndex + 1)), $prog.TotalPhases) -ForegroundColor Cyan
Write-Host "Profile       : $(Get-Prop $state 'profileName' $cfg.ProfileName)" -ForegroundColor White
if ($bclkVal -ge 95.0 -and [Math]::Abs($bclkVal - 100.0) -ge 0.25) {
    $peakNote = if ($peakFmaxVal -gt 0) { " (~${peakFmaxVal} MHz peak FMax)" } else { '' }
    Write-Host ("eCLK / BCLK   : {0:F2} MHz{1}" -f $bclkVal, $peakNote) -ForegroundColor Yellow
}
$upgFrom = [string](Get-Prop $state 'upgradedFromProfile' '')
if (-not [string]::IsNullOrWhiteSpace($upgFrom)) {
    Write-Host "Deepened From : $upgFrom (Phases 0-3 preserved)" -ForegroundColor Green
}
$slStat = Get-Prop $state 'siliconLottery' $null
if ($null -ne $slStat) {
    Write-Host ("Silicon Rank  : {0} (Top {1}% - {2}th percentile vs {3})" -f (Get-Prop $slStat 'tier' ''), (Get-Prop $slStat 'topPercent' '?'), (Get-Prop $slStat 'percentile' '?'), (Get-Prop $slStat 'cohortLabel' '')) -ForegroundColor Yellow
}
$cpuExtra = @()
if ($archGen) { $cpuExtra += $archGen }
$cpuExtra += "${ccds} CCD$(if ($ccds -gt 1) { 's' })"
if ($isX3d) { $cpuExtra += '3D V-Cache' }
Write-Host "CPU           : $cpuName ($($cpuExtra -join ', '))" -ForegroundColor Gray
$capColor = if ($isX3d) { 'Yellow' } else { 'Gray' }
Write-Host "Thermal Cap   : ${effMaxTemp}°C$(if ($isX3d) { ' (X3D V-Cache Auto-Cap)' })" -ForegroundColor $capColor
Write-Host "Started (UTC) : $(Get-Prop $state 'startedUtc' 'N/A')" -ForegroundColor Gray
Write-Host "Updated (UTC) : $(Get-Prop $state 'updatedUtc' 'N/A')" -ForegroundColor Gray
Write-Host "Crashes Recov : $crashCount" -ForegroundColor Gray
Write-Host "Soak Elapsed  : $soakHrs hours" -ForegroundColor Gray
if ($null -ne $pbo) {
    Write-Host "PBO Envelope  : $(Get-Prop $pbo 'selectedName' 'BIOS') (PPT=$(Get-Prop $pbo 'ppt' 'Auto')W, TDC=$(Get-Prop $pbo 'tdc' 'Auto')A, EDC=$(Get-Prop $pbo 'edc' 'Auto')A, FMax=$(Get-Prop $pbo 'fmaxMhz' 'Auto')MHz)" -ForegroundColor Cyan
}

Write-Host ""
Write-Host ("{0,-7} {1,-13} {2,5} {3,7} {4,7} {5,7} {6,9} {7,8} {8,11}" -f 'Core','CCD','Slot','Rough','Knee','Deep','Combined','Final','Crash/Err') -ForegroundColor Cyan
Write-Host ('-' * 82) -ForegroundColor DarkGray
$coresMap = Get-Prop $state 'cores' $null
for ($i = 0; $i -lt $physCores; $i++) {
    $c = Get-Prop $coresMap "$i" $null
    $ccdNum = [int](Get-Prop $c 'ccd' 0)
    $ccdStr = if ($isX3d -and $ccdNum -eq 0) { 'CCD0 V-Cache' } else { "CCD $ccdNum" }
    Write-Host ("Core {0,-2} {1,-13} {2,5} {3,7} {4,7} {5,7} {6,9} {7,8} {8,11}" -f `
        $i, $ccdStr, `
        (Get-Prop $c 'physicalSlot' $i), `
        (Format-SignedCo (Get-Prop $c 'roughLimit' $null)), `
        (Format-SignedCo (Get-Prop $c 'perfKnee' $null)), `
        (Format-SignedCo (Get-Prop $c 'deepIsolatedLimit' $null)), `
        (Format-SignedCo (Get-Prop $c 'combinedLimit' $null)), `
        (Format-SignedCo (Get-Prop $c 'finalRecommendedCo' $null)), `
        "$(Get-Prop $c 'hardCrashes' 0) / $(Get-Prop $c 'softErrors' 0)")
}
Write-Host ""
$recentEvs = @(Get-RecentRunEvents -EventsPath $cfg.Paths.EventsLog -Count 5)
if ($recentEvs.Count -gt 0) {
    Write-Host "Recent Events :" -ForegroundColor Cyan
    foreach ($ev in $recentEvs) {
        $evTs = ([string](Get-Prop $ev 'timestampUtc' '')).Replace('T', ' ')
        if ($evTs.Length -gt 19) { $evTs = $evTs.Substring(11, 8) + 'Z' }
        $evLvl = [string](Get-Prop $ev 'level' 'INFO')
        $evClr = switch ($evLvl) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } 'SUCCESS' { 'Green' } default { 'Gray' } }
        Write-Host ("  [{0}][{1}] {2}" -f $evTs, $evLvl, (Get-Prop $ev 'message' '')) -ForegroundColor $evClr
    }
    Write-Host ""
}
Write-Host "Dashboard : $($artifacts.HtmlDashboard)" -ForegroundColor Green
Write-Host "Report    : $($artifacts.MarkdownReport)" -ForegroundColor Green
$lanIpNow = Get-LocalLanIPv4
Write-Host "Live UI   : http://localhost:$Port" -ForegroundColor Cyan
if (-not [string]::IsNullOrWhiteSpace($lanIpNow)) {
    $lanUrlNow = "http://${lanIpNow}:$Port"
    Write-Host "Phone/LAN : $lanUrlNow  (Scan QR below from phone on same Wi-Fi)" -ForegroundColor Yellow
    Write-Host ""
    try { Write-TerminalQrCode -Text $lanUrlNow -Indent '  ' } catch {}
}

if ($OpenDashboard) {
    Start-Process $artifacts.HtmlDashboard
}

if ($Watch -and $statusStr -eq 'RUNNING') {
    [void](Disable-ConsoleQuickEdit)
    Write-Host ""
    Write-Host "Monitoring live background run (updates every 2s with live events & fresh telemetry; press Ctrl+C to close)..." -ForegroundColor Gray
    $bootUtcStatus = Get-BootTimeUtcForStatus
    $lastStagePrinted = ''
    $stageStartedAt = [DateTime]::UtcNow
    $inactivePolls = 0
    $attemptedAutoResume = $false
    $lastLineLen = 0
    $lastSeenEventKey = ''
    if ($recentEvs.Count -gt 0) {
        $le0 = $recentEvs[$recentEvs.Count - 1]
        $lastSeenEventKey = "$(Get-Prop $le0 'timestampUtc' '')|$(Get-Prop $le0 'eventType' '')"
    }

    $firstPoll = $true
    while ($true) {
        if (-not $firstPoll) { Start-Sleep -Seconds 2 }
        $firstPoll = $false
        if (-not (Test-Path $cfg.Paths.StateFile)) { break }
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($cfg.Paths.StateFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $rawUpd = try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            $stUpd = $rawUpd | ConvertFrom-Json -AsHashtable
            $stCode = [string](Get-Prop $stUpd 'status' '')
            $prUpd = Get-RunProgressSummary -State $stUpd
            $crashUpd = @(Get-Prop $stUpd 'crashHistory' @()).Count
            $tsNow = [DateTime]::Now.ToString('HH:mm:ss')

            # Stream any newly appended events.jsonl entries above the live status line
            $tailEvs = @(Get-RecentRunEvents -EventsPath $cfg.Paths.EventsLog -Count 6)
            if ($tailEvs.Count -gt 0) {
                $startPrint = -1
                if ([string]::IsNullOrWhiteSpace($lastSeenEventKey)) {
                    $startPrint = $tailEvs.Count - 1
                }
                else {
                    for ($ei = 0; $ei -lt $tailEvs.Count; $ei++) {
                        $ek = "$(Get-Prop $tailEvs[$ei] 'timestampUtc' '')|$(Get-Prop $tailEvs[$ei] 'eventType' '')"
                        if ($ek -eq $lastSeenEventKey) { $startPrint = $ei + 1; break }
                    }
                    if ($startPrint -lt 0) { $startPrint = 0 }
                }
                if ($startPrint -ge 0 -and $startPrint -lt $tailEvs.Count) {
                    if ($lastLineLen -gt 0) { Write-Host ""; $lastLineLen = 0 }
                    for ($ei = $startPrint; $ei -lt $tailEvs.Count; $ei++) {
                        $ev = $tailEvs[$ei]
                        $evLvl = [string](Get-Prop $ev 'level' 'INFO')
                        $evClr = switch ($evLvl) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } 'SUCCESS' { 'Green' } default { 'DarkCyan' } }
                        Write-Host ("[$tsNow][EVENT/$evLvl] $(Get-Prop $ev 'message' '')") -ForegroundColor $evClr
                        $lastSeenEventKey = "$(Get-Prop $ev 'timestampUtc' '')|$(Get-Prop $ev 'eventType' '')"
                    }
                }
            }

            # Check whether a live orchestrator process is actually running!
            $actInfo = Get-ActiveRunInfo -Config $cfg
            if ($stCode -eq 'RUNNING' -and (-not $actInfo.IsActive)) {
                $inactivePolls++
                if ($inactivePolls -ge 8) {
                    if ($lastLineLen -gt 0) { Write-Host "" }
                    Write-Host "[$tsNow][WARN] Background Undervolty runner is NOT active (post-crash auto-resume did not start)." -ForegroundColor Yellow
                    if (-not $NoAutoResume -and (-not $attemptedAutoResume)) {
                        $attemptedAutoResume = $true
                        $orchScript = Join-Path $PSScriptRoot 'Start-OverclockFinder.ps1'
                        if (Test-Path -Path $orchScript) {
                            Write-Host "[$tsNow][INFO] Self-healing: launching elevated Start-OverclockFinder.ps1 -ResumeOnly (approve UAC if prompted)..." -ForegroundColor Cyan
                            try {
                                $pwshExe = Resolve-PwshExecutable
                                Start-Process -FilePath $pwshExe -Verb RunAs `
                                    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$orchScript`"", '-ResumeOnly') | Out-Null
                                $resumedOk = $false
                                for ($w = 0; $w -lt 15; $w++) {
                                    Start-Sleep -Seconds 1
                                    if ((Get-ActiveRunInfo -Config $cfg).IsActive) { $resumedOk = $true; break }
                                }
                                if ($resumedOk) {
                                    Write-Host "[$tsNow][OK] Tuning resumed in the new elevated window! You can monitor progress there or at http://localhost:$Port." -ForegroundColor Green
                                    break
                                }
                            } catch {}
                        }
                    }
                    Write-Host "Run is waiting to resume — open Undervolty or Run-Undervolty.bat to resume where it left off." -ForegroundColor Yellow
                    break
                }
            }
            else {
                $inactivePolls = 0
            }

            # Only show live telemetry when sample is fresh (<= 20s old and from current boot!)
            $telSuffix = Get-FreshTelemetrySuffix -CsvPath $cfg.Paths.TelemetryCsv -BootUtc $bootUtcStatus -MaxAgeSec 20
            $liveStageLbl = if ($actInfo.IsActive -and (-not [string]::IsNullOrWhiteSpace($actInfo.Stage)) -and ($actInfo.Stage -match 'settle|countdown|recovery|Paused')) {
                $actInfo.Stage
            } else {
                $prUpd.ActiveStageLabel
            }
            $runnerTag = if ($actInfo.IsActive -and $actInfo.SessionId -eq 0) { ' [S0]' } elseif ($actInfo.IsActive) { ' [LIVE]' } else { '' }

            $stageKey = "$stCode|$liveStageLbl"
            if ($stageKey -ne $lastStagePrinted) {
                if ($lastLineLen -gt 0) { Write-Host "" }
                $lastStagePrinted = $stageKey
                $stageStartedAt = [DateTime]::UtcNow
                $lastLineLen = 0
            }

            $elapsedStageSec = [int][Math]::Max(0, ([DateTime]::UtcNow - $stageStartedAt).TotalSeconds)
            $line = "[{0}]{1} {2} | {3}% | Crashes={4} | {5} ({6}s{7})" -f $tsNow, $runnerTag, $stCode, $prUpd.PercentComplete, $crashUpd, $liveStageLbl, $elapsedStageSec, $telSuffix
            $pad = if ($lastLineLen -gt $line.Length) { ' ' * ($lastLineLen - $line.Length) } else { '' }
            Write-Host -NoNewline "`r$line$pad" -ForegroundColor Cyan
            $lastLineLen = $line.Length

            if ($stCode -ne 'RUNNING') {
                Write-Host ""
                Write-Host "Run transitioned to '$stCode'! View full results in Undervolty, http://localhost:$Port, or reports\FINAL_REPORT.md." -ForegroundColor Green
                break
            }
        } catch {}
    }
}

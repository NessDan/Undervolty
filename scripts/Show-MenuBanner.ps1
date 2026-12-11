#Requires -Version 7.0
<#
.SYNOPSIS
    Fast status & LAN URL header helper for Run-Undervolty.bat.
#>
[CmdletBinding()]
param(
    [int]$Port = 8484,
    [string]$CheckResumableProfile = '',
    [string]$CheckUpgradableToProfile = '',
    [switch]$ShowPreLaunchAdvisory,
    [switch]$WaitForStart,
    [int]$TimeoutSec = 12,
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')

$cfg = Get-UndervoltConfig
if (-not [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
    $cfg.Paths.StateDir   = Join-Path $RuntimeRootOverride 'state'
    $cfg.Paths.StateFile  = Join-Path $RuntimeRootOverride 'state\state.json'
    $cfg.Paths.ReportsDir = Join-Path $RuntimeRootOverride 'reports'
}

# Mode 0: Wait briefly after UAC launch until Get-ActiveRunInfo detects the elevated orchestrator
if ($WaitForStart) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        $act = Get-ActiveRunInfo -Config $cfg
        if ($act.IsActive) { exit 0 }
        Start-Sleep -Milliseconds 300
    }
    exit 0
}

$statePath = $cfg.Paths.StateFile
$state = $null
$ageHours = 999.0
if (Test-Path -Path $statePath) {
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($statePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $rawText = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        $state = $rawText | ConvertFrom-Json -AsHashtable
        $updVal = Get-Prop $state 'updatedUtc' (Get-Prop $state 'startedUtc' $null)
        $dt = ConvertFrom-UtcTimestamp -Value $updVal
        if ($dt -gt [DateTime]::MinValue) {
            $ageHours = ([DateTime]::UtcNow - $dt).TotalHours
        }
    } catch { $state = $null }
}

# Mode 0b: Smart hardware-tailored DDR5 RAM & BIOS Pre-Flight Advisory before fresh launches
# Exit 0 = OK (no pause needed), Exit 2 = TIP or WARN (caller offers pause to review BIOS settings)
if ($ShowPreLaunchAdvisory) {
    $adv = Get-Am5RamAndBiosAdvisory
    $lvlColor = switch ($adv.RamLevel) {
        'OK'   { 'Green' }
        'TIP'  { 'Cyan' }
        'WARN' { 'Yellow' }
        default { 'Gray' }
    }
    Write-Host ""
    Write-Host "  --- AM5 RAM & BIOS Pre-Flight Check ($($adv.Vendor)) ---" -ForegroundColor DarkCyan
    Write-Host ("  [{0}] {1}" -f $adv.RamLevel, $adv.RamHeadline) -ForegroundColor $lvlColor
    if ($adv.RamLevel -in @('TIP', 'WARN')) {
        Write-Host ("        {0}" -f $adv.RamAdvice) -ForegroundColor Gray
    }
    Write-Host ("  [TIP] {0}" -f $adv.CpuBiosTip) -ForegroundColor DarkGray
    if ($adv.RamLevel -in @('TIP', 'WARN')) { exit 2 }
    exit 0
}

$liveHw = Get-LiveProcessorIdentity
$hwMatch = if ($null -ne $state) { Test-StateMatchesHardware -State $state -LiveIdentity $liveHw } else { $null }
$isCpuMismatch = ($null -ne $hwMatch -and $hwMatch.IsCpuMismatch)

# Mode 1: Fast check whether a resumable (<24h) run of the chosen profile exists (exit 0=resumable, exit 1=start fresh)
if (-not [string]::IsNullOrWhiteSpace($CheckResumableProfile)) {
    if ($null -ne $state -and (-not $isCpuMismatch)) {
        $st = [string](Get-Prop $state 'status' '')
        $pr = [string](Get-Prop $state 'profileName' '')
        if (($st -eq 'RUNNING' -or $st -eq 'PAUSED') -and $pr -eq $CheckResumableProfile -and $ageHours -le 24.0) {
            exit 0
        }
    }
    exit 1
}

# Mode 1b: Fast check whether existing state can be deepened into a longer profile without restarting at Phase 0
if (-not [string]::IsNullOrWhiteSpace($CheckUpgradableToProfile)) {
    if ($null -ne $state -and (-not $isCpuMismatch)) {
        $upg = Test-CanUpgradeStateToProfile -State $state -TargetProfile $CheckUpgradableToProfile -LiveIdentity $liveHw
        if ($upg.CanUpgrade) {
            Write-Host "  Found completed $($upg.SourceProfile) tune (avg CO $($upg.AvgFinalCo)) -- can skip Phases 0-3!" -ForegroundColor Green
            exit 0
        }
    }
    exit 1
}

# Mode 2: Render concise live status + Local & LAN dashboard URLs inside Run-Undervolty.bat
$activeInfo = Get-ActiveRunInfo -Config $cfg
$isRunningLive = [bool]$activeInfo.IsActive
$webUp = Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200
$lanIp = Get-LocalLanIPv4

$statusLine = 'IDLE (Ready - pick a speed below; first run auto-installs prerequisites)'
$statusColor = 'Gray'
if ($isRunningLive) {
    if ($null -ne $state -and [string](Get-Prop $state 'status' '') -eq 'RUNNING') {
        $pr = [string](Get-Prop $state 'profileName' $activeInfo.ProfileName)
        $prog = Get-RunProgressSummary -State $state
        $statusLine = "RUNNING LIVE ($pr - $($prog.PercentComplete)% | ETA: $($prog.EtaText) | $($prog.ActiveStageLabel))"
    }
    else {
        $pr = if ($activeInfo.ProfileName) { $activeInfo.ProfileName } else { 'Active' }
        $stg = if ($activeInfo.Stage) { $activeInfo.Stage } else { 'Initializing...' }
        $statusLine = "RUNNING LIVE ($pr - $stg)"
    }
    $statusColor = 'Green'
}
elseif ($null -ne $state) {
    if ($isCpuMismatch) {
        $statusLine = "NEW CPU DETECTED ($($liveHw.CpuName) vs saved $($hwMatch.SavedCpuName) - pick a profile to start fresh!)"
        $statusColor = 'Cyan'
    }
    else {
        $st = [string](Get-Prop $state 'status' 'IDLE')
        $pr = [string](Get-Prop $state 'profileName' '')
        $prog = Get-RunProgressSummary -State $state
        if ($st -eq 'RUNNING' -and $ageHours -le 24.0) {
            $statusLine = "RECOVERABLE ($pr - $($prog.PercentComplete)% | Interrupted $([Math]::Round($ageHours * 60, 0))m ago - pick $pr to resume)"
            $statusColor = 'Yellow'
        }
        elseif ($st -eq 'PAUSED' -and $ageHours -le 24.0) {
            $statusLine = "PAUSED ($pr - $($prog.PercentComplete)% | Pick $pr to resume or start fresh)"
            $statusColor = 'Yellow'
        }
        elseif ($st -eq 'COMPLETED') {
            $slObj = Get-Prop $state 'siliconLottery' $null
            $slHint = if ($null -ne $slObj) { " | Silicon Rank: Top $(Get-Prop $slObj 'topPercent' '?')% ($(Get-Prop $slObj 'tier' ''))" } else { ' | Press S for Silicon Lottery Rank!' }
            $canDeepenHint = if ((Get-UndervoltProfileRank -ProfileName $pr) -lt 4) { ' | Pick a longer profile to deepen from Phase 4' } else { '' }
            $statusLine = "COMPLETED ($pr$slHint$canDeepenHint)"
            $statusColor = 'Cyan'
        }
        elseif ($st -like 'ABORTED*') {
            $statusLine = "ABORTED ($st - Press W for details, or pick a profile to start fresh)"
            $statusColor = 'Red'
        }
    }
}

Write-Host "  Current Run : " -NoNewline -ForegroundColor White
Write-Host $statusLine -ForegroundColor $statusColor
$bootStatus = Get-BootAutoApplyStatus -Config $cfg -LiveIdentity $liveHw
if ($bootStatus.postCrashAlertActive) {
    Write-Host "  POST-CRASH  : Holding safely at CO=0 ($(Get-Prop $bootStatus.postCrashAlert 'reason' 'OS crash detected')) — Open Undervolty to recover!" -ForegroundColor Red
}
$webTag = if ($webUp) { '(ONLINE)' } else { '(starts automatically with run or press W)' }
Write-Host "  This PC     : http://localhost:$Port  $webTag" -ForegroundColor Cyan
if (-not [string]::IsNullOrWhiteSpace($lanIp)) {
    Write-Host "  Same LAN    : http://${lanIp}:$Port  (Scan QR in run terminal from your phone)" -ForegroundColor Yellow
}
exit 0

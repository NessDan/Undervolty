#Requires -Version 7.0
<#
.SYNOPSIS
    Interactive logon notifier for Undervolty (runs in the user's desktop session).
.DESCRIPTION
    Because crash-reboot recovery runs unattended as NT AUTHORITY\SYSTEM in Session 0,
    logging back into Windows after a crash reboot previously showed no visible window.
    This lightweight logon helper checks state\state.json and, if a run is actively
    RUNNING (or recently COMPLETED/ABORTED and not yet displayed), ensures the background
    Live Web Dashboard is listening (for phone/LAN monitoring) and opens a compact live
    terminal status monitor (Show-Status.ps1 -Watch) without hijacking your web browser.
    If the native Undervolty.exe tray app is already running or registered at logon,
    skips double-popping finished-run browser tabs cleanly.
#>
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$Port = 8484,
    [string]$RuntimeRootOverride = '',
    [switch]$AssumeTrayAppActive,
    [switch]$IgnoreHostTrayCheck,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$cfg = Get-UndervoltConfig
if (-not [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
    $cfg.Paths.StateDir   = Join-Path $RuntimeRootOverride 'state'
    $cfg.Paths.StateFile  = Join-Path $RuntimeRootOverride 'state\state.json'
    $cfg.Paths.ReportsDir = Join-Path $RuntimeRootOverride 'reports'
}

function Test-UndervoltyTrayAppHandlesUi {
    if ($AssumeTrayAppActive) { return $true }
    if ($IgnoreHostTrayCheck) { return $false }
    try {
        $runningTray = @(Get-Process -Name 'Undervolty' -ErrorAction SilentlyContinue)
        if ($runningTray.Count -gt 0) { return $true }
    } catch {}

    try {
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if (Test-Path -Path $runKey) {
            $props = Get-ItemProperty -Path $runKey -Name 'Undervolty' -ErrorAction SilentlyContinue
            $val = [string](Get-Prop $props 'Undervolty' '')
            if (-not [string]::IsNullOrWhiteSpace($val) -and (Test-StartupApprovedEnabled -ValueName 'Undervolty')) {
                $exeCandidate = $val.Trim()
                if ($exeCandidate -match '^"([^"]+)"') { $exeCandidate = $Matches[1] }
                else { $exeCandidate = ($exeCandidate -split '\s+')[0] }
                if (-not [string]::IsNullOrWhiteSpace($exeCandidate) -and (Test-Path -Path $exeCandidate)) {
                    return $true
                }
            }
        }
    } catch {}
    return $false
}

$statePath = $cfg.Paths.StateFile
if (-not (Test-Path -Path $statePath)) {
    if ($DryRun) { Write-Output 'SKIP_NO_STATE' }
    exit 0
}

try {
    $state = Read-JsonShared -Path $statePath -AsHashtable
    if ($null -eq $state) { throw 'Empty state' }
}
catch {
    if ($DryRun) { Write-Output 'SKIP_INVALID_STATE' }
    exit 0
}

$status = [string](Get-Prop $state 'status' '')
$updatedVal = Get-Prop $state 'updatedUtc' (Get-Prop $state 'completedUtc' $null)
$updatedUtcDt = ConvertFrom-UtcTimestamp -Value $updatedVal
$updatedUtcStr = Convert-IsoUtcString $updatedVal
$ageHours = if ($updatedUtcDt -gt [DateTime]::MinValue) { ([DateTime]::UtcNow - $updatedUtcDt).TotalHours } else { 999.0 }

function Test-MarkerMatchesTimestamp {
    param([string]$SavedText, [string]$CanonicalIso, [DateTime]$CanonicalDt)
    if ([string]::IsNullOrWhiteSpace($SavedText) -or [string]::IsNullOrWhiteSpace($CanonicalIso)) { return $false }
    if ($SavedText.Trim() -eq $CanonicalIso.Trim()) { return $true }
    $savedDt = ConvertFrom-UtcTimestamp -Value $SavedText
    if ($savedDt -gt [DateTime]::MinValue -and $CanonicalDt -gt [DateTime]::MinValue) {
        return ([Math]::Abs(($CanonicalDt - $savedDt).TotalSeconds) -le 1.5)
    }
    return $false
}

$shownFile = Join-Path $cfg.Paths.StateDir 'last_logon_shown.txt'
$lastShown = ''
if (Test-Path -Path $shownFile) {
    $lastShown = ([string](Get-Content -Path $shownFile -Raw -ErrorAction SilentlyContinue)).Trim()
}
$openedFile = Join-Path $cfg.Paths.StateDir 'last_completion_opened.txt'
$lastOpened = ''
if (Test-Path -Path $openedFile) {
    $lastOpened = ([string](Get-Content -Path $openedFile -Raw -ErrorAction SilentlyContinue)).Trim()
}
$completedVal = Get-Prop $state 'completedUtc' $updatedVal
$completedDt = ConvertFrom-UtcTimestamp -Value $completedVal
$completedMarker = Convert-IsoUtcString $completedVal

$trayActive = Test-UndervoltyTrayAppHandlesUi
$alreadyShown = (Test-MarkerMatchesTimestamp -SavedText $lastShown -CanonicalIso $updatedUtcStr -CanonicalDt $updatedUtcDt) -or
                (Test-MarkerMatchesTimestamp -SavedText $lastOpened -CanonicalIso $completedMarker -CanonicalDt $completedDt)

$shouldOpen = $false
$reason = 'SKIP_IDLE'
if ($status -eq 'RUNNING' -and $ageHours -le 24.0) {
    $shouldOpen = $true
    $reason = 'OPEN_RUNNING'
}
elseif (($status -eq 'COMPLETED' -or $status -like 'ABORTED*') -and $ageHours -le 24.0 -and (-not $alreadyShown)) {
    if ($trayActive) {
        $shouldOpen = $false
        $reason = 'SKIP_TRAY_APP_HANDLES_UI'
    }
    else {
        $shouldOpen = $true
        $reason = 'OPEN_FINISHED_ONCE'
    }
}

if (-not $shouldOpen) {
    if ($DryRun) { Write-Output $reason }
    exit 0
}

if ($DryRun) {
    Write-Output $reason
    exit 0
}

# Mark finished/aborted states as shown so subsequent logons don't keep re-opening the results page
if ($status -ne 'RUNNING' -and -not [string]::IsNullOrWhiteSpace($updatedUtcStr)) {
    try {
        New-Item -ItemType Directory -Force -Path $cfg.Paths.StateDir | Out-Null
        Set-Content -Path $shownFile -Value $updatedUtcStr -Encoding utf8NoBOM
        if (-not [string]::IsNullOrWhiteSpace($completedMarker)) {
            Set-Content -Path $openedFile -Value $completedMarker -Encoding utf8NoBOM
        }
    } catch {}
}

# Ensure background Web Dashboard is listening on $Port for phone/LAN monitoring and finished results viewing
$webReady = Test-LocalTcpPortOpen -Port $Port -TimeoutMs 250
if (-not $webReady) {
    $pwshExe = Resolve-PwshExecutable
    $webScript = Join-Path $PSScriptRoot 'Start-WebDashboard.ps1'
    if (Test-Path -Path $webScript) {
        Start-Process -FilePath $pwshExe `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$webScript`"", '-Port', "$Port", '-NoBrowser') `
            -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
        for ($w = 0; $w -lt 10; $w++) {
            Start-Sleep -Milliseconds 250
            if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200) { $webReady = $true; break }
        }
    }
}

if ($status -eq 'COMPLETED' -or $status -like 'ABORTED*') {
    # Run finished while unattended! Open the full interactive Results & Next-Steps page in the browser automatically!
    try {
        $target = if ($webReady) {
            "http://localhost:$Port/"
        } else {
            Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
        }
        if (-not [string]::IsNullOrWhiteSpace($target)) {
            Start-Process -FilePath $target -ErrorAction SilentlyContinue | Out-Null
        }
    } catch {}
}
else {
    # Active run in progress: verify whether background Undervolty-Resume (SYSTEM) actually started!
    # Wait up to 12 seconds after logon for SYSTEM resume to acquire active_run.json; if still inactive,
    # self-heal by launching Start-OverclockFinder.ps1 -ResumeOnly elevated directly in the desktop session!
    try {
        $pwshExe = Resolve-PwshExecutable
        $runnerActive = $false
        for ($chk = 0; $chk -lt 24; $chk++) {
            $act = Get-ActiveRunInfo -Config $cfg
            if ($act.IsActive) {
                $runnerActive = $true
                break
            }
            Start-Sleep -Milliseconds 500
        }

        if ($runnerActive) {
            if (-not $trayActive) {
                $statusScript = Join-Path $PSScriptRoot 'Show-Status.ps1'
                if (Test-Path -Path $statusScript) {
                    Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$statusScript`"", '-Watch') | Out-Null
                }
            }
        }
        else {
            # Self-healing fallback: background SYSTEM resume did not start (e.g. Microsoft Store WindowsApps pwsh or blocked ServiceAccount).
            $orchScript = Join-Path $PSScriptRoot 'Start-OverclockFinder.ps1'
            if (Test-Path -Path $orchScript) {
                Start-Process -FilePath $pwshExe -Verb RunAs `
                    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$orchScript`"", '-ResumeOnly') | Out-Null
            }
        }
    } catch {}
}
exit 0

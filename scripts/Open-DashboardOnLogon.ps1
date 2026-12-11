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
#>
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)]
    [int]$Port = 8484,
    [string]$RuntimeRootOverride = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$cfg = Get-UndervoltConfig
if (-not [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
    $cfg.Paths.StateDir  = Join-Path $RuntimeRootOverride 'state'
    $cfg.Paths.StateFile = Join-Path $RuntimeRootOverride 'state\state.json'
}

$statePath = $cfg.Paths.StateFile
if (-not (Test-Path -Path $statePath)) {
    if ($DryRun) { Write-Output 'SKIP_NO_STATE' }
    exit 0
}

try {
    $raw = Get-Content -Path $statePath -Raw -ErrorAction Stop
    $state = $raw | ConvertFrom-Json -AsHashtable
}
catch {
    if ($DryRun) { Write-Output 'SKIP_INVALID_STATE' }
    exit 0
}

$status = [string](Get-Prop $state 'status' '')
$updatedUtcStr = [string](Get-Prop $state 'updatedUtc' (Get-Prop $state 'completedUtc' ''))
$ageHours = 999.0
if (-not [string]::IsNullOrWhiteSpace($updatedUtcStr)) {
    try {
        $dt = [DateTime]::Parse($updatedUtcStr, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $ageHours = ([DateTime]::UtcNow - $dt.ToUniversalTime()).TotalHours
    } catch {}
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
$completedMarker = [string](Get-Prop $state 'completedUtc' $updatedUtcStr)

$shouldOpen = $false
$reason = 'SKIP_IDLE'
if ($status -eq 'RUNNING' -and $ageHours -le 24.0) {
    $shouldOpen = $true
    $reason = 'OPEN_RUNNING'
}
elseif (($status -eq 'COMPLETED' -or $status -like 'ABORTED*') -and $ageHours -le 24.0 -and $lastShown -ne $updatedUtcStr -and $lastOpened -ne $completedMarker) {
    $shouldOpen = $true
    $reason = 'OPEN_FINISHED_ONCE'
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
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $webScript, '-Port', "$Port", '-NoBrowser') `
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
            $statusScript = Join-Path $PSScriptRoot 'Show-Status.ps1'
            if (Test-Path -Path $statusScript) {
                Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', $statusScript, '-Watch') | Out-Null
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

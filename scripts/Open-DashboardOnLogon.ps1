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
$pauseReason = [string](Get-Prop $state 'pauseReason' '')
if ($status -eq 'RUNNING' -and $ageHours -le 24.0) {
    $shouldOpen = $true
    $reason = 'OPEN_RUNNING'
}
elseif ($status -eq 'PAUSED' -and $pauseReason -eq 'USER_LOGGED_IN' -and $ageHours -le 24.0 -and (-not $alreadyShown)) {
    $shouldOpen = $true
    $reason = 'OPEN_PAUSED_ON_LOGON'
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

$guiExe = Join-Path $cfg.RepoRoot 'bin\Undervolty\Undervolty.exe'
$hasGuiExe = (Test-Path -Path $guiExe)

function Open-UndervoltyUiPreferred {
    param([int]$TabIndex = 1, [switch]$AllowBrowserFallback, [switch]$AllowWatchFallback)
    if ($hasGuiExe) {
        try {
            Start-Process -FilePath $guiExe -ArgumentList @('--open', '--tab', "$TabIndex") -WorkingDirectory $cfg.RepoRoot -ErrorAction SilentlyContinue | Out-Null
            return $true
        } catch {}
    }
    if ($AllowBrowserFallback) {
        try {
            $target = if ($webReady) {
                "http://localhost:$Port/"
            } else {
                Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
            }
            if (-not [string]::IsNullOrWhiteSpace($target)) {
                Start-Process -FilePath $target -ErrorAction SilentlyContinue | Out-Null
                return $true
            }
        } catch {}
    }
    if ($AllowWatchFallback) {
        try {
            $pwshExeLoc = Resolve-PwshExecutable
            $statusScript = Join-Path $PSScriptRoot 'Show-Status.ps1'
            if (Test-Path -Path $statusScript) {
                Start-Process -FilePath $pwshExeLoc -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$statusScript`"", '-Watch') | Out-Null
                return $true
            }
        } catch {}
    }
    return $false
}

if ($status -eq 'COMPLETED' -or $status -like 'ABORTED*') {
    # Run finished or aborted while unattended! Open Undervolty GUI (or browser fallback) automatically.
    $targetTab = if ($status -like 'ABORTED*') { 1 } else { 0 }
    [void](Open-UndervoltyUiPreferred -TabIndex $targetTab -AllowBrowserFallback)
}
elseif ($status -eq 'PAUSED' -and $pauseReason -eq 'USER_LOGGED_IN') {
    # Session 0 safely auto-paused at CO=0 when the user logged in — open Tab 1 (Tune & Deepen) with Resume ready!
    [void](Open-UndervoltyUiPreferred -TabIndex 1 -AllowBrowserFallback)
}
else {
    # Active run in progress: verify whether background Undervolty-Resume (SYSTEM) is running OR just yielded on logon!
    try {
        $pwshExe = Resolve-PwshExecutable
        $runnerActive = $false
        $stateTransitioned = $false
        $latestStatus = $status
        for ($chk = 0; $chk -lt 16; $chk++) {
            $freshSt = Read-JsonShared -Path $statePath -AsHashtable
            if ($null -ne $freshSt) {
                $latestStatus = [string](Get-Prop $freshSt 'status' $latestStatus)
                if ($latestStatus -ne 'RUNNING') {
                    $stateTransitioned = $true
                    break
                }
            }
            $act = Get-ActiveRunInfo -Config $cfg
            if ($act.IsActive) {
                $runnerActive = $true
                break
            }
            Start-Sleep -Milliseconds 500
        }

        if ($stateTransitioned) {
            # Session 0 cleanly yielded (PAUSED on logon), completed, or aborted — never launch -ResumeOnly ambush!
            $tabAfter = if ($latestStatus -eq 'COMPLETED') { 0 } else { 1 }
            if ($latestStatus -ne 'RUNNING') {
                $updAfter = Convert-IsoUtcString (Get-Prop $freshSt 'updatedUtc' '')
                if (-not [string]::IsNullOrWhiteSpace($updAfter)) {
                    try { Set-Content -Path $shownFile -Value $updAfter -Encoding utf8NoBOM } catch {}
                }
            }
            [void](Open-UndervoltyUiPreferred -TabIndex $tabAfter -AllowBrowserFallback)
        }
        elseif ($runnerActive) {
            # Open native desktop GUI on Tab 1 (Tune & Deepen) — signals existing tray instance if already running!
            [void](Open-UndervoltyUiPreferred -TabIndex 1 -AllowWatchFallback)
        }
        else {
            # Self-healing fallback: background SYSTEM resume genuinely did not start and state is still RUNNING.
            # Prefer opening Undervolty GUI on Tab 1 so user sees status cleanly instead of silently triggering UAC if not desired,
            # or fall back to Show-Status.ps1 when GUI binary is unavailable.
            if ($hasGuiExe) {
                [void](Open-UndervoltyUiPreferred -TabIndex 1)
            }
            else {
                $orchScript = Join-Path $PSScriptRoot 'Start-OverclockFinder.ps1'
                if (Test-Path -Path $orchScript) {
                    Start-Process -FilePath $pwshExe -Verb RunAs `
                        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$orchScript`"", '-ResumeOnly') | Out-Null
                }
            }
        }
    } catch {}
}
exit 0

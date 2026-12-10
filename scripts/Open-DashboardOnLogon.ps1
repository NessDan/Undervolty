#Requires -Version 7.0
<#
.SYNOPSIS
    Interactive logon notifier for Undervolty (runs in the user's desktop session).
.DESCRIPTION
    Because crash-reboot recovery runs unattended as NT AUTHORITY\SYSTEM in Session 0,
    logging back into Windows after a crash reboot previously showed no visible window.
    This lightweight logon helper checks state\state.json and, if a run is actively
    RUNNING (or recently COMPLETED/ABORTED and not yet displayed), ensures the Live Web
    Dashboard is listening and opens http://localhost:8484 right in your browser.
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

$shouldOpen = $false
$reason = 'SKIP_IDLE'
if ($status -eq 'RUNNING' -and $ageHours -le 24.0) {
    $shouldOpen = $true
    $reason = 'OPEN_RUNNING'
}
elseif (($status -eq 'COMPLETED' -or $status -like 'ABORTED*') -and $ageHours -le 24.0 -and $lastShown -ne $updatedUtcStr) {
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

# Mark finished/aborted states as shown so subsequent logons don't keep popping the browser
if ($status -ne 'RUNNING' -and -not [string]::IsNullOrWhiteSpace($updatedUtcStr)) {
    try {
        New-Item -ItemType Directory -Force -Path $cfg.Paths.StateDir | Out-Null
        Set-Content -Path $shownFile -Value $updatedUtcStr -Encoding utf8NoBOM
    } catch {}
}

# Ensure Web Dashboard is listening on $Port before opening browser
if (-not (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 250)) {
    $pwshExe = Resolve-PwshExecutable
    $webScript = Join-Path $PSScriptRoot 'Start-WebDashboard.ps1'
    if (Test-Path -Path $webScript) {
        Start-Process -FilePath $pwshExe `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $webScript, '-Port', "$Port", '-NoBrowser') `
            -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Milliseconds 200
            if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200) { break }
        }
    }
}

try {
    Start-Process "http://localhost:$Port/"
} catch {}
exit 0

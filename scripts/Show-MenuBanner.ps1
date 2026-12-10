#Requires -Version 7.0
<#
.SYNOPSIS
    Fast status & LAN URL header helper for Run-Undervolty.bat.
#>
[CmdletBinding()]
param(
    [int]$Port = 8484,
    [string]$CheckResumableProfile = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')

$cfg = Get-UndervoltConfig
$statePath = $cfg.Paths.StateFile
$state = $null
$ageHours = 999.0
if (Test-Path -Path $statePath) {
    try {
        $state = Get-Content -Path $statePath -Raw | ConvertFrom-Json -AsHashtable
        $updStr = [string](Get-Prop $state 'updatedUtc' (Get-Prop $state 'startedUtc' ''))
        if (-not [string]::IsNullOrWhiteSpace($updStr)) {
            $dt = [DateTime]::Parse($updStr, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
            $ageHours = ([DateTime]::UtcNow - $dt.ToUniversalTime()).TotalHours
        }
    } catch { $state = $null }
}

# Mode 1: Fast check whether a resumable (<24h) run of the chosen profile exists (exit 0=resumable, exit 1=start fresh)
if (-not [string]::IsNullOrWhiteSpace($CheckResumableProfile)) {
    if ($null -ne $state) {
        $st = [string](Get-Prop $state 'status' '')
        $pr = [string](Get-Prop $state 'profileName' '')
        if (($st -eq 'RUNNING' -or $st -eq 'PAUSED') -and $pr -eq $CheckResumableProfile -and $ageHours -le 24.0) {
            exit 0
        }
    }
    exit 1
}

# Mode 2: Render concise live status + Local & LAN dashboard URLs inside Run-Undervolty.bat
$activeProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { ([string](Get-Prop $_ 'CommandLine' '')) -like '*Start-OverclockFinder.ps1*' })
$isRunningLive = ($activeProcs.Count -gt 0)
$webUp = Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200
$lanIp = Get-LocalLanIPv4

$statusLine = 'IDLE (Ready - pick a speed below; first run auto-installs prerequisites)'
$statusColor = 'Gray'
if ($null -ne $state) {
    $st = [string](Get-Prop $state 'status' 'IDLE')
    $pr = [string](Get-Prop $state 'profileName' '')
    $prog = Get-RunProgressSummary -State $state
    if ($isRunningLive) {
        $statusLine = "RUNNING LIVE ($pr - $($prog.PercentComplete)% | ETA: $($prog.EtaText) | $($prog.ActiveStageLabel))"
        $statusColor = 'Green'
    }
    elseif ($st -eq 'RUNNING' -and $ageHours -le 24.0) {
        $statusLine = "RECOVERABLE ($pr - $($prog.PercentComplete)% | Stopped/rebooted $([Math]::Round($ageHours * 60, 0))m ago - pick $pr to resume)"
        $statusColor = 'Yellow'
    }
    elseif ($st -eq 'PAUSED' -and $ageHours -le 24.0) {
        $statusLine = "PAUSED ($pr - $($prog.PercentComplete)% | Pick $pr to resume or start fresh)"
        $statusColor = 'Yellow'
    }
    elseif ($st -eq 'COMPLETED') {
        $statusLine = "COMPLETED ($pr - Press W to view interactive graphs & BIOS table!)"
        $statusColor = 'Cyan'
    }
    elseif ($st -like 'ABORTED*') {
        $statusLine = "ABORTED ($st - Press W for details, or pick a profile to start fresh)"
        $statusColor = 'Red'
    }
}

Write-Host "  Current Run : " -NoNewline -ForegroundColor White
Write-Host $statusLine -ForegroundColor $statusColor
$webTag = if ($webUp) { '(ONLINE)' } else { '(starts automatically with run or press W)' }
Write-Host "  This PC     : http://localhost:$Port  $webTag" -ForegroundColor Cyan
if (-not [string]::IsNullOrWhiteSpace($lanIp)) {
    Write-Host "  Same LAN    : http://${lanIp}:$Port  (Monitor from phone/laptop on same Wi-Fi)" -ForegroundColor Yellow
}
exit 0

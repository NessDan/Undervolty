#Requires -Version 7.0
<#
.SYNOPSIS
    Displays live progress of an active or completed undervolt-finder run and regenerates the HTML dashboard.
#>
[CmdletBinding()]
param(
    [switch]$OpenDashboard
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')

$cfg = Get-UndervoltConfig
if (-not (Test-Path $cfg.Paths.StateFile)) {
    Write-Host "No run state found yet at $($cfg.Paths.StateFile). Start a run with scripts\Start-OverclockFinder.ps1." -ForegroundColor Yellow
    exit 0
}

$state = Get-Content -Path $cfg.Paths.StateFile -Raw | ConvertFrom-Json -AsHashtable
$artifacts = Export-FinalArtifacts -Config $cfg -State $state

Write-Host ""
Write-Host "================ UNDERVOLT-FINDER STATUS ================" -ForegroundColor Cyan
$statusColor = if ($state.status -eq 'COMPLETED') { 'Green' } elseif ($state.status -like 'ABORTED*') { 'Red' } else { 'Yellow' }
Write-Host "Status        : $($state.status)" -ForegroundColor $statusColor
$abortReason = [string](Get-Prop $state 'abortReason' '')
if (-not [string]::IsNullOrWhiteSpace($abortReason)) {
    Write-Host "Abort Reason  : $abortReason" -ForegroundColor Red
}
Write-Host "Current Phase : $($state.currentPhase)" -ForegroundColor White
Write-Host "Profile       : $($state.profileName)" -ForegroundColor White
Write-Host "CPU           : $($state.hardware.cpuName)" -ForegroundColor Gray
Write-Host "Started (UTC) : $($state.startedUtc)" -ForegroundColor Gray
Write-Host "Updated (UTC) : $($state.updatedUtc)" -ForegroundColor Gray
Write-Host "Crashes Recov : $(@($state.crashHistory).Count)" -ForegroundColor Gray
Write-Host "Soak Elapsed  : $([Math]::Round(($state.soak.cleanSecondsElapsed ?? 0) / 3600.0, 2)) hours" -ForegroundColor Gray
if ($state.pboEnvelope) {
    Write-Host "PBO Envelope  : $($state.pboEnvelope.selectedName) (PPT=$($state.pboEnvelope.ppt)W, TDC=$($state.pboEnvelope.tdc)A, EDC=$($state.pboEnvelope.edc)A, FMax=$($state.pboEnvelope.fmaxMhz)MHz)" -ForegroundColor Cyan
}
Write-Host ""
Write-Host ("{0,-7} {1,6} {2,7} {3,7} {4,7} {5,9} {6,8} {7,12}" -f 'Core','Slot','Rough','Knee','Deep','Combined','Final','Crash/Err') -ForegroundColor Cyan
Write-Host ('-' * 70) -ForegroundColor DarkGray
for ($i = 0; $i -lt [int]$state.hardware.physicalCores; $i++) {
    $c = $state.cores["$i"]
    Write-Host ("Core {0,-2} {1,6} {2,7} {3,7} {4,7} {5,9} {6,8} {7,12}" -f `
        $i, $c.physicalSlot, `
        (Format-SignedCo $c.roughLimit), `
        (Format-SignedCo $c.perfKnee), `
        (Format-SignedCo $c.deepIsolatedLimit), `
        (Format-SignedCo $c.combinedLimit), `
        (Format-SignedCo $c.finalRecommendedCo), `
        "$($c.hardCrashes) / $($c.softErrors)")
}
Write-Host ""
Write-Host "Dashboard : $($artifacts.HtmlDashboard)" -ForegroundColor Green
Write-Host "Report    : $($artifacts.MarkdownReport)" -ForegroundColor Green

if ($OpenDashboard) {
    Start-Process $artifacts.HtmlDashboard
}

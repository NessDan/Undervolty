#Requires -Version 7.0
<#
.SYNOPSIS
    Manage strictly opt-in anonymous AM5 community analytics & check your CPU's Silicon Lottery Percentile.
.EXAMPLE
    .\scripts\Submit-Telemetry.ps1 -Preview
    .\scripts\Submit-Telemetry.ps1 -OptIn -SubmitNow
    .\scripts\Submit-Telemetry.ps1 -OptOut
    .\scripts\Submit-Telemetry.ps1 -PromptOnce
#>
[CmdletBinding()]
param(
    [switch]$Status,
    [switch]$Preview,
    [switch]$OptIn,
    [switch]$OptOut,
    [switch]$SubmitNow,
    [switch]$SyncSavedProfiles,
    [switch]$PromptOnce,
    [switch]$DryRun,
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')
. (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1')

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride

function Read-CurrentStateOrNull {
    if (-not (Test-Path -Path $cfg.Paths.StateFile)) { return $null }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($cfg.Paths.StateFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $raw = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        return ($raw | ConvertFrom-Json -AsHashtable)
    } catch { return $null }
}

function Show-SiliconLotteryBanner {
    param($Sl)
    if ($null -eq $Sl) { return }
    $pubStats = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
    Write-Host ""
    Write-Host "===========================================================================" -ForegroundColor Cyan
    Write-Host "  SILICON LOTTERY COMMUNITY RANKING" -ForegroundColor Yellow
    Write-Host "===========================================================================" -ForegroundColor Cyan
    Write-Host ("  Tier           : {0}" -f (Get-Prop $Sl 'tier' 'Unranked')) -ForegroundColor Green
    Write-Host ("  Percentile     : Top {0}% ({1}th percentile)" -f (Get-Prop $Sl 'topPercent' '?'), (Get-Prop $Sl 'percentile' '?')) -ForegroundColor Cyan
    Write-Host ("  Your Avg CO    : {0}  (Range: {1} to {2})" -f (Get-Prop $Sl 'yourAvgCo' '?'), (Get-Prop $Sl 'yourMinCo' '?'), (Get-Prop $Sl 'yourMaxCo' '?')) -ForegroundColor White
    Write-Host ("  Cohort Mean CO : {0}  |  Top 10% Threshold: {1}" -f (Get-Prop $Sl 'cohortMeanCo' '?'), (Get-Prop $Sl 'cohortTop10Co' (Get-Prop $Sl 'cohortP10Co' '?'))) -ForegroundColor Gray
    Write-Host ("  Cohort         : {0} (live chips: {1})" -f (Get-Prop $Sl 'cohortLabel' ''), (Get-Prop $Sl 'liveSampleCount' 0)) -ForegroundColor Gray
    Write-Host ("  Summary        : {0}" -f (Get-Prop $Sl 'summary' '')) -ForegroundColor White
    Write-Host ("  Public Stats   : {0}" -f $pubStats) -ForegroundColor Cyan
    Write-Host "===========================================================================" -ForegroundColor Cyan
}

# Mode 1: One-time friendly CLI opt-in prompt before first launch
if ($PromptOnce) {
    $consent = Get-TelemetryConsent -Config $cfg
    if ($consent.HasDecision) { exit 0 }

    Write-Host ""
    Write-Host "---------------------------------------------------------------------------" -ForegroundColor DarkCyan
    Write-Host "  [Optional] Unlock Your CPU's Silicon Lottery Percentile!" -ForegroundColor Yellow
    Write-Host "  Share 100% anonymous tuning stats (CPU model, per-core CO, stage temps)" -ForegroundColor Gray
    Write-Host "  when runs complete to see where your chip ranks vs the AM5 community." -ForegroundColor Gray
    Write-Host "  Zero usernames, hostnames, serials, file paths, or IPs are ever collected." -ForegroundColor Gray
    Write-Host "  (You can preview the exact JSON or opt out anytime via Menu Option S.)" -ForegroundColor DarkGray
    Write-Host "---------------------------------------------------------------------------" -ForegroundColor DarkCyan
    $ans = Read-Host "Opt in to anonymous stats & Silicon Lottery Ranking? (y/N)"
    if ($ans -imatch '^(y|yes)$') {
        Set-TelemetryConsent -Config $cfg -OptedIn $true -Source 'CLI-PromptOnce' | Out-Null
        Write-Host "[OK] Opted in! Your Silicon Lottery Percentile will appear in your final report." -ForegroundColor Green
    }
    else {
        Set-TelemetryConsent -Config $cfg -OptedIn $false -Source 'CLI-PromptOnce' | Out-Null
        Write-Host "[OK] Analytics disabled (nothing will ever be transmitted)." -ForegroundColor Gray
    }
    exit 0
}

if ($OptIn) {
    Set-TelemetryConsent -Config $cfg -OptedIn $true -Source 'CLI' | Out-Null
    Write-Host "[OK] Opted in to anonymous AM5 community analytics & Silicon Lottery Ranking." -ForegroundColor Green
}
elseif ($OptOut) {
    Set-TelemetryConsent -Config $cfg -OptedIn $false -Source 'CLI' | Out-Null
    Write-Host "[OK] Opted out. Undervolty will not send any telemetry." -ForegroundColor Yellow
    if (-not $Status -and -not $Preview) { exit 0 }
}

if ($Preview) {
    $st = Read-CurrentStateOrNull
    if ($null -eq $st) {
        Write-Host "No run state found yet at $($cfg.Paths.StateFile). Complete a tuning run first to preview its anonymous payload." -ForegroundColor Yellow
        exit 0
    }
    $payload = Build-AnonymousTelemetryPayload -Config $cfg -State $st
    Write-Host "=== Exact Anonymous Telemetry Payload (Verified Zero PII) ===" -ForegroundColor Cyan
    Write-Host ($payload | ConvertTo-Json -Depth 8)
    exit 0
}

if ($SyncSavedProfiles) {
    $consent = Get-TelemetryConsent -Config $cfg
    if (-not $consent.OptedIn) {
        Write-Host "[WARN] You are currently opted out. Re-run with -OptIn -SyncSavedProfiles to opt in and sync your saved profiles." -ForegroundColor Yellow
        exit 1
    }
    Write-Host "Syncing saved completed profiles (multi-BCLK knots) to $($cfg.Telemetry.endpointUrl)..." -ForegroundColor Cyan
    $syncRes = Sync-SavedProfilesToLeaderboard -Config $cfg -DryRun:$DryRun
    foreach ($r in @($syncRes.Results)) {
        $sl = $r.SiliconLottery
        $tierStr = if ($null -ne $sl) {
            $vfT = [string](Get-Prop $sl 'vfTier' '')
            if (-not [string]::IsNullOrWhiteSpace($vfT)) { "$($sl.tier) -> $vfT (Top $($sl.topPercent)%)" } else { "$($sl.tier) (Top $($sl.topPercent)%)" }
        } else { $r.Reason }
        $col = if ($r.Ok) { 'Green' } else { 'Yellow' }
        Write-Host ("  [{0}] {1,-10} | BCLK {2,5:F1} MHz | Peak {3,4} MHz | CO {4,6} | {5}" -f $(if ($r.Ok) { 'OK' } else { 'WARN' }), $r.BclkMode, [double]$r.BclkMhz, $(if ($null -ne $r.PeakFmaxMhz) { $r.PeakFmaxMhz } else { '—' }), $(if ($null -ne $r.AvgFinalCo) { $r.AvgFinalCo } else { '—' }), $tierStr) -ForegroundColor $col
    }
    Write-Host ("`nSync complete: {0} submitted, {1} deduplicated/skipped, {2} failed (state.json untouched)." -f $syncRes.Submitted, $syncRes.Skipped, $syncRes.Failed) -ForegroundColor $(if ($syncRes.Failed -eq 0) { 'Green' } else { 'Yellow' })
    if ($syncRes.Failed -gt 0) { exit 1 }
    exit 0
}

if ($SubmitNow) {
    $st = Read-CurrentStateOrNull
    if ($null -eq $st) {
        Write-Host "[WARN] No saved run found at $($cfg.Paths.StateFile)." -ForegroundColor Yellow
        exit 1
    }
    $consent = Get-TelemetryConsent -Config $cfg
    if (-not $consent.OptedIn) {
        Write-Host "[WARN] You are currently opted out. Re-run with -OptIn -SubmitNow to opt in and check your rank." -ForegroundColor Yellow
        exit 1
    }
    Write-Host "Submitting anonymous tuning stats to $($cfg.Telemetry.endpointUrl)..." -ForegroundColor Cyan
    $res = Send-UndervoltyTelemetry -Config $cfg -State $st -DryRun:$DryRun
    if ($res.Ok) {
        if (-not $DryRun) {
            try { Export-FinalArtifacts -Config $cfg -State $st | Out-Null } catch {}
        }
        Show-SiliconLotteryBanner -Sl $res.SiliconLottery
        exit 0
    }
    else {
        Write-Host "[WARN] Could not submit telemetry: $($res.Reason)" -ForegroundColor Yellow
        exit 1
    }
}

if ($Status) {
    $consent = Get-TelemetryConsent -Config $cfg
    $st = Read-CurrentStateOrNull
    Write-Host "Telemetry Consent : $(if ($consent.OptedIn) { 'OPTED IN' } elseif ($consent.HasDecision) { 'OPTED OUT' } else { 'NOT SET (Disabled by default)' })" -ForegroundColor $(if ($consent.OptedIn) { 'Green' } else { 'Yellow' })
    Write-Host "Endpoint          : $($cfg.Telemetry.endpointUrl)" -ForegroundColor Gray
    if ($null -ne $st -and $null -ne (Get-Prop $st 'siliconLottery' $null)) {
        Show-SiliconLotteryBanner -Sl $st['siliconLottery']
    }
    exit 0
}

# Default interactive menu (invoked by Option S in Run-Undervolty.bat)
while ($true) {
    Clear-Host
    $consent = Get-TelemetryConsent -Config $cfg
    $st = Read-CurrentStateOrNull
    $sl = if ($null -ne $st) { Get-Prop $st 'siliconLottery' $null } else { $null }
    $stStatus = if ($null -ne $st) { [string](Get-Prop $st 'status' '') } else { 'NONE' }
    $stProf = if ($null -ne $st) { [string](Get-Prop $st 'profileName' '') } else { '' }

    $pubStatsUrl = [string](Get-Prop $cfg.Telemetry 'publicStatsUrl' 'https://undervolty-api.undervolty.workers.dev/stats')
    Write-Host "===========================================================================" -ForegroundColor Cyan
    Write-Host "  Undervolty  --  Silicon Lottery Rank & Opt-In Anonymous Analytics" -ForegroundColor Cyan
    Write-Host "===========================================================================" -ForegroundColor Cyan
    Write-Host "  Privacy : Strictly opt-in. Zero usernames, hostnames, serials, paths, or IPs." -ForegroundColor Gray
    Write-Host "  Public  : $pubStatsUrl" -ForegroundColor Cyan
    Write-Host "  API     : $($cfg.Telemetry.endpointUrl)" -ForegroundColor DarkGray
    Write-Host "  Status  : " -NoNewline -ForegroundColor White
    if ($consent.OptedIn) {
        Write-Host "OPTED IN (decided $($consent.DecidedUtc))" -ForegroundColor Green
    } elseif ($consent.HasDecision) {
        Write-Host "OPTED OUT (nothing transmitted)" -ForegroundColor Yellow
    } else {
        Write-Host "NOT SET (disabled by default until you opt in)" -ForegroundColor Yellow
    }
    if ($null -ne $sl) {
        Show-SiliconLotteryBanner -Sl $sl
    }
    Write-Host ""
    Write-Host "  1) Preview exact anonymous JSON that would be sent" -ForegroundColor White
    if ($stStatus -eq 'COMPLETED') {
        Write-Host "  2) Opt-In & Check My Silicon Lottery Rank NOW (for completed $stProf run)" -ForegroundColor Green
    } else {
        Write-Host "  2) Opt-In for future completed runs" -ForegroundColor Green
    }
    Write-Host "  3) Opt-Out / Disable analytics completely" -ForegroundColor Yellow
    Write-Host "  4) Open Public AM5 Community Stats Page in Browser" -ForegroundColor Cyan
    Write-Host "  5) Sync all saved completed profiles (multi-BCLK knots) to community leaderboard" -ForegroundColor Cyan
    Write-Host "  B) Back to Main Menu" -ForegroundColor Gray
    Write-Host ""
    $pick = Read-Host "Select an option"

    switch ($pick.ToUpperInvariant()) {
        '1' {
            Write-Host ""
            if ($null -eq $st) {
                Write-Host "No run state found yet. Complete a tuning run first to preview its anonymous payload." -ForegroundColor Yellow
            } else {
                $p = Build-AnonymousTelemetryPayload -Config $cfg -State $st
                Write-Host ($p | ConvertTo-Json -Depth 8) -ForegroundColor Gray
            }
            Write-Host ""
            Read-Host "Press Enter to continue" | Out-Null
        }
        '2' {
            Set-TelemetryConsent -Config $cfg -OptedIn $true -Source 'CLI-Menu' | Out-Null
            Write-Host "[OK] Opted in!" -ForegroundColor Green
            if ($null -ne $st -and $stStatus -eq 'COMPLETED' -and (-not [bool](Get-Prop $st 'simulated' $false))) {
                try {
                    Write-Host "Submitting anonymous stats and fetching your Silicon Lottery Percentile..." -ForegroundColor Cyan
                    $res = Send-UndervoltyTelemetry -Config $cfg -State $st
                    if ($res.Ok) {
                        Export-FinalArtifacts -Config $cfg -State $st | Out-Null
                        Show-SiliconLotteryBanner -Sl $res.SiliconLottery
                        Write-Host "Updated reports\dashboard.html and reports\FINAL_REPORT.md with your Silicon Lottery card!" -ForegroundColor Green
                    } else {
                        Write-Host "[WARN] Submission skipped/failed: $($res.Reason)" -ForegroundColor Yellow
                    }
                }
                catch {
                    Write-Host "[WARN] Could not reach telemetry API right now: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
            Read-Host "Press Enter to continue" | Out-Null
        }
        '3' {
            Set-TelemetryConsent -Config $cfg -OptedIn $false -Source 'CLI-Menu' | Out-Null
            Write-Host "[OK] Opted out. Undervolty will not transmit any telemetry." -ForegroundColor Yellow
            Read-Host "Press Enter to continue" | Out-Null
        }
        '4' {
            $openUrl = $pubStatsUrl
            if ($null -ne $st -and $null -ne (Get-Prop $st 'hardware' $null)) {
                $cpuQ = [string](Get-Prop $st.hardware 'cpuName' '')
                if (-not [string]::IsNullOrWhiteSpace($cpuQ)) {
                    $openUrl = "${pubStatsUrl}?cpu=$([System.Uri]::EscapeDataString($cpuQ))"
                }
            }
            Write-Host "Opening $openUrl ..." -ForegroundColor Cyan
            try { Start-Process $openUrl } catch { Write-Host "Open in browser: $openUrl" -ForegroundColor Yellow }
            Read-Host "Press Enter to continue" | Out-Null
        }
        '5' {
            $consentNow = Get-TelemetryConsent -Config $cfg
            if (-not $consentNow.OptedIn) {
                Set-TelemetryConsent -Config $cfg -OptedIn $true -Source 'CLI-Menu-SyncProfiles' | Out-Null
                Write-Host "[OK] Opted in!" -ForegroundColor Green
            }
            try {
                Write-Host "Syncing all saved completed profiles (multi-BCLK knots) without modifying state.json..." -ForegroundColor Cyan
                $syncRes = Sync-SavedProfilesToLeaderboard -Config $cfg
                foreach ($r in @($syncRes.Results)) {
                    Write-Host ("  [{0}] {1} ({2:F1} MHz, CO {3}) -> {4}" -f $(if ($r.Ok) { 'OK' } else { 'WARN' }), $r.ProfileLabel, [double]$r.BclkMhz, $r.AvgFinalCo, $r.Reason) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Yellow' })
                }
                Write-Host ("Done: {0} synced, {1} skipped, {2} failed." -f $syncRes.Submitted, $syncRes.Skipped, $syncRes.Failed) -ForegroundColor Green
            }
            catch {
                Write-Host "[WARN] Profile sync failed: $($_.Exception.Message)" -ForegroundColor Yellow
            }
            Read-Host "Press Enter to continue" | Out-Null
        }
        'B' { exit 0 }
        'Q' { exit 0 }
    }
}

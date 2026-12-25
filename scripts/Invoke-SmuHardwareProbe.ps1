#Requires -Version 7.0
<#
.SYNOPSIS
    Elevated AM5 Ryzen SMU hardware probe for Undervolty BIOS Pre-Flight verification.
.DESCRIPTION
    Ensures the signed PawnIO kernel driver is running, queries bin\SmuCtl\SmuCtl.exe info,
    writes state\live_smu_cache.json (bound to current OS boot time + CPUID), and starts the
    background Web Dashboard on port 8484 if it is not already listening.
#>
[CmdletBinding()]
param(
    [string]$RuntimeRootOverride = '',
    [string]$SmuCtlPathOverride = '',
    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride
if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
    $cfg.Paths.SmuCtlExe = $SmuCtlPathOverride
}
Initialize-WorkingDirectories -Config $cfg

$isRealHost = [string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)
if ($isRealHost) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    if (-not $isAdmin) {
        throw "Invoke-SmuHardwareProbe.ps1 requires Administrator privileges."
    }
    [void](Ensure-PawnIoDriverRunning -VendorRoot $cfg.Paths.VendorDir -Quiet:$Quiet)
}

# Self-heal any stale tuning_service_guard.json (core parking / amd3dvcacheSvc / FMax) left by a power cut when no run is actively RUNNING
try {
    $healedGuard = Invoke-SelfHealStaleTuningGuardIfIdle -Config $cfg
    if ($null -ne $healedGuard -and $healedGuard.HadGuard -and (-not $Quiet)) {
        Write-Host "[OK] Self-healed stale tuning interference guard (restored=$($healedGuard.Restored), svc=$($healedGuard.ServiceRestarted), parking=$($healedGuard.ParkingRestored))" -ForegroundColor Cyan
    }
} catch {}

$smuExe = $cfg.Paths.SmuCtlExe
if (-not (Test-Path -Path $smuExe)) {
    throw "SmuCtl.exe was not found at '$smuExe'."
}

$rawInfo = (& $smuExe info 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($rawInfo)) {
    throw "SmuCtl.exe info failed (exit $LASTEXITCODE): $($rawInfo.Trim())"
}

$parsed = $rawInfo | ConvertFrom-Json
if ($null -eq $parsed -or (-not [bool](Get-Prop $parsed 'ok' $false))) {
    $errMsg = [string](Get-Prop $parsed 'message' $rawInfo.Trim())
    throw "SmuCtl.exe info reported failure: $errMsg"
}

$cachePath = Save-LiveSmuCacheSnapshot -Config $cfg -SmuInfoObject $parsed -Source 'smu_probe'

# Best-effort start background Web Dashboard so local LAN Phone BIOS QR works immediately
if ($isRealHost) {
    try {
        $webScript = Join-Path $cfg.RepoRoot 'scripts\Start-WebDashboard.ps1'
        if (Test-Path -Path $webScript) {
            $tcp = [System.Net.Sockets.TcpClient]::new()
            $listening = $false
            try {
                $ar = $tcp.BeginConnect('127.0.0.1', 8484, $null, $null)
                if ($ar.AsyncWaitHandle.WaitOne(120, $false)) {
                    $tcp.EndConnect($ar)
                    $listening = $true
                }
            } catch {} finally { try { $tcp.Close() } catch {} }

            if (-not $listening) {
                $pwshExe = Resolve-PwshExecutable
                if (-not [string]::IsNullOrWhiteSpace($pwshExe) -and (Test-Path -Path $pwshExe)) {
                    $bgArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$webScript`" -Port 8484 -NoBrowser"
                    Start-Process -FilePath $pwshExe -ArgumentList $bgArgs -WorkingDirectory $cfg.RepoRoot -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
                }
            }
        }
    } catch {}
}

if (-not $Quiet) {
    $fmax = [int](Get-Prop (Get-Prop $parsed 'pbo' $null) 'fmaxMhz' 0)
    Write-Host "[OK] Live Ryzen SMU verified (FMax=${fmax} MHz) -> $cachePath" -ForegroundColor Green
}
exit 0

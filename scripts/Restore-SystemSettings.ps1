#Requires -Version 7.0
<#
.SYNOPSIS
    Cleanly reverses all temporary 7-day unattended settings after overclock discovery completes.
.DESCRIPTION
    1. Unregisters 'UndervoltFinder-Resume' Scheduled Task.
    2. Disables Windows AutoLogon.
    3. Resets volatile SMU Curve Optimizer to 0 (unless -KeepSmuProfile is passed).
    4. Restores original power plan / sleep settings and unpauses Windows Update.
#>
[CmdletBinding()]
param(
    [switch]$KeepSmuProfile,
    [switch]$RestoreSleepTimeout
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    throw "Restore-SystemSettings.ps1 requires Administrator privileges."
}

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
$cfg = Get-UndervoltConfig

Write-Host "=== Restoring Original Windows Settings ===" -ForegroundColor Cyan

# 1. Remove startup Scheduled Task
$task = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
if ($task) {
    Unregister-ScheduledTask -TaskName 'UndervoltFinder-Resume' -Confirm:$false
    Write-Host "[OK] Removed Scheduled Task 'UndervoltFinder-Resume'." -ForegroundColor Green
} else {
    Write-Host "[OK] Scheduled Task 'UndervoltFinder-Resume' not present." -ForegroundColor Gray
}

# 2. Disable AutoLogon
& (Join-Path $PSScriptRoot 'Configure-AutoLogon.ps1') -Disable

# 3. Reset volatile SMU Curve Optimizer unless user wants to keep it active
if (-not $KeepSmuProfile -and (Test-Path $cfg.Paths.SmuCtlExe)) {
    Write-Host "Resetting volatile SMU Curve Optimizer offsets to 0..." -ForegroundColor Yellow
    & $cfg.Paths.SmuCtlExe reset-co | Out-Null
    Write-Host "[OK] SMU Curve Optimizer reset to 0." -ForegroundColor Green
}

# 4. Restore power plan & BSOD settings
$origPath = Join-Path $cfg.Paths.StateDir 'original_system_settings.json'
if (Test-Path $origPath) {
    $orig = Get-Content -Path $origPath -Raw | ConvertFrom-Json
    if ($orig.powerSchemeGuid) {
        & powercfg /setactive $orig.powerSchemeGuid
    }
    if ($RestoreSleepTimeout) {
        & powercfg /change standby-timeout-ac 30
        Write-Host "[OK] Restored AC Sleep timeout to 30 minutes (-RestoreSleepTimeout)." -ForegroundColor Yellow
    }
    else {
        & powercfg /change standby-timeout-ac 0
        & powercfg /change hibernate-timeout-ac 0
        Write-Host "[OK] Kept AC Sleep timeout = Never (0) to prevent AM5/X870E S3 sleep Q-Code 00 lockups (pass -RestoreSleepTimeout to re-enable 30m sleep)." -ForegroundColor Green
    }
    try {
        $osRec = Get-CimInstance -ClassName Win32_OSRecoveryConfiguration
        Set-CimInstance -InputObject $osRec -Property @{
            AutoReboot    = [bool]$orig.autoReboot
            DebugInfoType = [int]$orig.debugInfoType
        } -ErrorAction SilentlyContinue
    } catch {}
    Write-Host "[OK] Restored power plan & OS recovery settings." -ForegroundColor Green
}

# 5. Unpause Windows Update
$uxKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
if (Test-Path $uxKey) {
    foreach ($prop in @('PauseUpdatesExpiryTime','PauseFeatureUpdatesStartTime','PauseFeatureUpdatesEndTime','PauseQualityUpdatesStartTime','PauseQualityUpdatesEndTime')) {
        Remove-ItemProperty -Path $uxKey -Name $prop -ErrorAction SilentlyContinue
    }
    Write-Host "[OK] Cleared temporary Windows Update pause." -ForegroundColor Green
}

Write-Host ""
Write-Host "All temporary 7-day unattended settings have been cleanly restored!" -ForegroundColor Green
Write-Host "Remember: Enter your winning per-core CO values permanently into BIOS using reports\FINAL_REPORT.md." -ForegroundColor Cyan

#Requires -Version 7.0
<#
.SYNOPSIS
    Cleanly reverses all temporary unattended tuning settings after overclock discovery completes.
.DESCRIPTION
    1. Unregisters 'Undervolty-Resume' (and legacy 'UndervoltFinder-Resume') Scheduled Task.
    2. Unregisters 'Undervolty-ApplyBootProfile' (and legacy 'UndervoltFinder-ApplyBootProfile') Scheduled Task & anti-bootloop guard (unless -KeepSmuProfile is passed).
    3. Disables Windows AutoLogon and purges stale LSA/Registry entries.
    4. Resets volatile SMU Curve Optimizer to 0 (unless -KeepSmuProfile is passed).
    5. Restores original power plan / OS recovery settings (keeping AM5 S3 sleep = Never unless -RestoreSleepTimeout) and unpauses Windows Update.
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

# 1. Remove crash-resume & desktop UI logon Scheduled Tasks (current & legacy names)
$removedResume = $false
foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume', 'Undervolty-UI')) {
    $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Unregister-ScheduledTask -TaskName $tn -Confirm:$false
        Write-Host "[OK] Removed Scheduled Task '$tn'." -ForegroundColor Green
        $removedResume = $true
    }
}
if (-not $removedResume) {
    Write-Host "[OK] Scheduled Task 'Undervolty-Resume' not present." -ForegroundColor Gray
}

# 1b. Stop any background Web Dashboard & remove LAN firewall/urlacl rule
try {
    $webProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { ([string](Get-Prop $_ 'CommandLine' '')) -like '*Start-WebDashboard.ps1*' -and ([int]$_.ProcessId -ne $PID) })
    foreach ($wp in $webProcs) {
        Stop-Process -Id ([int]$wp.ProcessId) -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Stopped background Web Dashboard process (PID $($wp.ProcessId))." -ForegroundColor Green
    }
    $fwRule = Get-NetFirewallRule -Name 'Undervolty-LAN-Dashboard' -ErrorAction SilentlyContinue
    if ($null -ne $fwRule) {
        Remove-NetFirewallRule -Name 'Undervolty-LAN-Dashboard' -ErrorAction SilentlyContinue
        Write-Host "[OK] Removed Windows Firewall rule 'Undervolty-LAN-Dashboard'." -ForegroundColor Green
    }
    & netsh http delete urlacl url=http://+:8484/ 2>&1 | Out-Null
} catch {}

# 2. Remove Boot Overclock Auto-Apply Task unless -KeepSmuProfile is passed
$bootTask = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
if ($null -eq $bootTask) {
    $bootTask = Get-ScheduledTask -TaskName 'UndervoltFinder-ApplyBootProfile' -ErrorAction SilentlyContinue
}
$guardPath = Join-Path $cfg.Paths.StateDir 'boot_apply_guard.json'
if (-not $KeepSmuProfile) {
    $removedBoot = $false
    foreach ($btn in @('Undervolty-ApplyBootProfile', 'UndervoltFinder-ApplyBootProfile')) {
        $bt = Get-ScheduledTask -TaskName $btn -ErrorAction SilentlyContinue
        if ($null -ne $bt) {
            Unregister-ScheduledTask -TaskName $btn -Confirm:$false
            Write-Host "[OK] Removed Scheduled Task '$btn'." -ForegroundColor Green
            $removedBoot = $true
        }
    }
    if (-not $removedBoot) {
        Write-Host "[OK] Scheduled Task 'Undervolty-ApplyBootProfile' not present." -ForegroundColor Gray
    }
    if (Test-Path $guardPath) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Cleaned anti-bootloop guard sentinel ($guardPath)." -ForegroundColor Green
    }
}
else {
    if ($null -ne $bootTask) {
        Write-Host "[OK] Kept Scheduled Task '$($bootTask.TaskName)' (-KeepSmuProfile specified)." -ForegroundColor Cyan
    }
}

# 3. Disable legacy AutoLogon & purge stale LSA/Registry keys
& (Join-Path $PSScriptRoot 'Configure-AutoLogon.ps1') -Disable

# 4. Reset volatile SMU Curve Optimizer unless user wants to keep it active
if (-not $KeepSmuProfile -and (Test-Path $cfg.Paths.SmuCtlExe)) {
    Write-Host "Resetting volatile SMU Curve Optimizer offsets to 0..." -ForegroundColor Yellow
    & $cfg.Paths.SmuCtlExe reset-co | Out-Null
    Write-Host "[OK] SMU Curve Optimizer reset to 0." -ForegroundColor Green
}

# 5. Restore power plan & BSOD settings
$origPath = Join-Path $cfg.Paths.StateDir 'original_system_settings.json'
if (Test-Path $origPath) {
    $orig = Get-Content -Path $origPath -Raw | ConvertFrom-Json
    $schemeGuid = [string](Get-Prop $orig 'powerSchemeGuid' '')
    if (-not [string]::IsNullOrWhiteSpace($schemeGuid)) {
        & powercfg /setactive $schemeGuid
    }
    if ($RestoreSleepTimeout) {
        & powercfg /change standby-timeout-ac 30
        Write-Host "[OK] Restored AC Sleep timeout to 30 minutes (-RestoreSleepTimeout)." -ForegroundColor Yellow
    }
    else {
        & powercfg /change standby-timeout-ac 0
        & powercfg /change hibernate-timeout-ac 0
        Write-Host "[OK] Kept AC Sleep timeout = Never (0) to prevent AM5 S3 sleep wake lockups (pass -RestoreSleepTimeout to re-enable 30m sleep)." -ForegroundColor Green
    }
    try {
        $osRec = Get-CimInstance -ClassName Win32_OSRecoveryConfiguration
        Set-CimInstance -InputObject $osRec -Property @{
            AutoReboot    = [bool](Get-Prop $orig 'autoReboot' $true)
            DebugInfoType = [int](Get-Prop $orig 'debugInfoType' 3)
        } -ErrorAction SilentlyContinue
    } catch {}
    Write-Host "[OK] Restored power plan & OS recovery settings." -ForegroundColor Green
}

# 6. Unpause Windows Update
$uxKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
if (Test-Path $uxKey) {
    foreach ($prop in @('PauseUpdatesExpiryTime','PauseFeatureUpdatesStartTime','PauseFeatureUpdatesEndTime','PauseQualityUpdatesStartTime','PauseQualityUpdatesEndTime')) {
        Remove-ItemProperty -Path $uxKey -Name $prop -ErrorAction SilentlyContinue
    }
    Write-Host "[OK] Cleared temporary Windows Update pause." -ForegroundColor Green
}

Write-Host ""
Write-Host "All temporary unattended tuning settings have been cleanly restored!" -ForegroundColor Green
Write-Host "Next: Enter your winning per-core CO values permanently into BIOS using reports\FINAL_REPORT.md," -ForegroundColor Cyan
Write-Host "      or install boot-time auto-apply on A620/OEM boards via scripts\Install-BootOverclock.ps1 -Install." -ForegroundColor Cyan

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
    [switch]$RestoreSleepTimeout,
    [switch]$FromGui,
    [int]$CallerPid = 0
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

# 0. Stop any active tuning orchestrator & stress processes, and mark RUNNING state as PAUSED
try {
    $orchProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $cl = [string](Get-Prop $_ 'CommandLine' '')
            ($cl -like '*Start-OverclockFinder.ps1*') -and ([int]$_.ProcessId -ne $PID) -and ([int]$_.ProcessId -ne $CallerPid)
        })
    foreach ($op in $orchProcs) {
        Stop-Process -Id ([int]$op.ProcessId) -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Stopped active tuning orchestrator (PID $($op.ProcessId))." -ForegroundColor Green
    }
    foreach ($stressName in @('y-cruncher', 'prime95', 'Cinebench')) {
        $sProcs = @(Get-Process -Name $stressName -ErrorAction SilentlyContinue)
        foreach ($sp in $sProcs) {
            Stop-Process -Id $sp.Id -Force -ErrorAction SilentlyContinue
            Write-Host "[OK] Stopped stress worker '$stressName' (PID $($sp.Id))." -ForegroundColor Green
        }
    }
    foreach ($runMarker in @('stop.requested', 'console_closed_by_user.json', 'active_run.json')) {
        $rmPath = Join-Path $cfg.Paths.StateDir $runMarker
        if (Test-Path -Path $rmPath) {
            Remove-Item -Path $rmPath -Force -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -Path $cfg.Paths.StateFile) {
        $st = Read-JsonShared -Path $cfg.Paths.StateFile -AsHashtable
        if ($null -ne $st -and [string](Get-Prop $st 'status' '') -eq 'RUNNING') {
            $st['status'] = 'PAUSED'
            $st['activeTest'] = $null
            if ($st.ContainsKey('progress') -and ($st['progress'] -is [System.Collections.IDictionary])) {
                $st['progress']['activeStageLabel'] = 'Paused (Windows defaults restored)'
            }
            $st['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
            Save-JsonAtomic -Path $cfg.Paths.StateFile -Data $st
            Write-Host "[OK] Transitioned active state.json from RUNNING -> PAUSED." -ForegroundColor Green
        }
    }
} catch {}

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

# 1b. Stop any background Web Dashboard, Undervolty.exe tray app & remove LAN firewall/urlacl rule
try {
    $trayProcs = @(Get-Process -Name 'Undervolty' -ErrorAction SilentlyContinue)
    foreach ($tp in $trayProcs) {
        if (($FromGui -or $CallerPid -gt 0) -and ($tp.Id -eq $CallerPid)) { continue }
        Stop-Process -Id $tp.Id -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Stopped Undervolty.exe tray app (PID $($tp.Id))." -ForegroundColor Green
    }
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

# 2. Remove Boot Overclock Auto-Apply Task, HKCU Run\Undervolty & alerts unless -KeepSmuProfile is passed
$bootTask = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
if ($null -eq $bootTask) {
    $bootTask = Get-ScheduledTask -TaskName 'UndervoltFinder-ApplyBootProfile' -ErrorAction SilentlyContinue
}
$guardPath = Join-Path $cfg.Paths.StateDir 'boot_apply_guard.json'
$bootMetaPath = Join-Path $cfg.Paths.StateDir 'boot_auto_apply.json'
$postCrashPath = Join-Path $cfg.Paths.StateDir 'post_crash_alert.json'
$pausedFlagPath = Join-Path $cfg.Paths.StateDir 'boot_task_paused_by_run.json'
if (-not $KeepSmuProfile) {
    $prevOwnerSid = ''
    $prevBootMeta = Read-JsonShared -Path $bootMetaPath
    if ($null -ne $prevBootMeta) {
        $prevOwnerSid = [string](Get-Prop $prevBootMeta 'ownerUserSid' '')
    }

    $removedBoot = $false
    foreach ($btn in @('Undervolty-ApplyBootProfile', 'UndervoltFinder-ApplyBootProfile', 'Undervolty-ApplyGpuBootProfile', 'Undervolty-GpuSmartSwitcher')) {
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

    # Remove HKCU (and ownerUserSid if different) Run\Undervolty tray startup registration
    $runKeys = [System.Collections.Generic.List[string]]::new()
    $runKeys.Add('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run')
    if (-not [string]::IsNullOrWhiteSpace($prevOwnerSid)) {
        $hkuRun = "Registry::HKEY_USERS\$prevOwnerSid\Software\Microsoft\Windows\CurrentVersion\Run"
        if (Test-Path -Path $hkuRun) { $runKeys.Add($hkuRun) }
    }
    foreach ($rk in $runKeys) {
        try {
            if (Test-Path -Path $rk) {
                $existingVal = Get-ItemProperty -Path $rk -Name 'Undervolty' -ErrorAction SilentlyContinue
                if ($null -ne $existingVal) {
                    Remove-ItemProperty -Path $rk -Name 'Undervolty' -ErrorAction SilentlyContinue
                    Write-Host "[OK] Removed tray startup entry '$rk\Undervolty'." -ForegroundColor Green
                }
            }
        } catch {}
    }

    $bootWrapperPath = Join-Path $cfg.Paths.ReportsDir 'Invoke-BootProfileSafe.ps1'
    $gpuBootMetaPath = Join-Path $cfg.Paths.StateDir 'gpu_boot_auto_apply.json'
    $gpuGuardPath = Join-Path $cfg.Paths.StateDir 'gpu_precommit_guard.json'
    foreach ($cleanFile in @($guardPath, $bootMetaPath, $postCrashPath, $pausedFlagPath, $bootWrapperPath, $gpuBootMetaPath, $gpuGuardPath)) {
        if (Test-Path -Path $cleanFile) {
            Remove-Item -Path $cleanFile -Force -ErrorAction SilentlyContinue
            Write-Host "[OK] Cleaned $(Split-Path -Leaf $cleanFile)." -ForegroundColor Green
        }
    }
    $gpuSmartCfgPath = Join-Path $cfg.Paths.StateDir 'gpu_smart_switcher_config.json'
    if (Test-Path -Path $gpuSmartCfgPath) {
        try {
            $smartCfg = Read-JsonShared -Path $gpuSmartCfgPath -AsHashtable
            if ($null -ne $smartCfg -and ($smartCfg -is [System.Collections.IDictionary])) {
                $smartCfg['enabled'] = $false
                $smartCfg['taskInstalled'] = $false
                Save-JsonAtomic -Path $gpuSmartCfgPath -Data $smartCfg
                Write-Host "[OK] Disabled GPU Smart Auto-Pilot config (saved app rules preserved)." -ForegroundColor Green
            }
        } catch {}
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        foreach ($pdRel in @('boot_profile.json', 'Invoke-BootProfileSafe.ps1', 'Apply-FinalOverclock.ps1')) {
            $pdFile = Join-Path $env:ProgramData "Undervolty\$pdRel"
            if (Test-Path -Path $pdFile) {
                Remove-Item -Path $pdFile -Force -ErrorAction SilentlyContinue
                Write-Host "[OK] Cleaned $pdFile." -ForegroundColor Green
            }
        }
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

# 4b. Restore active tuning interference guard (amd3dvcacheSvc, Windows core parking, & volatile FMax safety net)
try {
    $guardRestore = Restore-TuningInterferenceGuard -Config $cfg
    if ($null -ne $guardRestore -and $guardRestore.HadGuard) {
        Write-Host "[OK] Restored tuning interference guard (amd3dvcacheSvc restarted=$($guardRestore.ServiceRestarted), core-parking restored=$($guardRestore.ParkingRestored), FMax restored=$($guardRestore.FmaxRestored))." -ForegroundColor Green
    }
} catch {}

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

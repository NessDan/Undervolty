#Requires -Version 7.0
<#
.SYNOPSIS
    One-time elevated environment setup for undervolt-finder on AMD Ryzen AM5 (Phoenix / 8400F).
.DESCRIPTION
    1. Installs PawnIO signed kernel driver (via winget or official GitHub release).
    2. Downloads ZenStates-Core v1.93.768 and builds bin\SmuCtl\SmuCtl.exe.
    3. Stages y-cruncher & Prime95 into vendor\ (reusing existing Downloads copy or fetching CoreCycler v0.11.0.3).
    4. Creates a Windows System Restore Point before any overclocking.
    5. Saves current power/update settings and configures unattended crash-reboot settings.
    6. Registers the elevated Logon Scheduled Task 'UndervoltFinder-Resume'.
    7. Runs SmuCtl.exe selftest --safe-write to verify hardware SMU control & readback.
#>
[CmdletBinding()]
param(
    [ValidateSet('Quick', 'Overnight', 'FullWeek')]
    [string]$Profile = 'FullWeek',
    [switch]$SkipRestorePoint,
    [switch]$SkipStartupTask,
    [switch]$SkipPawnIO,
    [switch]$AutoElevate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    if ($AutoElevate) {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Profile', $Profile)
        if ($SkipRestorePoint) { $argList += '-SkipRestorePoint' }
        if ($SkipStartupTask) { $argList += '-SkipStartupTask' }
        if ($SkipPawnIO) { $argList += '-SkipPawnIO' }
        Write-Host "Requesting Administrator elevation (UAC)..." -ForegroundColor Yellow
        Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -Verb RunAs -Wait
        exit 0
    }
    throw "Setup-Environment.ps1 requires Administrator privileges. Re-run in an elevated terminal or pass -AutoElevate."
}

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
$cfg = Get-UndervoltConfig -ProfileName $Profile
Initialize-WorkingDirectories -Config $cfg
$root = $cfg.RepoRoot

Write-Host "=== undervolt-finder Environment Setup ===" -ForegroundColor Cyan

# 1. Install PawnIO signed kernel driver
if (-not $SkipPawnIO) {
    $pawnSvc = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue
    if ($pawnSvc) {
        Write-Host "[OK] PawnIO driver already installed (State=$($pawnSvc.State))." -ForegroundColor Green
    }
    else {
        Write-Host "[1/7] Installing PawnIO signed driver..." -ForegroundColor Yellow
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        $installed = $false
        if ($winget) {
            & winget install --id namazso.PawnIO -e --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -eq 0) { $installed = $true }
        }
        if (-not $installed) {
            $tmpDir = Join-Path $root 'vendor\PawnIO'
            New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
            $setupExe = Join-Path $tmpDir 'PawnIO_setup.exe'
            Write-Host "Downloading PawnIO_setup.exe from GitHub..." -ForegroundColor Yellow
            Invoke-WebRequest -Uri 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe' -OutFile $setupExe
            Start-Process -FilePath $setupExe -ArgumentList '-install', '-silent' -Wait
        }
        Write-Host "[OK] PawnIO installation finished." -ForegroundColor Green
    }
}

# 2. Fetch official ZenStates-Core source pinned to verified commit 869b7e8 (native net8.0-windows pure PawnIO) & build SmuCtl.exe
$zsSrcDir = Join-Path $root 'vendor\ZenStates-Core-src'
$zsPinCommit = '869b7e8'
if (-not (Test-Path (Join-Path $zsSrcDir 'ZenStates-Core.csproj'))) {
    Write-Host "[2/7] Cloning ZenStates-Core source ($zsPinCommit, native net8.0-windows pure PawnIO)..." -ForegroundColor Yellow
    if (Test-Path $zsSrcDir) { Remove-Item $zsSrcDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $zsSrcDir | Out-Null
    & git -C $zsSrcDir init | Out-Null
    & git -C $zsSrcDir remote add origin https://github.com/irusanov/ZenStates-Core.git
    & git -C $zsSrcDir fetch --depth 1 origin $zsPinCommit
    if ($LASTEXITCODE -ne 0) { throw "Failed to fetch ZenStates-Core commit $zsPinCommit." }
    & git -C $zsSrcDir checkout FETCH_HEAD | Out-Null
}
Copy-Item (Join-Path $root 'src\SmuCtl\nuget.config') (Join-Path $zsSrcDir 'nuget.config') -Force
Write-Host "[2/7] Building SmuCtl.exe (.NET 10 Release + native net8.0-windows ZenStates-Core)..." -ForegroundColor Yellow
& dotnet build (Join-Path $root 'src\SmuCtl\SmuCtl.csproj') -c Release -o (Join-Path $root 'bin\SmuCtl') --nologo
if ($LASTEXITCODE -ne 0) { throw "Failed to build SmuCtl.csproj" }
Write-Host "[OK] Built $($cfg.Paths.SmuCtlExe)" -ForegroundColor Green

# 3. Stage y-cruncher & Prime95 into vendor\
$vendorYc = Join-Path $root 'vendor\y-cruncher'
$vendorP95 = Join-Path $root 'vendor\prime95'
if (-not (Test-Path (Join-Path $vendorYc 'y-cruncher.exe'))) {
    $fallbackYc = $cfg.Raw.tools.fallbackYCruncherDir
    if ($fallbackYc -and (Test-Path (Join-Path $fallbackYc 'y-cruncher.exe'))) {
        Write-Host "[3/7] Staging y-cruncher from local CoreCycler installation..." -ForegroundColor Yellow
        Copy-Item -Path $fallbackYc -Destination $vendorYc -Recurse -Force
    }
    else {
        Write-Host "[3/7] Downloading CoreCycler v0.11.0.3 (includes y-cruncher & Prime95)..." -ForegroundColor Yellow
        $ccDir = Join-Path $root 'vendor\CoreCycler'
        New-Item -ItemType Directory -Force -Path $ccDir | Out-Null
        $ccArchive = Join-Path $ccDir 'CoreCycler-v0.11.0.3.7z'
        Invoke-WebRequest -Uri 'https://github.com/sp00n/CoreCycler/releases/download/v0.11.0.3/CoreCycler-v0.11.0.3.7z' -OutFile $ccArchive
        $sevenZ = 'C:\Program Files\7-Zip\7z.exe'
        if (-not (Test-Path $sevenZ)) { throw "7-Zip is required to extract $ccArchive." }
        & $sevenZ x $ccArchive "-o$ccDir\extracted" -y | Out-Null
        Copy-Item -Path (Join-Path $ccDir 'extracted\test_programs\y-cruncher') -Destination $vendorYc -Recurse -Force
        Copy-Item -Path (Join-Path $ccDir 'extracted\test_programs\p95') -Destination $vendorP95 -Recurse -Force
    }
}
if (-not (Test-Path (Join-Path $vendorP95 'prime95.exe'))) {
    $fallbackP95 = $cfg.Raw.tools.fallbackPrime95Dir
    if ($fallbackP95 -and (Test-Path (Join-Path $fallbackP95 'prime95.exe'))) {
        Write-Host "[3/7] Staging Prime95 from local CoreCycler installation..." -ForegroundColor Yellow
        Copy-Item -Path $fallbackP95 -Destination $vendorP95 -Recurse -Force
    }
}
Write-Host "[OK] Stress binaries staged under vendor\." -ForegroundColor Green

# 4. System Restore Point (invokes Windows PowerShell 5.1 since Checkpoint-Computer is a desktop cmdlet)
if (-not $SkipRestorePoint) {
    Write-Host "[4/7] Creating Windows System Restore Point 'UndervoltFinder-PreOC'..." -ForegroundColor Yellow
    try {
        $rpCmd = "Enable-ComputerRestore -Drive '$env:SystemDrive\' -ErrorAction SilentlyContinue; Checkpoint-Computer -Description 'UndervoltFinder-PreOC' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop"
        $rpOut = & powershell.exe -NoProfile -NonInteractive -Command $rpCmd 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[OK] Restore point created." -ForegroundColor Green
        }
        else {
            Write-Warning "Could not create Restore Point (Windows limits to 1 per 24h by default): $($rpOut.Trim())"
        }
    }
    catch {
        Write-Warning "Could not create Restore Point: $($_.Exception.Message)"
    }
}

# 5. Save original Windows power & crash recovery settings, configure unattended week mode
Write-Host "[5/7] Configuring unattended power, BSOD auto-reboot, and 7-day Windows Update pause..." -ForegroundColor Yellow
$origPath = Join-Path $cfg.Paths.StateDir 'original_system_settings.json'
$activeSchemeLine = (& powercfg /getactivescheme) | Out-String
$activeGuid = if ($activeSchemeLine -match '([0-9a-fA-F\-]{36})') { $Matches[1] } else { '381b4222-f694-41f0-9685-ff5bb260df2e' }
$osRec = Get-CimInstance -ClassName Win32_OSRecoveryConfiguration

if (-not (Test-Path $origPath)) {
    $origSettings = [ordered]@{
        savedUtc         = [DateTime]::UtcNow.ToString('O')
        powerSchemeGuid  = $activeGuid
        autoReboot       = $osRec.AutoReboot
        debugInfoType    = $osRec.DebugInfoType
    }
    Save-JsonAtomic -Path $origPath -Data $origSettings
}

# Disable standby & hibernate on AC power so 7-day run never sleeps
& powercfg /change standby-timeout-ac 0
& powercfg /change hibernate-timeout-ac 0
& powercfg /change disk-timeout-ac 0

# Ensure Windows automatically reboots on BSOD & writes small minidump for crash forensics
Set-CimInstance -InputObject $osRec -Property @{ AutoReboot = $true; DebugInfoType = 3 } -ErrorAction SilentlyContinue

# Pause Windows Update automatic reboots for 8 days (cleanly reversible via Restore-SystemSettings.ps1)
$uxKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
if (Test-Path $uxKey) {
    $pauseEnd = [DateTime]::UtcNow.AddDays(8).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $pauseStart = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    Set-ItemProperty -Path $uxKey -Name 'PauseUpdatesExpiryTime' -Value $pauseEnd -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseFeatureUpdatesStartTime' -Value $pauseStart -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseFeatureUpdatesEndTime' -Value $pauseEnd -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseQualityUpdatesStartTime' -Value $pauseStart -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseQualityUpdatesEndTime' -Value $pauseEnd -ErrorAction SilentlyContinue
}
Write-Host "[OK] Unattended power & crash-reboot settings configured (original backed up to $origPath)." -ForegroundColor Green

# 6. Register elevated Logon Scheduled Task for automatic post-crash resume
if (-not $SkipStartupTask) {
    Write-Host "[6/7] Registering elevated Logon Scheduled Task 'UndervoltFinder-Resume'..." -ForegroundColor Yellow
    $pwshPath = (Get-Command pwsh).Source
    $orchScript = Join-Path $root 'scripts\Start-OverclockFinder.ps1'
    $taskAction = New-ScheduledTaskAction -Execute $pwshPath `
        -Argument "-NoProfile -ExecutionPolicy Bypass -NoExit -File `"$orchScript`" -Profile $Profile" `
        -WorkingDirectory $root
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Highest
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 0 -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName 'UndervoltFinder-Resume' -Action $taskAction `
        -Trigger $taskTrigger -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
    Write-Host "[OK] Registered Scheduled Task 'UndervoltFinder-Resume' (runs elevated on logon for $currentUser)." -ForegroundColor Green
}

# 7. Hardware self-test (PawnIO + SMU mailbox + Core 0 safe CO read/write/restore roundtrip!)
Write-Host "[7/7] Running hardware self-test (SmuCtl.exe selftest --safe-write)..." -ForegroundColor Yellow
$stOut = & $cfg.Paths.SmuCtlExe selftest --safe-write 2>&1 | Out-String
Write-Host $stOut
if ($LASTEXITCODE -ne 0) {
    Write-Warning "SmuCtl selftest returned exit code $LASTEXITCODE. If PawnIO was just installed, try rebooting once and re-running selftest."
    exit $LASTEXITCODE
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "  SETUP COMPLETE & HARDWARE VERIFIED!" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "Next steps before starting your 7-day unattended run:" -ForegroundColor Cyan
Write-Host "  1. Review docs\BIOS_PREFLIGHT_CHECKLIST.md (EXPO, PBO +200 MHz, BIOS CO = 0)." -ForegroundColor White
Write-Host "  2. Enable unattended login after crashes:" -ForegroundColor White
Write-Host "       pwsh .\scripts\Configure-AutoLogon.ps1 -Enable" -ForegroundColor Yellow
Write-Host "  3. Launch the 7-day run (elevated):" -ForegroundColor White
Write-Host "       pwsh .\scripts\Start-OverclockFinder.ps1 -Profile FullWeek -Fresh -SkipBootGrace" -ForegroundColor Yellow
Write-Host "  4. When finished (7 days later), clean up everything in one command:" -ForegroundColor White
Write-Host "       pwsh .\scripts\Restore-SystemSettings.ps1" -ForegroundColor Yellow

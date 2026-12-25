#Requires -Version 7.0
<#
.SYNOPSIS
    Pre-Flight AM5 System Doctor for Undervolty.
.DESCRIPTION
    Performs read-only readiness diagnostics across Windows, PawnIO, stress binaries,
    conflicting overclock utilities, S3 sleep configuration, DDR5 capacity/speed,
    BitLocker pre-boot PIN protection, boot recovery task status, and (when elevated)
    live AMD Ryzen AM5 SMU checks (Zen 4/5 detection, X3D auto thermal cap, and
    non-zero BIOS Curve Optimizer warnings).

    Safe to run both non-elevated (read-only checks, marking Admin-only checks as INFO)
    and elevated (full live SMU hardware checks).
.EXAMPLE
    .\scripts\Test-SystemDoctor.ps1
    .\scripts\Test-SystemDoctor.ps1 -Json
#>
[CmdletBinding()]
param(
    [switch]$Json,
    [string]$ConfigPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\Watchdog.ps1')
$hwAdvisorLib = Join-Path $PSScriptRoot 'lib\HardwareAdvisor.ps1'
if (Test-Path -Path $hwAdvisorLib) { . $hwAdvisorLib }

$cfg = if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
    Get-UndervoltConfig -ConfigPath $ConfigPath
} else {
    Get-UndervoltConfig
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

$checks = [System.Collections.Generic.List[object]]::new()

function Add-DoctorCheck {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('PASS', 'WARN', 'FAIL', 'INFO')][string]$Status,
        [Parameter(Mandatory)][string]$Detail,
        [string]$Fix = ''
    )
    $checks.Add([ordered]@{
        name   = $Name
        status = $Status
        detail = $Detail
        fix    = $Fix
    })
}

# (a) PowerShell 7 & OS Version
try {
    $psVer = $PSVersionTable.PSVersion
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $osCaption = [string](Get-Prop $os 'Caption' ([Environment]::OSVersion.VersionString))
    $osBuild = [int](Get-Prop $os 'BuildNumber' ([Environment]::OSVersion.Version.Build))
    if ($psVer.Major -ge 7 -and $osBuild -ge 19041) {
        Add-DoctorCheck -Name 'PowerShell & OS' -Status 'PASS' `
            -Detail "PowerShell $($psVer.ToString()) on $($osCaption.Trim()) (Build $osBuild)."
    }
    elseif ($psVer.Major -ge 7) {
        Add-DoctorCheck -Name 'PowerShell & OS' -Status 'WARN' `
            -Detail "PowerShell $($psVer.ToString()) on older Windows build ($osBuild)." `
            -Fix 'Windows 10 2004+ (Build 19041) or Windows 11 is recommended.'
    }
    else {
        Add-DoctorCheck -Name 'PowerShell & OS' -Status 'FAIL' `
            -Detail "PowerShell $($psVer.ToString()) detected; PowerShell 7.0+ is required." `
            -Fix 'Install PowerShell 7: winget install --id Microsoft.PowerShell -e'
    }
}
catch {
    Add-DoctorCheck -Name 'PowerShell & OS' -Status 'INFO' `
        -Detail "Could not query OS details: $($_.Exception.Message)"
}

# (b) PawnIO Kernel Driver
try {
    $pawnDrv = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue
    if ($null -ne $pawnDrv) {
        $drvState = [string](Get-Prop $pawnDrv 'State' 'Unknown')
        if ($drvState -eq 'Running') {
            Add-DoctorCheck -Name 'PawnIO Driver' -Status 'PASS' `
                -Detail 'PawnIO signed kernel driver is installed and Running.'
        }
        else {
            Add-DoctorCheck -Name 'PawnIO Driver' -Status 'WARN' `
                -Detail "PawnIO driver is installed but currently '$drvState'." `
                -Fix 'Reboot once after installation or re-run scripts/Setup-Environment.ps1 as Administrator.'
        }
    }
    else {
        Add-DoctorCheck -Name 'PawnIO Driver' -Status 'FAIL' `
            -Detail 'PawnIO kernel driver is not installed (required for live Ryzen SMU Curve Optimizer control).' `
            -Fix 'Run Setup-Environment.ps1 (Menu Option 1) to install PawnIO automatically.'
    }
}
catch {
    Add-DoctorCheck -Name 'PawnIO Driver' -Status 'INFO' `
        -Detail "Unable to inspect PawnIO service status: $($_.Exception.Message)" `
        -Fix 'Run Setup-Environment.ps1 (Menu Option 1) if PawnIO is not installed.'
}

# (c) Tooling Binaries (SmuCtl.exe + y-cruncher + prime95)
$smuExists = Test-Path -Path $cfg.Paths.SmuCtlExe
$ycExists = Test-Path -Path $cfg.Paths.YCruncherExe
$p95Exists = Test-Path -Path $cfg.Paths.Prime95Exe
$missingTools = [System.Collections.Generic.List[string]]::new()
if (-not $smuExists) { $missingTools.Add('SmuCtl.exe') }
if (-not $ycExists)  { $missingTools.Add('y-cruncher.exe') }
if (-not $p95Exists) { $missingTools.Add('prime95.exe') }

if ($missingTools.Count -eq 0) {
    Add-DoctorCheck -Name 'Core Binaries' -Status 'PASS' `
        -Detail 'SmuCtl.exe, y-cruncher.exe, and prime95.exe are all staged and ready.'
}
else {
    Add-DoctorCheck -Name 'Core Binaries' -Status 'FAIL' `
        -Detail "Missing required binaries: $($missingTools -join ', ')." `
        -Fix 'Run scripts/Setup-Environment.ps1 (Menu Option 1) to build SmuCtl.exe and stage y-cruncher & Prime95.'
}

# (d) Conflicting OC / Monitoring Utilities Currently Running
try {
    $conflictRules = @(
        @{ Label = 'AMD Ryzen Master';   Pattern = '^(AMD\s*)?Ryzen\s*Master' },
        @{ Label = 'ASUS AI Suite 3';    Pattern = '^AISuite3' },
        @{ Label = 'ASUS TurboV';        Pattern = 'TurboV' },
        @{ Label = 'MSI Center';         Pattern = '^MSI\.CentralServer|^MSI_Center' },
        @{ Label = 'Gigabyte GCC';       Pattern = '^GCC$' },
        @{ Label = 'CoreCycler';         Pattern = '^CoreCycler' },
        @{ Label = 'Project Hydra';      Pattern = '^Hydra' },
        @{ Label = 'PBO2 Tuner';         Pattern = '^PBO2' }
    )
    $runningProcs = @(Get-Process -ErrorAction SilentlyContinue)
    $foundConflicts = [System.Collections.Generic.List[string]]::new()
    foreach ($proc in $runningProcs) {
        $pName = [string](Get-Prop $proc 'ProcessName' '')
        if ([string]::IsNullOrWhiteSpace($pName)) { continue }
        foreach ($rule in $conflictRules) {
            if ($pName -imatch $rule.Pattern) {
                $entry = "$($rule.Label) ($pName)"
                if (-not $foundConflicts.Contains($entry)) {
                    $foundConflicts.Add($entry)
                }
            }
        }
    }
    if ($foundConflicts.Count -eq 0) {
        Add-DoctorCheck -Name 'Conflicting OC Apps' -Status 'PASS' `
            -Detail 'No conflicting Ryzen OC or motherboard tuning apps are currently running.'
    }
    else {
        Add-DoctorCheck -Name 'Conflicting OC Apps' -Status 'WARN' `
            -Detail "Conflicting OC/tuning processes detected: $($foundConflicts -join ', ')." `
            -Fix 'Close Ryzen Master, AI Suite/TurboV, MSI Center, GCC, CoreCycler, Hydra, or PBO2 Tuner before starting a run to avoid SMU mailbox contention.'
    }
}
catch {
    Add-DoctorCheck -Name 'Conflicting OC Apps' -Status 'INFO' `
        -Detail "Could not scan running processes: $($_.Exception.Message)"
}

# (e) S3 Sleep Timeout (standby-timeout-ac == 0)
try {
    $pwrOut = (& powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 2>&1 | Out-String)
    $acSleepHex = $null
    if ($pwrOut -match 'Current AC Power Setting Index\s*[:：]\s*0x([0-9a-fA-F]+)') {
        $acSleepHex = $Matches[1]
    }
    else {
        # Locale-independent fallback: Current AC & DC indices are 4-space indented (Min/Max/Increment are 6-space indented),
        # and AC is always emitted immediately before DC at the end of powercfg /query output.
        $acDcMatches = [regex]::Matches($pwrOut, '(?m)^    \S[^\r\n]*[:：]\s*0x([0-9a-fA-F]{8})\s*$')
        if ($acDcMatches.Count -ge 1) {
            $acSleepHex = $acDcMatches[0].Groups[1].Value
        }
        else {
            $hexMatches = [regex]::Matches($pwrOut, '(?m)[:：]\s*0x([0-9a-fA-F]{8})\s*$')
            if ($hexMatches.Count -ge 2) {
                $acSleepHex = $hexMatches[$hexMatches.Count - 2].Groups[1].Value
            }
            elseif ($hexMatches.Count -eq 1) {
                $acSleepHex = $hexMatches[0].Groups[1].Value
            }
        }
    }

    if ($null -ne $acSleepHex) {
        $acSleepSec = [Convert]::ToUInt32($acSleepHex, 16)
        if ($acSleepSec -eq 0) {
            Add-DoctorCheck -Name 'S3 Sleep Protection' -Status 'PASS' `
                -Detail 'AC standby timeout is Never (0s) — protects unattended runs and prevents AM5 S3 wake lockups.'
        }
        else {
            $acSleepMin = [Math]::Round($acSleepSec / 60.0, 1)
            Add-DoctorCheck -Name 'S3 Sleep Protection' -Status 'WARN' `
                -Detail "AC sleep timeout is set to ${acSleepMin} min (${acSleepSec}s). Sleep interrupts unattended runs and can trigger AM5 S3 wake lockups." `
                -Fix 'Run Setup-Environment.ps1 or execute: powercfg /change standby-timeout-ac 0'
        }
    }
    else {
        Add-DoctorCheck -Name 'S3 Sleep Protection' -Status 'INFO' `
            -Detail 'Could not parse AC standby timeout from powercfg.' `
            -Fix 'Verify Control Panel -> Power Options -> Sleep is set to Never on AC power.'
    }
}
catch {
    Add-DoctorCheck -Name 'S3 Sleep Protection' -Status 'INFO' `
        -Detail "Could not query powercfg sleep settings: $($_.Exception.Message)"
}

$ramAdv = $null
$liveBclkDoc = $null
$liveSmuInfo = $null

# (f) Smart DDR5 Speed, Stick-Count & Dual-Rank Advisory (4-DIMM / Dual-Rank / JEDEC vs EXPO)
try {
    $ramAdv = Get-Am5RamAndBiosAdvisory
    if ($ramAdv.DimmCount -gt 0) {
        $docStatus = switch ($ramAdv.RamLevel) {
            'WARN' { 'WARN' }
            'TIP'  { 'WARN' }
            'OK'   { 'PASS' }
            default { 'INFO' }
        }
        $docFix = if ($docStatus -eq 'PASS') { '' } else { $ramAdv.RamAdvice }
        Add-DoctorCheck -Name 'DDR5 Memory & IMC' -Status $docStatus -Detail $ramAdv.RamHeadline -Fix $docFix
    }
    else {
        Add-DoctorCheck -Name 'DDR5 Memory & IMC' -Status 'INFO' `
            -Detail 'SMBIOS did not return memory module details.'
    }
}
catch {
    Add-DoctorCheck -Name 'DDR5 Memory & IMC' -Status 'INFO' `
        -Detail "Could not inspect system memory: $($_.Exception.Message)"
}

# (f2) Live BCLK / eCLK Asynchronous Clock Check (zero-driver, non-elevated)
try {
    $liveBclkDoc = Get-LiveEffectiveBclkMhz
    if ([Math]::Abs($liveBclkDoc - 100.0) -ge 0.25) {
        $pctOver = [Math]::Round($liveBclkDoc - 100.0, 2)
        $signStr = if ($pctOver -ge 0) { "+$pctOver%" } else { "$pctOver%" }
        Add-DoctorCheck -Name 'BCLK / eCLK Clock' -Status 'INFO' `
            -Detail ("Asynchronous eCLK/BCLK active: {0:F2} MHz ({1} vs stock 100.0 MHz). Undervolty auto-expands positive CO ceiling to +15 and guards Apply-FinalOverclock.ps1 against BCLK drift." -f $liveBclkDoc, $signStr) `
            -Fix 'Save separate Profile Vault entries per BCLK setting (e.g. BCLK 100.0 vs BCLK2 105.5) so mismatched CO curves are never applied across BIOS BCLK changes.'
    }
    else {
        Add-DoctorCheck -Name 'BCLK / eCLK Clock' -Status 'PASS' `
            -Detail 'Live effective BCLK is stock 100.0 MHz.'
    }
}
catch {
    Add-DoctorCheck -Name 'BCLK / eCLK Clock' -Status 'INFO' `
        -Detail "Could not compute live BCLK ratio: $($_.Exception.Message)"
}

# (g) BitLocker Pre-Boot PIN Check
if (-not $isAdmin) {
    Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'INFO' `
        -Detail 'SKIP (Admin required): Re-run elevated to inspect BitLocker pre-boot PIN / Startup Key protectors.' `
        -Fix 'Run Test-SystemDoctor.ps1 as Administrator (or Menu Option 1) for full BitLocker inspection.'
}
else {
    try {
        $sysDrive = ([string]$env:SystemDrive).TrimEnd('\')
        if ([string]::IsNullOrWhiteSpace($sysDrive)) { $sysDrive = 'C:' }

        # KeyProtectorType codes that block unattended crash reboots waiting for pre-boot user/USB input:
        # 2 = ExternalKey (Startup Key), 4 = TpmPin, 5 = TpmStartupKey, 6 = TpmPinStartupKey, 8 = Password
        $blockingProtectorCodes = @(2, 4, 5, 6, 8)
        $blockingProtectorNames = @('ExternalKey', 'TpmPin', 'TpmStartupKey', 'TpmPinStartupKey', 'Password', '2', '4', '5', '6', '8')

        $blState = 'UNKNOWN' # 'BLOCKING', 'TPM_ONLY', 'OFF', 'UNKNOWN'
        $blProtectorLabels = [System.Collections.Generic.List[string]]::new()

        # 1. Primary (locale-independent): CIM root\CIMV2\Security\MicrosoftVolumeEncryption Win32_EncryptableVolume
        try {
            $escapedDrive = $sysDrive.Replace("'", "''")
            $encVol = Get-CimInstance -Namespace 'root\CIMV2\Security\MicrosoftVolumeEncryption' `
                -ClassName 'Win32_EncryptableVolume' `
                -Filter "DriveLetter = '$escapedDrive'" `
                -ErrorAction Stop | Select-Object -First 1

            if ($null -ne $encVol) {
                $protStatus = $null
                $psRes = Invoke-CimMethod -InputObject $encVol -MethodName 'GetProtectionStatus' -ErrorAction SilentlyContinue
                if ($null -ne $psRes -and [int](Get-Prop $psRes 'ReturnValue' -1) -eq 0) {
                    $protStatus = [int](Get-Prop $psRes 'ProtectionStatus' 2)
                }
                else {
                    $rawProp = Get-Prop $encVol 'ProtectionStatus' $null
                    if ($null -ne $rawProp) { $protStatus = [int]$rawProp }
                }

                if ($protStatus -eq 0) {
                    $blState = 'OFF'
                }
                elseif ($protStatus -eq 1) {
                    $kpRes = Invoke-CimMethod -InputObject $encVol -MethodName 'GetKeyProtectors' -ErrorAction Stop
                    if ([int](Get-Prop $kpRes 'ReturnValue' -1) -eq 0) {
                        $kpIds = @(Get-Prop $kpRes 'VolumeKeyProtectorID' @())
                        $hasBlocking = $false
                        $typeReadError = $false
                        foreach ($kpId in $kpIds) {
                            if ([string]::IsNullOrWhiteSpace([string]$kpId)) { continue }
                            $ktRes = Invoke-CimMethod -InputObject $encVol -MethodName 'GetKeyProtectorType' `
                                -Arguments @{ VolumeKeyProtectorID = [string]$kpId } -ErrorAction Stop
                            if ([int](Get-Prop $ktRes 'ReturnValue' -1) -ne 0) {
                                $typeReadError = $true
                                continue
                            }
                            $kpType = [int](Get-Prop $ktRes 'KeyProtectorType' 0)
                            if ($kpType -in $blockingProtectorCodes) {
                                $hasBlocking = $true
                                $label = switch ($kpType) {
                                    2 { 'StartupKey' }
                                    4 { 'TPM+PIN' }
                                    5 { 'TPM+StartupKey' }
                                    6 { 'TPM+PIN+StartupKey' }
                                    8 { 'Password' }
                                    default { "Type$kpType" }
                                }
                                if (-not $blProtectorLabels.Contains($label)) { $blProtectorLabels.Add($label) }
                            }
                        }
                        if ($hasBlocking) {
                            $blState = 'BLOCKING'
                        }
                        elseif (-not $typeReadError) {
                            $blState = 'TPM_ONLY'
                        }
                    }
                }
            }
        }
        catch {
            # Fall through to Get-BitLockerVolume / manage-bde
        }

        # 2. Secondary (locale-independent): Get-BitLockerVolume cmdlet
        if ($blState -eq 'UNKNOWN' -and (Get-Command -Name 'Get-BitLockerVolume' -ErrorAction SilentlyContinue)) {
            try {
                $blVol = Get-BitLockerVolume -MountPoint $sysDrive -ErrorAction Stop | Select-Object -First 1
                if ($null -ne $blVol) {
                    $protStr = [string](Get-Prop $blVol 'ProtectionStatus' '')
                    if ($protStr -ieq 'Off' -or $protStr -eq '0') {
                        $blState = 'OFF'
                    }
                    elseif ($protStr -ieq 'On' -or $protStr -eq '1') {
                        $kps = @(Get-Prop $blVol 'KeyProtector' @())
                        $hasBlocking = $false
                        foreach ($kp in $kps) {
                            if ($null -eq $kp) { continue }
                            $ktStr = [string](Get-Prop $kp 'KeyProtectorType' '')
                            if ($ktStr -in $blockingProtectorNames) {
                                $hasBlocking = $true
                                if (-not $blProtectorLabels.Contains($ktStr)) { $blProtectorLabels.Add($ktStr) }
                            }
                        }
                        $blState = if ($hasBlocking) { 'BLOCKING' } else { 'TPM_ONLY' }
                    }
                }
            }
            catch {
                # Fall through to manage-bde
            }
        }

        # 3. Final fallback: manage-bde -status (never falsely report PASS on unrecognized non-English output)
        if ($blState -eq 'UNKNOWN') {
            $bdeOut = (& manage-bde -status $sysDrive 2>&1 | Out-String)
            if ($bdeOut -match 'Protection On' -and $bdeOut -match '(?i)PIN|Startup Key|External Key|(?m)^\s*Password\s*$') {
                $blState = 'BLOCKING'
            }
            elseif ($bdeOut -match 'Protection On') {
                $blState = 'TPM_ONLY'
            }
            elseif ($bdeOut -match 'Protection Off') {
                $blState = 'OFF'
            }
        }

        switch ($blState) {
            'BLOCKING' {
                $protSuffix = if ($blProtectorLabels.Count -gt 0) { " ($($blProtectorLabels -join ', '))" } else { '' }
                Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'WARN' `
                    -Detail "BitLocker with a pre-boot PIN, Password, or Startup Key$protSuffix is active on $sysDrive — hard crash reboots will pause waiting for manual unlock." `
                    -Fix "Temporarily suspend BitLocker during unattended runs: Suspend-BitLocker -MountPoint $sysDrive -RebootCount 0"
            }
            'TPM_ONLY' {
                Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'PASS' `
                    -Detail "BitLocker on $sysDrive uses TPM-only unlock (no pre-boot PIN blocking unattended reboots)."
            }
            'OFF' {
                Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'PASS' `
                    -Detail "BitLocker protection is Off on $sysDrive (no pre-boot PIN blocking unattended reboots)."
            }
            default {
                Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'INFO' `
                    -Detail "Could not conclusively verify BitLocker protector state on $sysDrive (CIM/BitLocker API unavailable or non-English manage-bde output)." `
                    -Fix "Verify manually with: manage-bde -status $sysDrive (ensure no pre-boot PIN or Startup Key is active during unattended runs)."
            }
        }
    }
    catch {
        Add-DoctorCheck -Name 'BitLocker Pre-Boot PIN' -Status 'INFO' `
            -Detail "Could not query BitLocker status: $($_.Exception.Message)"
    }
}

# (h) Undervolty-Resume Scheduled Task Status
try {
    $resumeTask = Get-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue
    $isLegacyTask = $false
    if ($null -eq $resumeTask) {
        $resumeTask = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
        if ($null -ne $resumeTask) { $isLegacyTask = $true }
    }
    if ($null -ne $resumeTask) {
        $principalId = [string](Get-Prop $resumeTask.Principal 'UserId' 'Unknown')
        $taskState = [string](Get-Prop $resumeTask 'State' 'Unknown')
        $triggers = @($resumeTask.Triggers)
        $isBootTrigger = $false
        foreach ($tr in $triggers) {
            $cimName = [string](Get-Prop $tr.CimClass 'CimClassName' '')
            if ($cimName -like '*BootTrigger*') { $isBootTrigger = $true }
        }
        $isSystem = ($principalId -match '(^|\\)SYSTEM$' -or $principalId -ieq 'S-1-5-18')

        if (-not $isLegacyTask -and $isSystem -and $isBootTrigger) {
            Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'PASS' `
                -Detail "Undervolty-Resume is armed as NT AUTHORITY\SYSTEM AtStartup (State=$taskState) — Zero-AutoLogon lock-screen recovery active!"
        }
        elseif ($isLegacyTask) {
            Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'WARN' `
                -Detail "Legacy task 'UndervoltFinder-Resume' detected (User=$principalId, BootTrigger=$isBootTrigger, State=$taskState)." `
                -Fix 'Re-run Setup-Environment.ps1 (Menu Option 1) to upgrade to Undervolty-Resume (Zero-AutoLogon SYSTEM AtStartup).'
        }
        else {
            Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'WARN' `
                -Detail "Undervolty-Resume uses legacy trigger/principal (User=$principalId, BootTrigger=$isBootTrigger, State=$taskState)." `
                -Fix 'Start or resume a tuning run in Undervolty v2.5.3+ (or run Setup-Environment.ps1) to auto-install Win32 PowerShell 7 and upgrade to Zero-AutoLogon SYSTEM AtStartup recovery.'
        }
    }
    else {
        $origSettingsMarker = Join-Path $cfg.Paths.StateDir 'original_system_settings.json'
        if (-not $isAdmin -and (Test-Path -Path $origSettingsMarker)) {
            Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'INFO' `
                -Detail 'Setup completed (SYSTEM AtStartup tasks are hidden from non-elevated Task Scheduler queries — re-run elevated to inspect directly).' `
                -Fix ''
        }
        else {
            Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'INFO' `
                -Detail 'Undervolty-Resume task is not registered yet (auto-registered during Setup or run start).' `
                -Fix 'Run Setup-Environment.ps1 (Menu Option 1) to register Zero-AutoLogon SYSTEM AtStartup recovery.'
        }
    }
}
catch {
    Add-DoctorCheck -Name 'Boot Crash Recovery Task' -Status 'INFO' `
        -Detail "Could not query Scheduled Task 'Undervolty-Resume': $($_.Exception.Message)"
}

# (h2) Windows Boot Recovery Policy (Strictly Read-Only: AutoReboot + BCD bootstatuspolicy / WinRE)
try {
    $autoReboot = $null
    try {
        $osRec = Get-CimInstance -ClassName Win32_OSRecoveryConfiguration -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $osRec) {
            $arVal = Get-Prop $osRec 'AutoReboot' $null
            if ($null -ne $arVal) { $autoReboot = [bool]$arVal }
        }
    } catch {}

    if ($autoReboot -eq $false) {
        Add-DoctorCheck -Name 'Windows Boot Recovery Policy' -Status 'WARN' `
            -Detail 'Windows AutoReboot on BSOD (Win32_OSRecoveryConfiguration.AutoReboot) is disabled — hard crashes will pause at the stop-code screen instead of automatically rebooting.' `
            -Fix 'Enable Automatic Restart in System Properties -> Startup and Recovery (or run Setup-Environment.ps1).'
    }
    elseif (-not $isAdmin) {
        $arDetail = if ($autoReboot -eq $true) {
            'AutoReboot on BSOD is enabled; re-run elevated to inspect Windows BCD bootstatuspolicy / WinRE recoveryenabled state.'
        } else {
            'AutoReboot on BSOD could not be read (Win32_OSRecoveryConfiguration unavailable); re-run elevated to inspect Windows BCD bootstatuspolicy / WinRE recoveryenabled state.'
        }
        Add-DoctorCheck -Name 'Windows Boot Recovery Policy' -Status 'INFO' `
            -Detail $arDetail `
            -Fix 'Run Test-SystemDoctor.ps1 as Administrator to inspect Windows BCD bootstatuspolicy (strictly read-only).'
    }
    else {
        $bcdOut = (& bcdedit.exe /enum '{current}' 2>&1 | Out-String)
        $bcdExit = $LASTEXITCODE
        $bcdParsed = ConvertFrom-BcdEditCurrentOutput -RawText $bcdOut -ExitCode $bcdExit
        Add-DoctorCheck -Name 'Windows Boot Recovery Policy' -Status $bcdParsed.Status -Detail $bcdParsed.Detail -Fix $bcdParsed.Fix
    }
}
catch {
    Add-DoctorCheck -Name 'Windows Boot Recovery Policy' -Status 'INFO' `
        -Detail "Could not inspect Windows Boot Recovery Policy: $($_.Exception.Message)"
}

# (i) Live SMU Hardware Checks (Admin-only: AM5 Zen4/Zen5, X3D Thermal Cap, Non-Zero BIOS CO)
if (-not $isAdmin) {
    Add-DoctorCheck -Name 'AM5 SMU Hardware Check' -Status 'INFO' `
        -Detail 'SKIP (Admin required): Live SmuCtl info check (AM5 Zen4/Zen5 topology, X3D 87C/90C auto-cap, and BIOS CO=0 detection) requires Administrator privileges.' `
        -Fix 'Run Test-SystemDoctor.ps1 as Administrator (or Menu Option 1) to execute live SMU hardware verification.'
}
elseif (-not $smuExists) {
    Add-DoctorCheck -Name 'AM5 SMU Hardware Check' -Status 'FAIL' `
        -Detail "Cannot run live SMU inspection because SmuCtl.exe is missing at '$($cfg.Paths.SmuCtlExe)'." `
        -Fix 'Run Setup-Environment.ps1 (Menu Option 1) to build SmuCtl.exe.'
}
else {
    try {
        $rawInfo = (& $cfg.Paths.SmuCtlExe info 2>&1 | Out-String).Trim()
        $exitCode = $LASTEXITCODE
        $info = $rawInfo | ConvertFrom-Json -ErrorAction Stop
        if ($exitCode -ne 0 -or -not (Get-Prop $info 'ok' $false)) {
            $errMsg = [string](Get-Prop $info 'message' $rawInfo)
            Add-DoctorCheck -Name 'AM5 SMU Hardware Check' -Status 'FAIL' `
                -Detail "SmuCtl info failed (exit $exitCode): $errMsg" `
                -Fix 'Verify PawnIO driver is running (reboot once if freshly installed) and confirm CPU is an AMD AM5 processor.'
        }
        else {
            $liveSmuInfo = $info
            $cpu = Get-Prop $info 'cpu' $null
            $topo = Get-Prop $info 'topology' $null
            $pbo = Get-Prop $info 'pbo' $null
            $cores = @(Get-Prop $info 'cores' @())

            $cpuName = [string](Get-Prop $cpu 'name' 'Unknown AMD CPU')
            $codeName = [string](Get-Prop $cpu 'codeName' 'Unknown')
            $family = [string](Get-Prop $cpu 'family' '')
            $archGen = [string](Get-Prop $cpu 'archGeneration' '')
            if ([string]::IsNullOrWhiteSpace($archGen)) {
                $archGen = if ($family -match '1AH') { 'Zen5' } else { 'Zen4' }
            }
            $physCores = [int](Get-Prop $topo 'physicalCores' $cores.Count)
            $logThreads = [int](Get-Prop $topo 'logicalThreads' 0)
            $ccds = [int](Get-Prop $topo 'ccds' 1)
            $tpc = [int](Get-Prop $topo 'threadsPerCore' 2)
            $smtLabel = if ($tpc -le 1) { 'SMT Off' } else { 'SMT On' }

            Add-DoctorCheck -Name 'AM5 SMU Hardware Check' -Status 'PASS' `
                -Detail "$cpuName ($archGen / $codeName, ${physCores}C/${logThreads}T, ${ccds} CCD, $smtLabel) — live SMU communication OK."

            # X3D Auto Thermal Cap Check
            $isX3d = [bool](Get-Prop $cpu 'isX3d' ($cpuName -match 'X3D'))
            $defaultCap = if ($isX3d -and $archGen -eq 'Zen4') { 87.0 } elseif ($isX3d -and $archGen -eq 'Zen5') { 90.0 } else { 92.0 }
            $recMaxTemp = [double](Get-Prop $cpu 'recommendedMaxTempC' $defaultCap)
            $effectiveCap = [Math]::Min([double]$cfg.Safety.maxTempC, $recMaxTemp)

            if ($isX3d) {
                Add-DoctorCheck -Name 'X3D Thermal Protection' -Status 'PASS' `
                    -Detail "3D V-Cache CPU detected ($archGen X3D): automatic safety cap set to ${effectiveCap}°C (recommended ${recMaxTemp}°C for $archGen X3D)."
            }
            else {
                Add-DoctorCheck -Name 'Thermal Cap Profile' -Status 'PASS' `
                    -Detail "Standard AM5 thermal safety cap active at ${effectiveCap}°C."
            }

            # Non-Zero BIOS Curve Optimizer Check
            $nonZeroList = [System.Collections.Generic.List[string]]::new()
            foreach ($c in $cores) {
                $co = [int](Get-Prop $c 'coOffset' 0)
                if ($co -ne 0) {
                    $cIdx = [int](Get-Prop $c 'logicalCore' 0)
                    $sign = if ($co -gt 0) { '+' } else { '' }
                    $nonZeroList.Add("C${cIdx}:${sign}${co}")
                }
            }
            $hasNonZero = [bool](Get-Prop $pbo 'hasNonZeroCo' ($nonZeroList.Count -gt 0))
            if ($hasNonZero -or $nonZeroList.Count -gt 0) {
                $offsetSummary = if ($nonZeroList.Count -gt 0) { $nonZeroList -join ', ' } else { 'non-zero offsets reported by SMU' }
                Add-DoctorCheck -Name 'BIOS Curve Optimizer State' -Status 'WARN' `
                    -Detail "Non-zero Curve Optimizer currently active ($offsetSummary). Starting fresh from CO=0 will override live SMU offsets during the run." `
                    -Fix 'Set BIOS Curve Optimizer to Disabled/0 before a clean baseline run, OR launch with -StartFromCurrentCo to refine from these offsets.'
            }
            else {
                Add-DoctorCheck -Name 'BIOS Curve Optimizer State' -Status 'PASS' `
                    -Detail 'All active cores are currently at CO = 0 (clean baseline ready for discovery).'
            }
        }
    }
    catch {
        Add-DoctorCheck -Name 'AM5 SMU Hardware Check' -Status 'FAIL' `
            -Detail "SmuCtl info check threw an error: $($_.Exception.Message)" `
            -Fix 'Verify PawnIO driver is running and SmuCtl.exe is built cleanly via Setup-Environment.ps1.'
    }
}

# (j) AM5 Hardware Advisor Unlocks (Async eCLK, 1:1 UCLK/VSOC, Dual-CCD V-Cache, Zen 5 Curve Shaper, PBO)
$advisorReport = $null
if (Get-Command Get-Am5HardwareAdvisorReport -ErrorAction SilentlyContinue) {
    try {
        $advParams = @{}
        if ($null -ne $liveSmuInfo) { $advParams['SmuInfo'] = $liveSmuInfo }
        if ($null -ne $liveBclkDoc) { $advParams['BclkMhz'] = [double]$liveBclkDoc }
        if ($null -ne $ramAdv) {
            if ([int](Get-Prop $ramAdv 'DimmCount' 0) -gt 0) { $advParams['DimmCount'] = [int]$ramAdv.DimmCount }
            if ([int](Get-Prop $ramAdv 'TotalGb' 0) -gt 0) { $advParams['TotalRamGb'] = [int]$ramAdv.TotalGb }
            if ([int](Get-Prop $ramAdv 'ConfiguredMts' 0) -gt 0) { $advParams['ConfiguredRamMts'] = [int]$ramAdv.ConfiguredMts }
        }
        $advisorReport = Get-Am5HardwareAdvisorReport @advParams

        # 1. Async eCLK / BCLK2 capability
        $ae = $advisorReport.asyncEclk
        $aeDocStatus = if ($ae.status -eq 'Active') { 'PASS' } elseif ($ae.status -eq 'Warning') { 'WARN' } else { 'INFO' }
        $aeFix = if ($ae.status -eq 'Opportunity') { $ae.actionHint } else { '' }
        Add-DoctorCheck -Name 'AM5 Async eCLK / BCLK2' -Status $aeDocStatus -Detail $ae.shortSummary -Fix $aeFix

        # 2. Live 1:1 UCLK & VSOC fabric check (when SMU power table data is available)
        $mf = $advisorReport.memoryAndFabric
        if ($mf.uclkMode -ne 'Unknown' -or $null -ne $mf.vddcrSocV) {
            $mfDocStatus = if ($mf.status -eq 'Warning') { 'WARN' } elseif ($mf.status -eq 'Active') { 'PASS' } else { 'INFO' }
            $mfFix = if ($mfDocStatus -eq 'WARN') { $mf.actionHint } else { '' }
            Add-DoctorCheck -Name 'AM5 Fabric (1:1 UCLK / VSOC)' -Status $mfDocStatus -Detail $mf.shortSummary -Fix $mfFix
        }

        # 3. Dual-CCD 3D V-Cache Game Parking (only emitted on Dual-CCD X3D CPUs like 9950X3D / 7950X3D)
        $x3dPark = $advisorReport.x3dDualCcdParking
        if ($x3dPark.applicable) {
            $vcSvcSt = [string](Get-Prop $x3dPark 'vcacheServiceStatus' 'Unknown')
            $vcInst = Get-Prop $x3dPark 'vcacheServiceInstalled' $null
            $vcRun = Get-Prop $x3dPark 'vcacheServiceRunning' $null
            $vcGm = Get-Prop $x3dPark 'gameModeEnabled' $null
            if ($vcSvcSt -eq 'Missing' -or $vcInst -eq $false) {
                Add-DoctorCheck -Name 'AM5 Dual-CCD V-Cache Parking' -Status 'WARN' `
                    -Detail 'AMD 3D V-Cache Performance Optimizer (amd3dvcacheSvc) is not installed in Windows. On modern AM5 BIOS, CPPC Dynamic Preferred Cores = Auto already defaults to Driver once installed.' `
                    -Fix 'Install the AMD Chipset Driver in Windows (includes AMD 3D V-Cache Performance Optimizer) and reboot — no BIOS change needed when CPPC is set to Auto.'
            }
            elseif ($vcInst -eq $true -and $vcRun -eq $false) {
                Add-DoctorCheck -Name 'AM5 Dual-CCD V-Cache Parking' -Status 'WARN' `
                    -Detail "AMD 3D V-Cache service (amd3dvcacheSvc) is installed in Windows but currently '$vcSvcSt'." `
                    -Fix 'Keep BIOS CPPC Dynamic Preferred Cores on Auto (or Driver), ensure Windows Balanced power plan is active, and reboot.'
            }
            elseif ($vcRun -eq $true -and $vcGm -eq $false) {
                Add-DoctorCheck -Name 'AM5 Dual-CCD V-Cache Parking' -Status 'WARN' `
                    -Detail 'AMD 3D V-Cache service (amd3dvcacheSvc) is Running, but Windows Game Mode is Off (core parking requires Game Mode).' `
                    -Fix 'Enable Windows Settings -> Gaming -> Game Mode (no BIOS edit needed).'
            }
            elseif ($vcRun -eq $true) {
                Add-DoctorCheck -Name 'AM5 Dual-CCD V-Cache Parking' -Status 'PASS' `
                    -Detail 'AMD 3D V-Cache Performance Optimizer (amd3dvcacheSvc) is Running with Windows Game Mode active (BIOS CPPC Auto = Driver).' `
                    -Fix ''
            }
            else {
                $x3dDocStatus = if ($x3dPark.status -eq 'Warning') { 'WARN' } elseif ($x3dPark.status -eq 'Active') { 'PASS' } else { 'INFO' }
                $x3dFix = if ($x3dDocStatus -ne 'PASS') { $x3dPark.actionHint } else { '' }
                Add-DoctorCheck -Name 'AM5 Dual-CCD V-Cache Parking' -Status $x3dDocStatus -Detail $x3dPark.shortSummary -Fix $x3dFix
            }
        }

        # 4. Zen 5 Curve Shaper Companion (only emitted on Zen 5 / Ryzen 9000+ CPUs)
        $z5Cs = $advisorReport.zen5CurveShaper
        if ($z5Cs.applicable) {
            $csDocStatus = if ($z5Cs.status -eq 'Active') { 'PASS' } else { 'INFO' }
            Add-DoctorCheck -Name 'AM5 Zen 5 Curve Shaper' -Status $csDocStatus -Detail $z5Cs.shortSummary -Fix $z5Cs.actionHint
        }

        # 5. Optional BIOS Core / DF Watchdog Timer guidance for unattended hard-hang recovery
        $wdGuide = Get-Prop $advisorReport 'watchdogTimerGuidance' $null
        if ($null -ne $wdGuide) {
            Add-DoctorCheck -Name 'BIOS Core/DF Watchdog' -Status 'INFO' `
                -Detail ([string](Get-Prop $wdGuide 'summary' 'Enable AMD CBS Core/DF Watchdog Timers so hard hangs auto-reboot unattended.')) `
                -Fix ("Optional BIOS tip ($($advisorReport.vendor)): $(Get-Prop $wdGuide 'biosPath' '') -> $(Get-Prop $wdGuide 'recommendedSetting' '')")
        }
    }
    catch {
        Add-DoctorCheck -Name 'AM5 Hardware Advisor' -Status 'INFO' `
            -Detail "Could not build AM5 hardware advisor summary: $($_.Exception.Message)"
    }
}

$passCount = @($checks | Where-Object { $_.status -eq 'PASS' }).Count
$warnCount = @($checks | Where-Object { $_.status -eq 'WARN' }).Count
$failCount = @($checks | Where-Object { $_.status -eq 'FAIL' }).Count
$infoCount = @($checks | Where-Object { $_.status -eq 'INFO' }).Count

$score = [Math]::Max(0, [Math]::Min(100, 100 - ($failCount * 25) - ($warnCount * 8)))
$overallOk = ($failCount -eq 0)

$report = [ordered]@{
    ok           = $overallOk
    score        = $score
    elevated     = $isAdmin
    timestampUtc = [DateTime]::UtcNow.ToString('O')
    summary      = [ordered]@{
        pass = $passCount
        warn = $warnCount
        fail = $failCount
        info = $infoCount
    }
    checks       = $checks.ToArray()
    advisor      = $advisorReport
}

if ($Json) {
    $report | ConvertTo-Json -Depth 8
    exit 0
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host "  AMD RYZEN AM5 PRE-FLIGHT SYSTEM DOCTOR" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host "  Mode: $(if ($isAdmin) { 'Administrator (Full Live SMU Checks)' } else { 'Standard User (Read-Only; Admin SMU checks skipped)' })" -ForegroundColor Gray
Write-Host ""

foreach ($chk in $checks) {
    $tagColor = switch ($chk.status) {
        'PASS' { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red' }
        default { 'DarkCyan' }
    }
    Write-Host ("  [{0,-4}] " -f $chk.status) -ForegroundColor $tagColor -NoNewline
    Write-Host ("{0,-28} " -f $chk.name) -ForegroundColor White -NoNewline
    Write-Host $chk.detail -ForegroundColor Gray
    if (-not [string]::IsNullOrWhiteSpace($chk.fix)) {
        Write-Host ("         Fix: {0}" -f $chk.fix) -ForegroundColor Yellow
    }
}

Write-Host ""
$scoreColor = if ($failCount -gt 0) { 'Red' } elseif ($warnCount -gt 0) { 'Yellow' } else { 'Green' }
Write-Host "-----------------------------------------------------------------" -ForegroundColor DarkGray
Write-Host ("  Readiness Score: {0}/100  (PASS={1}, WARN={2}, FAIL={3}, INFO={4})" -f $score, $passCount, $warnCount, $failCount, $infoCount) -ForegroundColor $scoreColor
Write-Host "-----------------------------------------------------------------" -ForegroundColor DarkGray

if ($failCount -gt 0) { exit 1 }
exit 0

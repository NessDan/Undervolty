#Requires -Version 7.0
<#
.SYNOPSIS
    Installs, uninstalls, dials safety margin, or inspects the automatic boot-time Curve Optimizer
    & PBO profile applier with built-in anti-bootloop, CPU-swap, Task Manager StartupApproved,
    and post-crash OS Event Log forensics protection.
.DESCRIPTION
    Registers a silent NT AUTHORITY\SYSTEM AtStartup Scheduled Task ('Undervolty-ApplyBootProfile')
    that runs reports\Invoke-BootProfileSafe.ps1 30 seconds after boot.

    Safety Layers:
      1. Active-Run Isolation: Exits immediately if active_run.json exists, state.json is RUNNING (<24h),
         or Undervolty-Resume is enabled/active.
      2. Task Manager Startup Apps Sync: Honors HKCU/HKEY_USERS\<ownerUserSid>\...\StartupApproved\Run
         ("Undervolty") odd-byte disable flag so toggling off in Windows Task Manager keeps stock CO=0.
      3. Post-Crash OS Forensics Guard: Queries System Event Log from lastAppliedUtc through UtcNow
         (capturing Kernel-Power 41, EventLog 6008, BugCheck/WER 1001, and BERT WHEA 18/19/20/46/47
         logged during early startup of the new boot), writes state\post_crash_alert.json, and holds
         safely at stock CO=0 until the user dials a safer margin or dismisses the alert.
      4. 3-Minute Anti-Bootloop Guard: Arms state\boot_apply_guard.json before touching SMU and clears
         it only after surviving 3 minutes; if a crash interrupts that window, next boot trips safely.
      5. 4-Layer CPU-Swap Silicon Guard: Apply-FinalOverclock.ps1 exits 42 on CPU/CPUID/die mismatch
         and auto-disables the boot task without retrying.
.EXAMPLE
    .\scripts\Install-BootOverclock.ps1 -Status
    .\scripts\Install-BootOverclock.ps1 -Status -Json
    .\scripts\Install-BootOverclock.ps1 -Install -RegisterTrayStartup -ApplyImmediately
    .\scripts\Install-BootOverclock.ps1 -SetSafetyMargin 2 -ReArmBoot
    .\scripts\Install-BootOverclock.ps1 -PauseAtStockNow
    .\scripts\Install-BootOverclock.ps1 -DismissCrashAlert
    .\scripts\Install-BootOverclock.ps1 -Uninstall -RemoveTrayStartup
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Install', Mandatory)][switch]$Install,
    [Parameter(ParameterSetName = 'Install')][string]$ProfileScriptPath = '',
    [Parameter(ParameterSetName = 'Install')][ValidateRange(5, 300)][int]$DelaySeconds = 30,
    [Parameter(ParameterSetName = 'Install')][ValidateRange(1, 30)][int]$GuardWindowMinutes = 3,
    [Parameter(ParameterSetName = 'Install')][switch]$RegisterTrayStartup,
    [Parameter(ParameterSetName = 'Install')][switch]$ApplyImmediately,

    [Parameter(ParameterSetName = 'Uninstall', Mandatory)][switch]$Uninstall,
    [Parameter(ParameterSetName = 'Uninstall')][switch]$KeepLiveSmu,
    [Parameter(ParameterSetName = 'Uninstall')][switch]$RemoveTrayStartup,

    [Parameter(ParameterSetName = 'Install')]
    [Parameter(ParameterSetName = 'Uninstall')]
    [string]$OwnerUserSid = '',

    [Parameter(ParameterSetName = 'SetSafetyMargin', Mandatory)][ValidateRange(0, 15)][int]$SetSafetyMargin,
    [Parameter(ParameterSetName = 'SetSafetyMargin')][string]$CoreAdjustMap = '',
    [Parameter(ParameterSetName = 'SetSafetyMargin')][switch]$NoLiveApply,
    [Parameter(ParameterSetName = 'SetSafetyMargin')][switch]$ResetPerCoreAdjustments,

    [Parameter(ParameterSetName = 'PauseAtStockNow', Mandatory)][switch]$PauseAtStockNow,

    [Parameter(ParameterSetName = 'DismissCrashAlert', Mandatory)][switch]$DismissCrashAlert,
    [Parameter(ParameterSetName = 'DismissCrashAlert')][switch]$ReApplyAfterDismiss,

    [Parameter(ParameterSetName = 'SetSafetyMargin')]
    [Parameter(ParameterSetName = 'DismissCrashAlert')]
    [switch]$ReArmBoot,

    [Parameter(ParameterSetName = 'Status')][switch]$Status,

    [Parameter(ParameterSetName = 'Status')]
    [Parameter(ParameterSetName = 'SetSafetyMargin')]
    [Parameter(ParameterSetName = 'PauseAtStockNow')]
    [Parameter(ParameterSetName = 'DismissCrashAlert')]
    [switch]$Json,

    [string]$RuntimeRootOverride = '',
    [string]$SmuCtlPathOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
if (Test-Path (Join-Path $PSScriptRoot 'lib\QrCode.ps1')) { . (Join-Path $PSScriptRoot 'lib\QrCode.ps1') }
if (Test-Path (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')) { . (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1') }

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride
$repoRoot = $cfg.RepoRoot
if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
    $cfg.Paths.SmuCtlExe = $SmuCtlPathOverride
}

$reportsDir = $cfg.Paths.ReportsDir
$stateDir = $cfg.Paths.StateDir
$logsDir = $cfg.Paths.LogsDir
$taskName = 'Undervolty-ApplyBootProfile'
$legacyTaskName = 'UndervoltFinder-ApplyBootProfile'

$applyScript = if ($PSCmdlet.ParameterSetName -eq 'Install' -and (-not [string]::IsNullOrWhiteSpace($ProfileScriptPath))) {
    $ProfileScriptPath
} else {
    Join-Path $reportsDir 'Apply-FinalOverclock.ps1'
}
$wrapperPath = Join-Path $reportsDir 'Invoke-BootProfileSafe.ps1'
$guardPath = Join-Path $stateDir 'boot_apply_guard.json'
$metaPath = Join-Path $stateDir 'boot_auto_apply.json'
$alertPath = Join-Path $stateDir 'post_crash_alert.json'
$logPath = Join-Path $logsDir 'boot_apply.log'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

$needsAdmin = $false
if ($Install -or $Uninstall) { $needsAdmin = $true }
elseif ($PSCmdlet.ParameterSetName -eq 'SetSafetyMargin' -and ((-not $NoLiveApply) -or $ReArmBoot)) { $needsAdmin = $true }
elseif ($PauseAtStockNow -and [string]::IsNullOrWhiteSpace($SmuCtlPathOverride) -and [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) { $needsAdmin = $true }
elseif ($DismissCrashAlert -and ($ReArmBoot -or $ReApplyAfterDismiss)) { $needsAdmin = $true }

if ($needsAdmin -and (-not $isAdmin)) {
    throw "Install-BootOverclock.ps1 ($($PSCmdlet.ParameterSetName)) requires Administrator privileges."
}

function Resolve-UndervoltyGuiExePath {
    param([Parameter(Mandatory)][string]$RootPath)
    foreach ($cand in @(
        (Join-Path $RootPath 'bin\Undervolty\Undervolty.exe'),
        (Join-Path $RootPath 'src\UndervoltyApp\bin\Release\net48\Undervolty.exe')
    )) {
        if (-not [string]::IsNullOrWhiteSpace($cand) -and (Test-Path -Path $cand)) {
            return $cand
        }
    }
    return ''
}

function Repair-LegacyUndervoltyUiTask {
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [switch]$Quiet
    )
    try {
        $uiTask = Get-ScheduledTask -TaskName 'Undervolty-UI' -ErrorAction SilentlyContinue
        if ($null -eq $uiTask) { return $false }

        $usesConsolePwsh = $false
        foreach ($act in @($uiTask.Actions)) {
            $execStr = ([string](Get-Prop $act 'Execute' '')).Trim().Trim('"')
            if ($execStr -imatch '(^|[\\/])(pwsh|powershell)(\.exe)?$') {
                $usesConsolePwsh = $true
                break
            }
        }
        if (-not $usesConsolePwsh) { return $false }

        $guiExe = Resolve-UndervoltyGuiExePath -RootPath $RootPath
        if ([string]::IsNullOrWhiteSpace($guiExe)) { return $false }

        $quotedGuiExe = if ($guiExe -match '\s' -and $guiExe -notmatch '^"') { "`"$guiExe`"" } else { $guiExe }
        $newAction = New-ScheduledTaskAction -Execute $quotedGuiExe `
            -Argument '--logon-check' `
            -WorkingDirectory $RootPath
        Set-ScheduledTask -TaskName $uiTask.TaskName -TaskPath $uiTask.TaskPath -Action $newAction -ErrorAction Stop | Out-Null
        if (-not $Quiet) {
            Write-Host "[OK] Migrated Scheduled Task 'Undervolty-UI' from pwsh.exe to silent GUI '$guiExe --logon-check' (zero logon console flash)." -ForegroundColor Green
        }
        return $true
    }
    catch {
        return $false
    }
}

function Read-BootAutoApplyMeta {
    param([Parameter(Mandatory)][string]$Path)
    return (Read-JsonShared -Path $Path)
}

function Get-BootTargetSummaryFromRepo {
    param(
        [Parameter(Mandatory)][string]$StateDirPath,
        [Parameter(Mandatory)][string]$ApplyScriptPath
    )
    $cpuName = ''
    $cpuid = ''
    $physCores = 0
    $siliconVec = ''
    $coMap = ''
    $profileName = ''
    $userSafetyAddCo = 0
    $bclkMhz = 100.0

    $stFile = Join-Path $StateDirPath 'state.json'
    if (Test-Path -Path $stFile) {
        try {
            $st = Read-JsonShared -Path $stFile
            if ($null -ne $st) {
                $profileName = [string](Get-Prop $st 'profileName' '')
                $userSafetyAddCo = [int](Get-Prop $st 'userSafetyAddCo' 0)
                $hw = Get-Prop $st 'hardware' $null
                $rawBclk = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $st 'bclkMhz' 100.0))
                if ($rawBclk -ge 95.0 -and $rawBclk -le 120.0) { $bclkMhz = [Math]::Round($rawBclk, 3) }
                if ($null -ne $hw) {
                    $cpuName = ([string](Get-Prop $hw 'cpuName' '')).Trim()
                    $cpuid = ([string](Get-Prop $hw 'cpuid' '')).Trim()
                    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
                }
                $coresObj = Get-Prop $st 'cores' $null
                if ($null -ne $coresObj -and $physCores -gt 0) {
                    $vecParts = @()
                    $coParts = @()
                    $hasCppc = $false
                    for ($i = 0; $i -lt $physCores; $i++) {
                        $c = Get-Prop $coresObj "$i" $null
                        $ccd = [int](Get-Prop $c 'ccd' 0)
                        $slot = [int](Get-Prop $c 'physicalSlot' $i)
                        $rank = [int](Get-Prop $c 'cppcPerfRank' 0)
                        if ($rank -gt 0) { $hasCppc = $true }
                        $vecParts += "${ccd}:${slot}:${rank}"
                        $fin = Get-Prop $c 'finalRecommendedCo' $null
                        if ($null -ne $fin) { $coParts += "${i}:${fin}" }
                    }
                    if ($hasCppc) { $siliconVec = $vecParts -join ',' }
                    if ($coParts.Count -gt 0) { $coMap = $coParts -join ',' }
                }
            }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($coMap) -and (Test-Path -Path $ApplyScriptPath)) {
        try {
            $rawApply = Get-Content -Path $ApplyScriptPath -Raw
            if ($rawApply -match '--map\s+"([^"]+)"') { $coMap = $Matches[1] }
            elseif ($rawApply -match 'effectiveCoMap\s*=\s*"([^"]+)"') { $coMap = $Matches[1] }
        } catch {}
    }

    return [ordered]@{
        profileName     = $profileName
        cpuName         = $cpuName
        cpuid           = $cpuid
        physicalCores   = $physCores
        siliconVector   = $siliconVec
        coMap           = $coMap
        userSafetyAddCo = $userSafetyAddCo
        bclkMhz         = $bclkMhz
    }
}

function Register-TrayStartupKeys {
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [string]$TargetUserSid = ''
    )
    $trayExe = Join-Path $RootPath 'bin\Undervolty\Undervolty.exe'
    $runValue = "`"$trayExe`" --tray"

    $baseHive = 'HKCU:'
    $sidArg = ''
    if (-not [string]::IsNullOrWhiteSpace($TargetUserSid)) {
        $hkuPath = "Registry::HKEY_USERS\$TargetUserSid"
        if (Test-Path -Path $hkuPath) {
            $baseHive = $hkuPath
            $sidArg = $TargetUserSid
        }
    }

    $runKeyPath = "$baseHive\Software\Microsoft\Windows\CurrentVersion\Run"
    if (-not (Test-Path -Path $runKeyPath)) {
        New-Item -Path $runKeyPath -Force | Out-Null
    }
    Set-ItemProperty -Path $runKeyPath -Name 'Undervolty' -Value $runValue -Type String -ErrorAction Stop

    $appKeyPath = "$baseHive\Software\Undervolty"
    if (-not (Test-Path -Path $appKeyPath)) {
        New-Item -Path $appKeyPath -Force | Out-Null
    }
    Set-ItemProperty -Path $appKeyPath -Name 'RepoRoot' -Value $RootPath -Type String -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $appKeyPath -Name 'ExePath' -Value $trayExe -Type String -ErrorAction SilentlyContinue

    # If user previously disabled Undervolty in Task Manager Startup Apps (odd first byte), re-enable it cleanly!
    [void](Set-StartupApprovedEnabled -ValueName 'Undervolty' -UserSid $sidArg)
    return $true
}

function Unregister-TrayStartupKeys {
    param([string]$TargetUserSid = '')
    $targets = [System.Collections.Generic.List[string]]::new()
    $targets.Add('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run')
    if (-not [string]::IsNullOrWhiteSpace($TargetUserSid)) {
        $hkuRun = "Registry::HKEY_USERS\$TargetUserSid\Software\Microsoft\Windows\CurrentVersion\Run"
        if (Test-Path -Path $hkuRun) { $targets.Add($hkuRun) }
    }
    foreach ($rk in $targets) {
        try {
            if (Test-Path -Path $rk) {
                Remove-ItemProperty -Path $rk -Name 'Undervolty' -ErrorAction SilentlyContinue
            }
        } catch {}
    }
}

function Initialize-SecureProgramDataDir {
    param([string]$TargetDir = '')
    if ([string]::IsNullOrWhiteSpace($TargetDir)) {
        if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { return '' }
        $TargetDir = Join-Path $env:ProgramData 'Undervolty'
    }
    if (-not (Test-Path -Path $TargetDir)) {
        New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
    }
    try {
        $acl = Get-Acl -Path $TargetDir
        # Disable inheritance & drop user-writable rules: SYSTEM:F, Administrators:F, Users:RX
        $acl.SetAccessRuleProtection($true, $false)
        $inheritFlags = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        $propFlags = [System.Security.AccessControl.PropagationFlags]::None
        $allow = [System.Security.AccessControl.AccessControlType]::Allow
        $sidSystem = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $sidAdmins = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        $sidUsers  = [System.Security.Principal.SecurityIdentifier]::new([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
        $rules = @(
            [System.Security.AccessControl.FileSystemAccessRule]::new($sidSystem, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, $allow),
            [System.Security.AccessControl.FileSystemAccessRule]::new($sidAdmins, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, $allow),
            [System.Security.AccessControl.FileSystemAccessRule]::new($sidUsers, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritFlags, $propFlags, $allow)
        )
        foreach ($r in $rules) { $acl.AddAccessRule($r) }
        Set-Acl -Path $TargetDir -AclObject $acl
    } catch {}
    return $TargetDir
}

function Sync-ProgramDataBootArtifacts {
    param(
        [Parameter(Mandatory)][string]$SourceApplyScript,
        [Parameter(Mandatory)][string]$RepoSmuDir,
        [Parameter(Mandatory)][string]$TargetGuardPath,
        [Parameter(Mandatory)][string]$TargetLogPath,
        [Parameter(Mandatory)][string]$TargetMetaPath,
        [int]$WindowMinutes = 3
    )
    if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { return $null }
    $pdDir = Initialize-SecureProgramDataDir
    if ([string]::IsNullOrWhiteSpace($pdDir)) { return $null }

    $pdApply = Join-Path $pdDir 'Apply-FinalOverclock.ps1'
    $pdWrapper = Join-Path $pdDir 'Invoke-BootProfileSafe.ps1'
    $pdSmuDir = Join-Path $pdDir 'SmuCtl'

    if (Test-Path -Path $SourceApplyScript) {
        Copy-Item -Path $SourceApplyScript -Destination $pdApply -Force
    }
    if ((Test-Path -Path $RepoSmuDir) -and (Test-Path -Path (Join-Path $RepoSmuDir 'SmuCtl.exe'))) {
        New-Item -ItemType Directory -Force -Path $pdSmuDir | Out-Null
        Copy-Item -Path (Join-Path $RepoSmuDir '*') -Destination $pdSmuDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-SafeBootWrapper -TargetWrapperPath $pdWrapper -TargetApplyScript $pdApply `
        -TargetGuardPath $TargetGuardPath -TargetLogPath $TargetLogPath -WindowMinutes $WindowMinutes -TargetMetaPath $TargetMetaPath

    return [PSCustomObject]@{
        ProgramDataDir = $pdDir
        ApplyScript    = $pdApply
        WrapperScript  = $pdWrapper
    }
}

function Write-SafeBootWrapper {
    param(
        [Parameter(Mandatory)][string]$TargetWrapperPath,
        [Parameter(Mandatory)][string]$TargetApplyScript,
        [Parameter(Mandatory)][string]$TargetGuardPath,
        [Parameter(Mandatory)][string]$TargetLogPath,
        [int]$WindowMinutes = 3,
        [string]$TargetMetaPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($TargetMetaPath)) {
        $TargetMetaPath = Join-Path (Split-Path -Path $TargetGuardPath -Parent) 'boot_auto_apply.json'
    }

    $escapedApply = $TargetApplyScript.Replace("'", "''")
    $escapedGuard = $TargetGuardPath.Replace("'", "''")
    $escapedMeta  = $TargetMetaPath.Replace("'", "''")
    $escapedLog   = $TargetLogPath.Replace("'", "''")

    $wrapperContent = @"
#Requires -Version 7.0
# Auto-generated by scripts/Install-BootOverclock.ps1 — DO NOT EDIT MANUALLY
# Applies reports\Apply-FinalOverclock.ps1 silently at boot with:
#   - Active-run vs boot-task isolation
#   - Windows Task Manager StartupApproved\Run toggle respect
#   - Post-crash OS Event Log forensics guard (Kernel-Power 41 / EventLog 6008 / WER 1001 / WHEA 18-47)
#   - ${WindowMinutes}-minute anti-bootloop guard & 4-layer CPU-swap silicon verification
param(
    [switch]`$SkipSystemTaskCheck,
    [string]`$StartupApprovedRegPathOverride = '',
    [string]`$MockForensicsJsonPath = '',
    [string]`$MockLiveCpuJsonPath = '',
    [string]`$BootTimeUtcOverride = '',
    [switch]`$SkipEventLogForensics,
    [switch]`$DryRunGuardRestore
)

Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'

`$applyScript = '$escapedApply'
`$guardPath   = '$escapedGuard'
`$metaPath    = '$escapedMeta'
`$logPath     = '$escapedLog'
`$stateDir    = Split-Path -Path `$guardPath -Parent
`$alertPath   = Join-Path `$stateDir 'post_crash_alert.json'
`$statePath   = Join-Path `$stateDir 'state.json'
`$hbPath      = Join-Path `$stateDir 'active_run.json'
`$tuningGuardPath = Join-Path `$stateDir 'tuning_service_guard.json'
`$guardSec    = $($WindowMinutes * 60)

function Get-SafeProp {
    param(`$Obj, [string]`$Name, `$Default = `$null)
    if (`$null -eq `$Obj) { return `$Default }
    if (`$Obj -is [System.Collections.IDictionary]) {
        if (`$Obj.Contains(`$Name) -and `$null -ne `$Obj[`$Name]) { return `$Obj[`$Name] }
        return `$Default
    }
    `$p = `$Obj.PSObject.Properties[`$Name]
    if (`$null -ne `$p -and `$null -ne `$p.Value) { return `$p.Value }
    return `$Default
}

function Write-BootLog {
    param([string]`$Level, [string]`$Message)
    try {
        `$logDir = Split-Path -Path `$logPath -Parent
        if (-not (Test-Path `$logDir)) { New-Item -ItemType Directory -Force -Path `$logDir | Out-Null }
        if (Test-Path -Path `$logPath) {
            `$attrs = [System.IO.File]::GetAttributes(`$logPath)
            if ((`$attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return }
        }
        `$line = "[{0}] [{1}] {2}" -f ([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ssZ')), `$Level, `$Message
        Add-Content -Path `$logPath -Value `$line -Encoding utf8NoBOM
    } catch {}
}

function ConvertFrom-UtcSafe {
    param(`$Value, [DateTime]`$Default = [DateTime]::MinValue)
    if (`$null -eq `$Value) { return `$Default }
    if (`$Value -is [DateTime]) {
        if (`$Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind(`$Value, [System.DateTimeKind]::Utc)
        }
        return `$Value.ToUniversalTime()
    }
    if (`$Value -is [DateTimeOffset]) { return `$Value.UtcDateTime }
    `$s = ([string]`$Value).Trim()
    if ([string]::IsNullOrWhiteSpace(`$s)) { return `$Default }
    try {
        `$dto = [DateTimeOffset]::MinValue
        `$utcStyles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([DateTimeOffset]::TryParse(`$s, [System.Globalization.CultureInfo]::InvariantCulture, `$utcStyles, [ref]`$dto)) {
            return `$dto.UtcDateTime
        }
        `$dt = [DateTime]::MinValue
        if ([DateTime]::TryParse(`$s, [System.Globalization.CultureInfo]::InvariantCulture, `$utcStyles, [ref]`$dt)) {
            return `$dt.ToUniversalTime()
        }
    } catch {}
    return `$Default
}

function ConvertTo-IsoUtcSafe {
    param(`$Value)
    `$dt = ConvertFrom-UtcSafe -Value `$Value
    if (`$dt -gt [DateTime]::MinValue) { return `$dt.ToString('O') }
    if (`$null -eq `$Value) { return '' }
    return ([string]`$Value).Trim()
}

function Read-JsonSafe {
    param([string]`$Path, [switch]`$AsHashtable)
    if ([string]::IsNullOrWhiteSpace(`$Path) -or (-not (Test-Path -Path `$Path))) { return `$null }
    try {
        `$share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        `$fs = [System.IO.FileStream]::new(`$Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, `$share)
        `$raw = try {
            `$sr = [System.IO.StreamReader]::new(`$fs, [System.Text.Encoding]::UTF8, `$true)
            try { `$sr.ReadToEnd() } finally { `$sr.Dispose() }
        } finally { `$fs.Dispose() }
        if ([string]::IsNullOrWhiteSpace(`$raw)) { return `$null }
        if (`$AsHashtable) { return (`$raw | ConvertFrom-Json -AsHashtable) }
        return (`$raw | ConvertFrom-Json)
    } catch { return `$null }
}

function Initialize-BootNativeFileOps {
    if ('Undervolty.BootNativeFileOps' -as [type]) { return `$true }
    try {
        Add-Type -TypeDefinition 'using System; using System.ComponentModel; using System.Runtime.InteropServices; namespace Undervolty { public static class BootNativeFileOps { public const uint MOVEFILE_REPLACE_EXISTING = 0x1; public const uint MOVEFILE_WRITE_THROUGH = 0x8; [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool MoveFileExW(string lpExistingFileName, string lpNewFileName, uint dwFlags); public static void MoveReplaceWriteThrough(string src, string dst) { if (!MoveFileExW(src, dst, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) { int err = Marshal.GetLastWin32Error(); throw new Win32Exception(err, "MoveFileExW(MOVEFILE_WRITE_THROUGH) failed: " + err); } } } }' -ErrorAction Stop
        return `$true
    }
    catch {
        return `$false
    }
}

function Save-JsonFileAtomic {
    param([string]`$Path, [System.Collections.IDictionary]`$Data)
    `$dir = Split-Path -Path `$Path -Parent
    if (-not (Test-Path `$dir)) { New-Item -ItemType Directory -Force -Path `$dir | Out-Null }
    if (Test-Path -Path `$Path) {
        `$existingAttrs = [System.IO.File]::GetAttributes(`$Path)
        if ((`$existingAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to write through NTFS reparse point/symlink: `$Path"
        }
    }
    `$rand = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    `$tmp = "`$Path.tmp.`$PID.`$rand"
    `$json = ConvertTo-Json -InputObject `$Data -Depth 8
    `$utf8 = [System.Text.UTF8Encoding]::new(`$false)
    `$fs = [System.IO.FileStream]::new(`$tmp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        `$bytes = `$utf8.GetBytes(`$json)
        `$fs.Write(`$bytes, 0, `$bytes.Length)
        `$fs.Flush(`$true)
    }
    finally {
        `$fs.Dispose()
    }
    `$useWriteThrough = Initialize-BootNativeFileOps
    for (`$attempt = 1; `$attempt -le 5; `$attempt++) {
        try {
            if (`$useWriteThrough) {
                [Undervolty.BootNativeFileOps]::MoveReplaceWriteThrough(`$tmp, `$Path)
            }
            else {
                [System.IO.File]::Move(`$tmp, `$Path, `$true)
            }
            break
        }
        catch {
            if (`$attempt -eq 5) {
                Remove-Item -Path `$tmp -Force -ErrorAction SilentlyContinue
                throw
            }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Update-BootMeta {
    param([hashtable]`$Patch)
    try {
        `$meta = [ordered]@{}
        `$existing = Read-JsonSafe -Path `$metaPath -AsHashtable
        if (`$null -ne `$existing) {
            foreach (`$k in `$existing.Keys) { `$meta["`$k"] = `$existing[`$k] }
        }
        foreach (`$k in `$Patch.Keys) { `$meta["`$k"] = `$Patch[`$k] }
        Save-JsonFileAtomic -Path `$metaPath -Data `$meta

        # Mirror to %ProgramData%\Undervolty\boot_profile.json when running elevated outside temp test directories
        `$tmpRoot = [System.IO.Path]::GetTempPath().TrimEnd('\', '/')
        `$isTemp = (-not [string]::IsNullOrWhiteSpace(`$tmpRoot)) -and `$metaPath.StartsWith(`$tmpRoot, [System.StringComparison]::OrdinalIgnoreCase)
        if (-not `$isTemp -and (-not [string]::IsNullOrWhiteSpace(`$env:ProgramData))) {
            try {
                `$isAdm = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                if (`$isAdm) {
                    Save-JsonFileAtomic -Path (Join-Path `$env:ProgramData 'Undervolty\boot_profile.json') -Data `$meta
                }
            } catch {}
        }
    } catch {}
}

function Get-CurrentBootTimeUtc {
    if (-not [string]::IsNullOrWhiteSpace(`$BootTimeUtcOverride)) {
        `$ov = ConvertFrom-UtcSafe -Value `$BootTimeUtcOverride
        if (`$ov -gt [DateTime]::MinValue) { return `$ov }
    }
    try {
        `$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
        if (`$os -and `$os.LastBootUpTime) { return `$os.LastBootUpTime.ToUniversalTime() }
    } catch {}
    return [DateTime]::UtcNow
}

function Convert-ApicToCore {
    param([int]`$ApicId, [hashtable]`$ApicMap, [int]`$ThreadsPerCore = 2, [int]`$PhysicalCores = 16)
    if (`$ApicId -lt 0) { return -1 }
    if (`$null -ne `$ApicMap) {
        if (`$ApicMap.ContainsKey("`$ApicId") -and `$null -ne `$ApicMap["`$ApicId"]) { return [int]`$ApicMap["`$ApicId"] }
        if (`$ApicMap.ContainsKey(`$ApicId) -and `$null -ne `$ApicMap[`$ApicId]) { return [int]`$ApicMap[`$ApicId] }
    }
    `$core = [int][Math]::Floor(`$ApicId / [Math]::Max(1, `$ThreadsPerCore))
    if (`$core -ge 0 -and `$core -lt `$PhysicalCores) { return `$core }
    return -1
}

`$bootDtUtc = Get-CurrentBootTimeUtc
`$bootUtc = `$bootDtUtc.ToString('O')

# 0. Active-Run Isolation Guard: NEVER interfere with an active Undervolty tuning/crash-recovery run!
if (Test-Path -Path `$hbPath) {
    `$hb = Read-JsonSafe -Path `$hbPath
    `$hbActive = `$false
    if (`$null -ne `$hb) {
        `$hbDt = ConvertFrom-UtcSafe -Value (Get-SafeProp `$hb 'updatedUtc' `$null)
        `$staleBeforeBoot = (`$hbDt -gt [DateTime]::MinValue -and `$hbDt -lt `$bootDtUtc)
        if (-not `$staleBeforeBoot) {
            `$hbPid = [int](Get-SafeProp `$hb 'pid' 0)
            if (`$hbPid -gt 0) {
                `$p = Get-Process -Id `$hbPid -ErrorAction SilentlyContinue
                if (`$null -ne `$p -and `$p.ProcessName -imatch '^pwsh|^powershell') {
                    `$pidReused = `$false
                    if (`$hbDt -gt [DateTime]::MinValue) {
                        try { if (`$p.StartTime.ToUniversalTime() -gt `$hbDt.AddSeconds(5)) { `$pidReused = `$true } } catch {}
                    }
                    if (-not `$pidReused) { `$hbActive = `$true }
                }
            }
            if (-not `$hbActive -and `$hbDt -gt [DateTime]::MinValue -and (([DateTime]::UtcNow - `$hbDt).TotalMinutes -lt 5.0)) {
                `$hbActive = `$true
            }
        }
    }
    if (`$hbActive) {
        Write-BootLog -Level 'INFO' -Message 'Active Undervolty tuning run detected (active_run.json) — skipping boot auto-apply.'
        exit 0
    }
}

if (Test-Path -Path `$statePath) {
    `$stCheck = Read-JsonSafe -Path `$statePath
    if (`$null -ne `$stCheck -and [string](Get-SafeProp `$stCheck 'status' '') -eq 'RUNNING') {
        `$stAgeHrs = 999.0
        `$stDt = ConvertFrom-UtcSafe -Value (Get-SafeProp `$stCheck 'updatedUtc' (Get-SafeProp `$stCheck 'startedUtc' `$null))
        if (`$stDt -gt [DateTime]::MinValue) {
            `$stAgeHrs = ([DateTime]::UtcNow - `$stDt).TotalHours
        }
        if (`$stAgeHrs -lt 24.0) {
            `$ageRnd = [Math]::Round(`$stAgeHrs, 2)
            Write-BootLog -Level 'INFO' -Message "Active Undervolty tuning run in progress (state.json status=RUNNING, age=`$ageRnd h < 24h) — skipping boot auto-apply."
            exit 0
        }
    }
}

if (-not `$SkipSystemTaskCheck) {
    try {
        `$resTask = Get-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue
        if (`$null -ne `$resTask -and [string]`$resTask.State -ine 'Disabled') {
            Write-BootLog -Level 'INFO' -Message "Undervolty-Resume crash recovery task is active/enabled (State=`$(`$resTask.State)) — skipping boot auto-apply."
            exit 0
        }
    } catch {}
}

# 0d. Power-Cut Self-Heal Guard:
#     Now that we have confirmed no tuning run is actively RUNNING, if a stale state\tuning_service_guard.json
#     was left behind by a power cut or cancelled run, restore Windows core parking (CPMINCORES / CPMINCORES1),
#     restart amd3dvcacheSvc (if it was running pre-tune), and restore clamped FMax before deleting the guard file.
if (Test-Path -Path `$tuningGuardPath) {
    `$tgData = Read-JsonSafe -Path `$tuningGuardPath -AsHashtable
    if (`$null -eq `$tgData) {
        Remove-Item -Path `$tuningGuardPath -Force -ErrorAction SilentlyContinue
    }
    else {
        `$tgVcacheExisted    = [bool](Get-SafeProp `$tgData 'vcacheExisted' `$false)
        `$tgVcacheWasRunning = [bool](Get-SafeProp `$tgData 'vcacheWasRunning' `$false)
        `$tgScheme           = [string](Get-SafeProp `$tgData 'powerSchemeGuid' '')
        if ([string]::IsNullOrWhiteSpace(`$tgScheme)) { `$tgScheme = 'SCHEME_CURRENT' }
        `$tgCp0              = Get-SafeProp `$tgData 'origCpMinCoresAc' `$null
        `$tgCp1              = Get-SafeProp `$tgData 'origCpMinCores1Ac' `$null
        `$tgOrigFmax         = Get-SafeProp `$tgData 'originalFmaxMhz' `$null
        `$tgClampUpperRaw    = [int](Get-SafeProp `$tgData 'fmaxClampUpperBoundMhz' 3900)
        `$tgClampUpper       = [Math]::Max(3900, `$tgClampUpperRaw)

        `$tgAnyFail       = `$false
        `$tgRestoredPower = `$false
        `$tgSvcStarted    = `$false
        `$tgFmaxRestored  = `$false
        `$tgCp0Guid       = '0cc5b647-c1df-4637-891a-dec35c318583'
        `$tgCp1Guid       = '0cc5b647-c1df-4637-891a-dec35c318584'

        if (`$DryRunGuardRestore) {
            `$tgRestoredPower = (`$null -ne `$tgCp0) -or (`$null -ne `$tgCp1)
            `$tgSvcStarted    = (`$tgVcacheExisted -and `$tgVcacheWasRunning)
            `$tgFmaxRestored  = (`$null -ne `$tgOrigFmax -and [int]`$tgOrigFmax -ge 4000 -and [int]`$tgOrigFmax -le 8000)
        }
        else {
            # 1. Restore Windows Core Parking AC indexes
            if (`$null -ne `$tgCp0) {
                try {
                    `$global:LASTEXITCODE = 0
                    & powercfg /setacvalueindex `$tgScheme SUB_PROCESSOR `$tgCp0Guid ([int]`$tgCp0) 2>&1 | Out-Null
                    if (`$LASTEXITCODE -eq 0) { `$tgRestoredPower = `$true }
                    elseif ([int]`$tgCp0 -lt 100) { `$tgAnyFail = `$true }
                } catch {
                    if ([int]`$tgCp0 -lt 100) { `$tgAnyFail = `$true }
                }
            }
            if (`$null -ne `$tgCp1) {
                try {
                    `$global:LASTEXITCODE = 0
                    & powercfg /setacvalueindex `$tgScheme SUB_PROCESSOR `$tgCp1Guid ([int]`$tgCp1) 2>&1 | Out-Null
                    if (`$LASTEXITCODE -eq 0) { `$tgRestoredPower = `$true }
                    elseif ([int]`$tgCp1 -lt 100) { `$tgAnyFail = `$true }
                } catch {
                    if ([int]`$tgCp1 -lt 100) { `$tgAnyFail = `$true }
                }
            }
            if (`$tgRestoredPower) {
                try {
                    `$activeSchemeNow = ''
                    `$asOut = (& powercfg /getactivescheme 2>&1 | Out-String)
                    if (`$asOut -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                        `$activeSchemeNow = `$Matches[1]
                    }
                    if (`$tgScheme -eq 'SCHEME_CURRENT' -or [string]::IsNullOrWhiteSpace(`$activeSchemeNow) -or (`$activeSchemeNow -ieq `$tgScheme)) {
                        & powercfg /setactive `$tgScheme 2>&1 | Out-Null
                    }
                } catch {}
            }

            # 2. Restart/resume amd3dvcacheSvc if it existed and was running pre-tuning (handles StartPending/Paused/StopPending)
            if (`$tgVcacheExisted -and `$tgVcacheWasRunning) {
                try {
                    `$svcNow = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                    if (`$null -ne `$svcNow) {
                        `$svcSt = [string]`$svcNow.Status
                        if (`$svcSt -eq 'StartPending' -or `$svcSt -eq 'ContinuePending') {
                            `$svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(10))
                            `$tgSvcStarted = `$true
                        }
                        elseif (`$svcSt -eq 'PausePending') {
                            `$svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Paused, [TimeSpan]::FromSeconds(5))
                            Resume-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                            `$tgSvcStarted = `$true
                        }
                        elseif (`$svcSt -eq 'Paused') {
                            Resume-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                            `$tgSvcStarted = `$true
                        }
                        elseif (`$svcSt -eq 'StopPending') {
                            `$svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(5))
                            Start-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                            `$tgSvcStarted = `$true
                        }
                        elseif (`$svcSt -ne 'Running') {
                            Start-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                            `$tgSvcStarted = `$true
                        }
                    }
                } catch {
                    `$tgAnyFail = `$true
                }
            }

            # 3. Safety net: restore originalFmaxMhz if SMU FMax was left clamped (<= fmaxClampUpperBoundMhz)
            if (`$null -ne `$tgOrigFmax -and [int]`$tgOrigFmax -ge 4000 -and [int]`$tgOrigFmax -le 8000) {
                try {
                    `$applyDir = Split-Path -Path `$applyScript -Parent
                    `$smuCands = @(
                        (Join-Path `$applyDir 'SmuCtl\SmuCtl.exe'),
                        (Join-Path (Split-Path -Path `$applyDir -Parent) 'bin\SmuCtl\SmuCtl.exe')
                    )
                    if (-not [string]::IsNullOrWhiteSpace(`$env:ProgramData)) {
                        `$smuCands += (Join-Path `$env:ProgramData 'Undervolty\SmuCtl\SmuCtl.exe')
                    }
                    `$tgSmuExe = ''
                    foreach (`$sc in `$smuCands) {
                        if (-not [string]::IsNullOrWhiteSpace(`$sc) -and (Test-Path -Path `$sc)) {
                            `$tgSmuExe = `$sc
                            break
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace(`$tgSmuExe)) {
                        `$global:LASTEXITCODE = 0
                        `$tgInfoRaw = (& `$tgSmuExe info 2>`$null | Out-String).Trim()
                        if (`$LASTEXITCODE -eq 0 -and (-not [string]::IsNullOrWhiteSpace(`$tgInfoRaw))) {
                            `$tgInfoObj = `$tgInfoRaw | ConvertFrom-Json -ErrorAction Stop
                            `$curFm = [int](Get-SafeProp (Get-SafeProp `$tgInfoObj 'pbo' `$null) 'fmaxMhz' 0)
                            if (`$curFm -gt 0 -and `$curFm -le `$tgClampUpper -and `$curFm -lt [int]`$tgOrigFmax) {
                                `$global:LASTEXITCODE = 0
                                & `$tgSmuExe set-pbo --fmax "`$([int]`$tgOrigFmax)" 2>`$null | Out-Null
                                if (`$LASTEXITCODE -eq 0) { `$tgFmaxRestored = `$true }
                                else { `$tgAnyFail = `$true }
                            }
                        }
                    }
                } catch {}
            }
        }

        if (-not `$tgAnyFail) {
            Remove-Item -Path `$tuningGuardPath -Force -ErrorAction SilentlyContinue
            Write-BootLog -Level 'INFO' -Message "Self-healed stale tuning_service_guard.json (parkingRestored=`$tgRestoredPower, amd3dvcacheSvcStarted=`$tgSvcStarted, fmaxRestored=`$tgFmaxRestored)."
        }
        else {
            Write-BootLog -Level 'WARN' -Message "Stale tuning_service_guard.json restore partially failed (parkingRestored=`$tgRestoredPower, amd3dvcacheSvcStarted=`$tgSvcStarted, fmaxRestored=`$tgFmaxRestored); keeping guard file intact for next retry."
        }
    }
}

`$metaObj = Read-JsonSafe -Path `$metaPath

# 1. Task Manager StartupApproved\Run Check: if owner disabled Undervolty in Task Manager Startup Apps, stay at stock CO=0!
`$approvalPath = ''
if (-not [string]::IsNullOrWhiteSpace(`$StartupApprovedRegPathOverride)) {
    `$approvalPath = `$StartupApprovedRegPathOverride
}
elseif (`$null -ne `$metaObj) {
    `$ownerSid = [string](Get-SafeProp `$metaObj 'ownerUserSid' '')
    if (-not [string]::IsNullOrWhiteSpace(`$ownerSid)) {
        `$approvalPath = "Registry::HKEY_USERS\`$ownerSid\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
    }
}
if (-not [string]::IsNullOrWhiteSpace(`$approvalPath)) {
    try {
        if (Test-Path -Path `$approvalPath) {
            `$apProps = Get-ItemProperty -Path `$approvalPath -Name 'Undervolty' -ErrorAction SilentlyContinue
            `$apPropEntry = if (`$null -ne `$apProps) { `$apProps.PSObject.Properties['Undervolty'] } else { `$null }
            `$apBytes = if (`$null -ne `$apPropEntry) { `$apPropEntry.Value } else { `$null }
            if (`$apBytes -is [System.Array] -and `$apBytes.Length -gt 0 -and (([int]`$apBytes[0] -band 1) -eq 1)) {
                Write-BootLog -Level 'INFO' -Message 'Paused via Windows Task Manager Startup Apps toggle — keeping stock CO=0'
                Update-BootMeta -Patch @{ lastGuardStatus = 'PAUSED_TASK_MANAGER'; updatedUtc = [DateTime]::UtcNow.ToString('O') }
                exit 0
            }
        }
    } catch {}
}

if (-not (Test-Path `$applyScript)) {
    Write-BootLog -Level 'ERROR' -Message "Target profile script not found: `$applyScript"
    exit 1
}

# 2. Anti-Bootloop, Post-Crash Hold & CPU-Swap Sentinel Check
if (Test-Path `$guardPath) {
    `$prevStatus = 'ARMED'
    `$prevTime = 'unknown'
    try {
        `$prev = Read-JsonSafe -Path `$guardPath
        if (`$null -ne `$prev) {
            `$prevStatus = [string](Get-SafeProp `$prev 'status' 'ARMED')
            `$prevTime = ConvertTo-IsoUtcSafe (Get-SafeProp `$prev 'appliedUtc' 'unknown')
        }
    } catch {}

    if (`$prevStatus -eq 'CPU_CHANGED') {
        Write-BootLog -Level 'WARN' -Message "CPU SWAP GUARD ACTIVE (status=CPU_CHANGED). Skipping boot overclock until you run Undervolty on the new CPU and re-install Boot Auto-Apply."
        exit 0
    }
    if (`$prevStatus -eq 'POST_CRASH_HOLD') {
        Write-BootLog -Level 'WARN' -Message "POST-CRASH HOLD ACTIVE (status=POST_CRASH_HOLD). Keeping stock CO=0 until you dial a safer CO margin or dismiss the crash alert."
        exit 0
    }
    if (`$prevStatus -eq 'ARMED' -or `$prevStatus -eq 'TRIPPED') {
        `$nowIso = [DateTime]::UtcNow.ToString('O')
        `$tripReason = "Previous boot did not survive the ${WindowMinutes}-minute stability guard (armed at `$prevTime)."
        Write-BootLog -Level 'WARN' -Message "ANTI-BOOTLOOP GUARD TRIGGERED (previous status=`$prevStatus at `$prevTime). System crashed/rebooted within ${WindowMinutes}m of applying offsets. SKIPPING overclock apply to protect Windows boot stability!"
        Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
            status             = 'TRIPPED'
            previousAppliedUtc = `$prevTime
            trippedUtc         = `$nowIso
            bootTimeUtc        = `$bootUtc
            reason             = `$tripReason
        })
        `$prevAdd = if (`$null -ne `$metaObj) { [int](Get-SafeProp `$metaObj 'userSafetyAddCo' 0) } else { 0 }
        `$existingAlert = Read-JsonSafe -Path `$alertPath
        `$existingAlertBoot = ConvertTo-IsoUtcSafe (Get-SafeProp `$existingAlert 'bootTimeUtc' '')
        `$alreadyHandled = (`$null -ne `$existingAlert -and `$existingAlertBoot -eq `$bootUtc)
        if (-not `$alreadyHandled) {
            Save-JsonFileAtomic -Path `$alertPath -Data ([ordered]@{
                active                  = `$true
                acknowledged            = `$false
                detectedUtc             = `$nowIso
                bootTimeUtc             = `$bootUtc
                cpuName                 = if (`$null -ne `$metaObj) { [string](Get-SafeProp `$metaObj 'cpuName' '') } else { '' }
                previousCoMap           = if (`$null -ne `$metaObj) { [string](Get-SafeProp `$metaObj 'coMap' '') } else { '' }
                previousSafetyAddCo     = `$prevAdd
                recommendedSafetyAddCo  = [Math]::Min(15, `$prevAdd + 2)
                attributedCore          = -1
                hasWhea                 = `$false
                bugCheckCount           = 0
                unexpectedShutdownCount = 1
                reason                  = `$tripReason
            })
        }
        Update-BootMeta -Patch @{
            lastGuardStatus         = 'TRIPPED'
            lastTrippedUtc          = `$nowIso
            lastHandledCrashBootUtc = `$bootUtc
            updatedUtc              = `$nowIso
        }
        exit 0
    }
}

# 2b. Pre-Forensics CPU-Swap Identity Guard:
#     If the physical CPU in the socket changed, disable the old CPU's boot task immediately
#     and record CPU_CHANGED BEFORE running post-crash forensics (so a monitor/CMOS reset during
#     the CPU-swap boot never creates a bogus POST_CRASH_HOLD offering to re-apply the old CPU's CO!).
if (`$null -ne `$metaObj) {
    `$metaCpuName = (([string](Get-SafeProp `$metaObj 'cpuName' '')) -replace '\s+', ' ').Trim()
    `$metaCpuidRaw = (([string](Get-SafeProp `$metaObj 'cpuid' '')) -replace '^0x', '').Trim().ToUpperInvariant()
    `$metaCpuid8 = if (`$metaCpuidRaw.Length -gt 8) { `$metaCpuidRaw.Substring(`$metaCpuidRaw.Length - 8) } else { `$metaCpuidRaw }
    `$metaPhysCores = [int](Get-SafeProp `$metaObj 'physicalCores' 0)

    `$liveCpuName = ''
    `$liveCpuid8 = ''
    `$livePhysCores = 0
    if (-not [string]::IsNullOrWhiteSpace(`$MockLiveCpuJsonPath) -and (Test-Path -Path `$MockLiveCpuJsonPath)) {
        `$mockCpuObj = Read-JsonSafe -Path `$MockLiveCpuJsonPath
        if (`$null -ne `$mockCpuObj) {
            `$liveCpuName = (([string](Get-SafeProp `$mockCpuObj 'cpuName' '')) -replace '\s+', ' ').Trim()
            `$lCid = (([string](Get-SafeProp `$mockCpuObj 'cpuid' '')) -replace '^0x', '').Trim().ToUpperInvariant()
            `$liveCpuid8 = if (`$lCid.Length -gt 8) { `$lCid.Substring(`$lCid.Length - 8) } else { `$lCid }
            `$livePhysCores = [int](Get-SafeProp `$mockCpuObj 'physicalCores' 0)
        }
    }
    elseif ([string]::IsNullOrWhiteSpace(`$MockForensicsJsonPath) -and (-not [string]::IsNullOrWhiteSpace(`$metaCpuName))) {
        try {
            `$liveProc = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
            if (`$null -ne `$liveProc) {
                `$liveCpuName = (([string](Get-SafeProp `$liveProc 'Name' '')) -replace '\s+', ' ').Trim()
                `$lCid = (([string](Get-SafeProp `$liveProc 'ProcessorId' '')) -replace '^0x', '').Trim().ToUpperInvariant()
                `$liveCpuid8 = if (`$lCid.Length -gt 8) { `$lCid.Substring(`$lCid.Length - 8) } else { `$lCid }
                `$livePhysCores = [int](Get-SafeProp `$liveProc 'NumberOfCores' 0)
            }
        } catch {}
    }

    `$preCpuMismatchReasons = [System.Collections.Generic.List[string]]::new()
    if ((-not [string]::IsNullOrWhiteSpace(`$metaCpuName)) -and (-not [string]::IsNullOrWhiteSpace(`$liveCpuName)) -and (`$metaCpuName -ine `$liveCpuName)) {
        `$preCpuMismatchReasons.Add("CPU changed (bound '`$metaCpuName' vs live '`$liveCpuName')")
    }
    if ((-not [string]::IsNullOrWhiteSpace(`$metaCpuid8)) -and (-not [string]::IsNullOrWhiteSpace(`$liveCpuid8)) -and (`$metaCpuid8 -ine `$liveCpuid8)) {
        `$preCpuMismatchReasons.Add("CPUID changed (bound '`$metaCpuid8' vs live '`$liveCpuid8')")
    }
    if (`$metaPhysCores -gt 0 -and `$livePhysCores -gt `$metaPhysCores) {
        `$preCpuMismatchReasons.Add("Core count increased (bound `$metaPhysCores vs live `$livePhysCores)")
    }

    if (`$preCpuMismatchReasons.Count -gt 0) {
        `$swapDetail = 'CPU_SWAP_DETECTED: ' + (`$preCpuMismatchReasons -join '; ')
        `$swapNowIso = [DateTime]::UtcNow.ToString('O')
        Write-BootLog -Level 'WARN' -Message "CPU SWAP DETECTED BEFORE APPLY — SKIPPING OVERCLOCK & AUTO-DISABLING BOOT TASK: `$swapDetail"
        Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
            status      = 'CPU_CHANGED'
            detectedUtc = `$swapNowIso
            reason      = `$swapDetail
        })
        if (Test-Path -Path `$alertPath) {
            try {
                `$staleAlert = Read-JsonSafe -Path `$alertPath -AsHashtable
                if (`$null -ne `$staleAlert) {
                    `$staleAlert['active'] = `$false
                    `$staleAlert['acknowledged'] = `$true
                    `$staleAlert['resolvedUtc'] = `$swapNowIso
                    Save-JsonFileAtomic -Path `$alertPath -Data `$staleAlert
                }
            } catch {}
        }
        Update-BootMeta -Patch @{
            installed       = `$false
            status          = 'DISABLED_CPU_CHANGED'
            lastGuardStatus = 'CPU_CHANGED'
            detail          = `$swapDetail
            updatedUtc      = `$swapNowIso
        }
        if (-not `$SkipSystemTaskCheck) {
            try { Disable-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue | Out-Null } catch {}
        }
        exit 0
    }
}

# 3. Post-Crash OS Event Log Forensics Guard:
#    Catches BSODs, hard resets, and WHEA-Logger hardware errors occurring AFTER the 3-minute guard cleared!
#    CRITICAL: Query from lastAppliedUtc through UtcNow (NOT capped at bootTimeUtc), because Windows writes
#    Kernel-Power 41, EventLog 6008, WER/BugCheck 1001, and BERT WHEA records during early startup of the new boot!
if (`$null -ne `$metaObj) {
    `$lastAppVal = Get-SafeProp `$metaObj 'lastAppliedUtc' `$null
    `$lastAppDt = ConvertFrom-UtcSafe -Value `$lastAppVal
    `$lastAppStr = ConvertTo-IsoUtcSafe `$lastAppVal
    `$lastHandledCrashBoot = ConvertTo-IsoUtcSafe (Get-SafeProp `$metaObj 'lastHandledCrashBootUtc' '')
    if (`$lastAppDt -gt [DateTime]::MinValue -and `$bootUtc -ne `$lastHandledCrashBoot) {
        if (`$bootDtUtc -gt `$lastAppDt) {
            # Load exact hardware APIC->Core map from state.json if available
            `$apicMap = @{}
            `$tpc = 2
            `$physCores = 16
            `$stForApic = Read-JsonSafe -Path `$statePath -AsHashtable
            if (`$null -ne `$stForApic) {
                `$hwSec = Get-SafeProp `$stForApic 'hardware' `$null
                if (`$null -ne `$hwSec) {
                    `$tpc = [Math]::Max(1, [int](Get-SafeProp `$hwSec 'threadsPerCore' 2))
                    `$physCores = [Math]::Max(1, [int](Get-SafeProp `$hwSec 'physicalCores' 16))
                    `$rawMap = Get-SafeProp `$hwSec 'apicToCoreMap' `$null
                    if (`$rawMap -is [System.Collections.IDictionary]) {
                        foreach (`$mk in `$rawMap.Keys) { `$apicMap["`$mk"] = [int]`$rawMap[`$mk] }
                    }
                }
            }

            `$hasWhea = `$false
            `$wheaCount = 0
            `$bugCheckCount = 0
            `$unexpectedShutdownCount = 0
            `$attributedCore = -1

            if (-not [string]::IsNullOrWhiteSpace(`$MockForensicsJsonPath) -and (Test-Path -Path `$MockForensicsJsonPath)) {
                `$mockF = Read-JsonSafe -Path `$MockForensicsJsonPath
                if (`$null -ne `$mockF) {
                    foreach (`$we in @(Get-SafeProp `$mockF 'wheaEvents' @())) {
                        `$evDt = ConvertFrom-UtcSafe -Value (Get-SafeProp `$we 'timeUtc' `$null)
                        if (`$evDt -gt [DateTime]::MinValue -and `$evDt -lt `$lastAppDt) { continue }
                        `$wheaCount++
                        `$hasWhea = `$true
                        if (`$attributedCore -lt 0) {
                            `$lcVal = Get-SafeProp `$we 'logicalCore' `$null
                            if (`$null -ne `$lcVal -and [int]`$lcVal -ge 0) {
                                `$attributedCore = [int]`$lcVal
                            } else {
                                `$aidVal = [int](Get-SafeProp `$we 'apicId' -1)
                                `$mapped = Convert-ApicToCore -ApicId `$aidVal -ApicMap `$apicMap -ThreadsPerCore `$tpc -PhysicalCores `$physCores
                                if (`$mapped -ge 0) { `$attributedCore = `$mapped }
                            }
                        }
                    }
                    foreach (`$se in @(Get-SafeProp `$mockF 'systemEvents' @())) {
                        `$evDt = ConvertFrom-UtcSafe -Value (Get-SafeProp `$se 'timeUtc' `$null)
                        if (`$evDt -gt [DateTime]::MinValue -and `$evDt -lt `$lastAppDt) { continue }
                        `$evId = [int](Get-SafeProp `$se 'eventId' 0)
                        `$prov = [string](Get-SafeProp `$se 'provider' '')
                        if (`$evId -eq 1001 -and `$prov -match 'BugCheck|WER') { `$bugCheckCount++ }
                        elseif ((`$evId -eq 41 -and `$prov -eq 'Microsoft-Windows-Kernel-Power') -or (`$evId -eq 6008 -and `$prov -eq 'EventLog')) { `$unexpectedShutdownCount++ }
                    }
                }
            }
            elseif (-not `$SkipEventLogForensics) {
                `$startLocal = `$lastAppDt.ToLocalTime()
                try {
                    `$wheaEvs = @(Get-WinEvent -FilterHashtable @{
                        LogName      = 'System'
                        ProviderName = 'Microsoft-Windows-WHEA-Logger'
                        StartTime    = `$startLocal
                    } -ErrorAction SilentlyContinue | Where-Object { `$null -ne `$_ })
                    foreach (`$ev in `$wheaEvs) {
                        if (`$ev.Id -notin @(18, 19, 20, 46, 47)) { continue }
                        `$wheaCount++
                        `$hasWhea = `$true
                        if (`$attributedCore -lt 0) {
                            `$apicId = -1
                            try {
                                `$xml = [System.Xml.XmlDocument]::new()
                                `$xml.LoadXml([string]`$ev.ToXml())
                                `$dNodes = `$xml.SelectNodes('//*[local-name()="Data"]')
                                if (`$null -ne `$dNodes) {
                                    foreach (`$dn in `$dNodes) {
                                        if (`$null -ne `$dn -and (`$dn -is [System.Xml.XmlElement]) -and `$dn.GetAttribute('Name') -eq 'ApicId') {
                                            `$tVal = ([string]`$dn.InnerText).Trim()
                                            if (`$tVal -match '^\d+$') { `$apicId = [int]`$tVal }
                                        }
                                    }
                                }
                            } catch {}
                            if (`$apicId -lt 0) {
                                `$evMsg = [string](Get-SafeProp `$ev 'Message' '')
                                if (`$evMsg -match 'APIC[\s\-]*ID\s*[:=]\s*(\d+)') { `$apicId = [int]`$Matches[1] }
                            }
                            `$mapped = Convert-ApicToCore -ApicId `$apicId -ApicMap `$apicMap -ThreadsPerCore `$tpc -PhysicalCores `$physCores
                            if (`$mapped -ge 0) { `$attributedCore = `$mapped }
                        }
                    }
                } catch {}

                try {
                    `$sysEvs = @(Get-WinEvent -FilterHashtable @{
                        LogName   = 'System'
                        Id        = @(41, 6008, 1001)
                        StartTime = `$startLocal
                    } -ErrorAction SilentlyContinue | Where-Object { `$null -ne `$_ })
                    foreach (`$ev in `$sysEvs) {
                        `$evProv = [string](Get-SafeProp `$ev 'ProviderName' '')
                        if (`$ev.Id -eq 1001 -and `$evProv -match 'BugCheck|WER') {
                            `$bugCheckCount++
                        }
                        elseif ((`$ev.Id -eq 41 -and `$evProv -eq 'Microsoft-Windows-Kernel-Power') -or (`$ev.Id -eq 6008 -and `$evProv -eq 'EventLog')) {
                            `$unexpectedShutdownCount++
                        }
                    }
                } catch {}
            }

            if (`$hasWhea -or `$bugCheckCount -gt 0 -or `$unexpectedShutdownCount -gt 0) {
                `$nowIso = [DateTime]::UtcNow.ToString('O')
                `$prevAdd = [int](Get-SafeProp `$metaObj 'userSafetyAddCo' 0)
                `$parts = [System.Collections.Generic.List[string]]::new()
                if (`$hasWhea) {
                    `$cTag = if (`$attributedCore -ge 0) { " (Core `$attributedCore)" } else { '' }
                    `$parts.Add("WHEA=`$wheaCount`$cTag")
                }
                if (`$bugCheckCount -gt 0) { `$parts.Add("BugCheck=`$bugCheckCount") }
                if (`$unexpectedShutdownCount -gt 0) { `$parts.Add("UnexpectedShutdown=`$unexpectedShutdownCount") }
                `$crashReason = "Post-crash OS forensics detected " + (`$parts -join ', ') + " since last CO apply (`$lastAppStr). Holding safely at stock CO=0."

                Write-BootLog -Level 'WARN' -Message "POST-CRASH FORENSICS GUARD TRIGGERED: `$crashReason"
                Save-JsonFileAtomic -Path `$alertPath -Data ([ordered]@{
                    active                  = `$true
                    acknowledged            = `$false
                    detectedUtc             = `$nowIso
                    bootTimeUtc             = `$bootUtc
                    cpuName                 = [string](Get-SafeProp `$metaObj 'cpuName' '')
                    previousCoMap           = [string](Get-SafeProp `$metaObj 'coMap' '')
                    previousSafetyAddCo     = `$prevAdd
                    recommendedSafetyAddCo  = [Math]::Min(15, `$prevAdd + 2)
                    attributedCore          = `$attributedCore
                    hasWhea                 = `$hasWhea
                    bugCheckCount           = `$bugCheckCount
                    unexpectedShutdownCount = `$unexpectedShutdownCount
                    reason                  = `$crashReason
                })
                Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
                    status      = 'POST_CRASH_HOLD'
                    detectedUtc = `$nowIso
                    bootTimeUtc = `$bootUtc
                    reason      = `$crashReason
                })
                Update-BootMeta -Patch @{
                    lastGuardStatus         = 'POST_CRASH_HOLD'
                    lastHandledCrashBootUtc = `$bootUtc
                    updatedUtc              = `$nowIso
                }
                exit 0
            }
        }
    }
}

# 4. Record ARMED sentinel on disk (flushed) BEFORE touching SMU
Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
    status             = 'ARMED'
    appliedUtc         = [DateTime]::UtcNow.ToString('O')
    bootTimeUtc        = `$bootUtc
    guardWindowMinutes = $WindowMinutes
    profileScript      = `$applyScript
})
Write-BootLog -Level 'INFO' -Message "Guard ARMED; verifying CPU identity and applying boot overclock profile (`$applyScript)..."

# 5. Apply winning profile (retry up to 3x in case PawnIO driver is still initializing; NEVER retry exit code 42 CPU_SWAP_DETECTED or 43 BCLK_DRIFT_DETECTED!)
`$applied = `$false
`$cpuSwapped = `$false
`$bclkDrifted = `$false
`$lastErr = ''
for (`$attempt = 1; `$attempt -le 3; `$attempt++) {
    try {
        `$global:LASTEXITCODE = 0
        `$applyOut = (& `$applyScript 2>&1 | Out-String).Trim()
        `$exitVar = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction SilentlyContinue
        `$exitCode = if (`$null -eq `$exitVar) { 0 } else { [int]`$exitVar }
        if (`$exitCode -eq 42 -or `$applyOut -match 'CPU_SWAP_DETECTED') {
            `$cpuSwapped = `$true
            `$lastErr = if (`$applyOut) { `$applyOut } else { 'CPU model/CPUID/silicon vector mismatch detected (exit 42).' }
            break
        }
        if (`$exitCode -eq 43 -or `$applyOut -match 'BCLK_DRIFT_DETECTED') {
            `$bclkDrifted = `$true
            `$lastErr = if (`$applyOut) { `$applyOut } else { 'Live BCLK differs from tuned profile BCLK by >= 0.5 MHz (exit 43).' }
            break
        }
        if (`$exitCode -eq 0) {
            `$applied = `$true
            break
        }
        `$lastErr = if (`$applyOut) { "Exit code `${exitCode}: `$applyOut" } else { "Exit code `$exitCode" }
    }
    catch {
        `$lastErr = `$_.Exception.Message
        if (`$lastErr -match 'CPU_SWAP_DETECTED') {
            `$cpuSwapped = `$true
            break
        }
        if (`$lastErr -match 'BCLK_DRIFT_DETECTED') {
            `$bclkDrifted = `$true
            break
        }
    }
    Write-BootLog -Level 'WARN' -Message "Apply attempt `$attempt/3 failed (`$lastErr); waiting 5s before retry..."
    Start-Sleep -Seconds 5
}

if (`$bclkDrifted) {
    Write-BootLog -Level 'WARN' -Message "BCLK / eCLK DRIFT DETECTED — KEEPING STOCK CO=0 FOR THIS BOOT: `$lastErr"
    Remove-Item -Path `$guardPath -Force -ErrorAction SilentlyContinue
    Update-BootMeta -Patch @{
        lastGuardStatus = 'BCLK_DRIFT_HOLD'
        detail          = `$lastErr
        updatedUtc      = [DateTime]::UtcNow.ToString('O')
    }
    exit 0
}

if (`$cpuSwapped) {
    Write-BootLog -Level 'WARN' -Message "CPU SWAP / HARDWARE CHANGE DETECTED — SKIPPING OVERCLOCK & AUTO-DISABLING BOOT TASK: `$lastErr"
    Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
        status      = 'CPU_CHANGED'
        detectedUtc = [DateTime]::UtcNow.ToString('O')
        reason      = `$lastErr
    })
    Update-BootMeta -Patch @{
        installed       = `$false
        status          = 'DISABLED_CPU_CHANGED'
        lastGuardStatus = 'CPU_CHANGED'
        detail          = `$lastErr
        updatedUtc      = [DateTime]::UtcNow.ToString('O')
    }
    if (-not `$SkipSystemTaskCheck) {
        try { Disable-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue | Out-Null } catch {}
    }
    exit 0
}

if (-not `$applied) {
    Write-BootLog -Level 'ERROR' -Message "Failed to apply boot overclock after 3 attempts (`$lastErr). Clearing guard sentinel."
    Remove-Item -Path `$guardPath -Force -ErrorAction SilentlyContinue
    exit 1
}

`$appliedNowUtc = [DateTime]::UtcNow.ToString('O')
Update-BootMeta -Patch @{
    lastAppliedUtc  = `$appliedNowUtc
    lastBootTimeUtc = `$bootUtc
    lastGuardStatus = 'ARMED'
    updatedUtc      = `$appliedNowUtc
}
Write-BootLog -Level 'OK' -Message "Boot overclock applied successfully! Monitoring stability for ${WindowMinutes} minutes before clearing anti-bootloop guard..."

# 6. Survive the guard window, then clear sentinel cleanly
if (`$guardSec -gt 0) {
    Start-Sleep -Seconds `$guardSec
}
Remove-Item -Path `$guardPath -Force -ErrorAction SilentlyContinue
`$verifiedNowUtc = [DateTime]::UtcNow.ToString('O')
Update-BootMeta -Patch @{
    lastVerifiedStableUtc = `$verifiedNowUtc
    lastGuardStatus       = 'VERIFIED_STABLE'
    updatedUtc            = `$verifiedNowUtc
}
Write-BootLog -Level 'OK' -Message "System remained stable for ${WindowMinutes} minutes — anti-bootloop guard cleared cleanly."
exit 0
"@

    $parent = Split-Path -Path $TargetWrapperPath -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Set-Content -Path $TargetWrapperPath -Value $wrapperContent -Encoding utf8NoBOM
}

# Self-heal legacy console-flashing Undervolty-UI scheduled task whenever running elevated outside temp test sandboxes
if ($isAdmin -and [string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and $PSCmdlet.ParameterSetName -ne 'Status') {
    [void](Repair-LegacyUndervoltyUiTask -RootPath $repoRoot -Quiet:$Json)
}

# ==============================================================================
# MODE 1: -Status (optional -Json) — Unified Get-BootAutoApplyStatus
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Status') {
    $bootSt = Get-BootAutoApplyStatus -Config $cfg
    if ($Json) {
        Write-Output ($bootSt | ConvertTo-Json -Depth 8 -Compress)
        exit 0
    }

    Write-Host ""
    Write-Host "=== Boot Overclock Auto-Apply Status (CPU-Swap & Post-Crash Protected) ===" -ForegroundColor Cyan
    $stColor = switch ($bootSt.severity) {
        'ok'   { 'Green' }
        'warn' { 'Yellow' }
        'err'  { 'Red' }
        default { 'Gray' }
    }
    Write-Host "Effective State   : $($bootSt.statusLabel) [$($bootSt.effectiveState)]" -ForegroundColor $stColor
    Write-Host "  Detail          : $($bootSt.detail)" -ForegroundColor Gray

    if ($bootSt.taskFound) {
        Write-Host "Scheduled Task    : REGISTERED ($taskName | State=$($bootSt.taskState))" -ForegroundColor $(if ($bootSt.taskEnabled) { 'Green' } else { 'Yellow' })
    }
    elseif ($bootSt.installed) {
        $delayVal = if ($null -ne $bootSt.meta) { [int](Get-Prop $bootSt.meta 'delaySeconds' 30) } else { 30 }
        Write-Host "Scheduled Task    : REGISTERED ($taskName — SYSTEM AtStartup +${delayVal}s; hidden non-elevated)" -ForegroundColor Green
    }
    else {
        Write-Host "Scheduled Task    : NOT INSTALLED" -ForegroundColor Yellow
    }

    Write-Host "Task Mgr Startup  : $(if ($bootSt.startupApprovedEnabled) { 'ENABLED' } else { 'DISABLED (paused in Task Manager Startup Apps)' })" -ForegroundColor $(if ($bootSt.startupApprovedEnabled) { 'Green' } else { 'Yellow' })
    Write-Host "Profile Script    : $(if ($bootSt.applyScriptExists) { "READY ($applyScript)" } else { "MISSING ($applyScript)" })" -ForegroundColor $(if ($bootSt.applyScriptExists) { 'Green' } else { 'Yellow' })
    Write-Host "Safe Wrapper      : $(if ($bootSt.wrapperExists) { "PRESENT ($wrapperPath)" } else { 'Not generated yet' })" -ForegroundColor Gray

    if ($null -ne $bootSt.meta) {
        $bCpu = [string](Get-Prop $bootSt.meta 'cpuName' '')
        $bCpuid = [string](Get-Prop $bootSt.meta 'cpuid' '')
        $bCores = [int](Get-Prop $bootSt.meta 'physicalCores' 0)
        $bMap = [string](Get-Prop $bootSt.meta 'coMap' '')
        $bAdd = [int](Get-Prop $bootSt.meta 'userSafetyAddCo' 0)
        if ($bCpu) { Write-Host "Bound CPU Guard   : $bCpu ($bCores cores, CPUID=$bCpuid)" -ForegroundColor Cyan }
        if ($bMap) { Write-Host "Target CO Profile : $bMap (Safety Dial: +$bAdd)" -ForegroundColor Cyan }
        $lastVer = [string](Get-Prop $bootSt.meta 'lastVerifiedStableUtc' '')
        $lastApp = [string](Get-Prop $bootSt.meta 'lastAppliedUtc' '')
        if ($lastVer) {
            Write-Host "Last 3m Verified  : $lastVer (Applied & survived 3-minute guard!)" -ForegroundColor Green
        } elseif ($lastApp) {
            Write-Host "Last Applied      : $lastApp" -ForegroundColor Yellow
        }
    }

    $gColor = if ($bootSt.guardStatus -in @('TRIPPED', 'POST_CRASH_HOLD', 'CPU_CHANGED')) { 'Red' } elseif ($bootSt.guardStatus -eq 'ARMED') { 'Yellow' } else { 'Green' }
    Write-Host "Anti-Bootloop     : $($bootSt.guardStatus)$(if ($bootSt.guardReason) { " — $($bootSt.guardReason)" })" -ForegroundColor $gColor

    if ($bootSt.postCrashAlertActive -and $null -ne $bootSt.postCrashAlert) {
        Write-Host "Post-Crash Alert  : ACTIVE — $(Get-Prop $bootSt.postCrashAlert 'reason' '')" -ForegroundColor Red
        Write-Host "  Recommended     : Run Install-BootOverclock.ps1 -SetSafetyMargin $(Get-Prop $bootSt.postCrashAlert 'recommendedSafetyAddCo' 2) -ReArmBoot" -ForegroundColor Yellow
    }

    $smuExe = $cfg.Paths.SmuCtlExe
    if ($isAdmin -and (Test-Path -Path $smuExe)) {
        try {
            $coRaw = (& $smuExe get-co 2>&1 | Out-String)
            $coObj = $coRaw | ConvertFrom-Json
            if ($coObj -and $coObj.ok -and $coObj.cores) {
                $liveStr = (@($coObj.cores | ForEach-Object { "$($_.logicalCore):$($_.offset)" }) -join ',')
                Write-Host "Live Silicon CO   : $liveStr  (verified straight from Ryzen SMU!)" -ForegroundColor Green
            }
        } catch {}
    }
    elseif (Test-Path -Path $smuExe) {
        Write-Host "Live Silicon CO   : Run elevated '.\bin\SmuCtl\SmuCtl.exe get-co' to read active SMU offsets directly." -ForegroundColor Gray
    }

    if (Test-Path $logPath) {
        Write-Host ""
        Write-Host "Recent boot_apply.log entries:" -ForegroundColor Cyan
        Get-Content -Path $logPath -Tail 8 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
    }
    Write-Host ""
    exit 0
}

# ==============================================================================
# MODE 2: -SetSafetyMargin <0..15> (Non-Destructive Safety Margin Dial)
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'SetSafetyMargin') {
    New-Item -ItemType Directory -Force -Path $stateDir, $logsDir, $reportsDir | Out-Null
    $dialRes = Set-SafetyMarginDial -Config $cfg -UserSafetyAddCo $SetSafetyMargin `
        -CoreAdjustMap $CoreAdjustMap -ResetPerCoreAdjustments:$ResetPerCoreAdjustments

    $artifacts = Export-FinalArtifacts -Config $cfg -State $dialRes.State

    # Clear any POST_CRASH_HOLD / TRIPPED guard and acknowledge post_crash_alert.json
    if (Test-Path -Path $guardPath) {
        $gObj = Read-JsonShared -Path $guardPath
        $gSt = if ($null -ne $gObj) { [string](Get-Prop $gObj 'status' '') } else { '' }
        if ($gSt -in @('POST_CRASH_HOLD', 'TRIPPED', 'ARMED', '')) {
            Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
        }
    }
    [void](Set-PostCrashAlertAcknowledged -StateDirPath $stateDir)

    # Update boot_auto_apply.json metadata (preserving existing fields & syncing new coMap / userSafetyAddCo)
    $existingMeta = Read-JsonShared -Path $metaPath -AsHashtable
    if ($null -ne $existingMeta) {
        $targetSum = Get-BootTargetSummaryFromRepo -StateDirPath $stateDir -ApplyScriptPath $applyScript
        $existingMeta['coMap'] = $dialRes.CoMap
        $existingMeta['userSafetyAddCo'] = $SetSafetyMargin
        if (-not [string]::IsNullOrWhiteSpace($targetSum.profileName)) { $existingMeta['profileName'] = $targetSum.profileName }
        if (-not [string]::IsNullOrWhiteSpace($targetSum.siliconVector)) { $existingMeta['siliconVector'] = $targetSum.siliconVector }
        if ([bool](Get-Prop $existingMeta 'installed' $false)) {
            $existingMeta['status'] = 'ACTIVE'
            $existingMeta['lastGuardStatus'] = 'CLEAR'
        }
        $existingMeta['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
        Save-JsonAtomic -Path $metaPath -Data $existingMeta
        [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $existingMeta)
    }

    $reArmed = $false
    if ($isAdmin -and [string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and (-not [string]::IsNullOrWhiteSpace($env:ProgramData))) {
        $pdDir = Join-Path $env:ProgramData 'Undervolty'
        if ((Test-Path -Path $pdDir) -and (Test-Path -Path $applyScript)) {
            try {
                $winMin = if ($null -ne $existingMeta) { [int](Get-Prop $existingMeta 'guardWindowMinutes' 3) } else { 3 }
                [void](Sync-ProgramDataBootArtifacts -SourceApplyScript $applyScript `
                    -RepoSmuDir (Split-Path -Path $cfg.Paths.SmuCtlExe -Parent) `
                    -TargetGuardPath $guardPath -TargetLogPath $logPath -TargetMetaPath $metaPath -WindowMinutes $winMin)
            } catch {}
        }
    }
    if ($ReArmBoot) {
        try {
            $bt = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if ($null -ne $bt) {
                Enable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
                $reArmed = $true
            }
            if (Test-Path -Path $wrapperPath) {
                $winMin = if ($null -ne $existingMeta) { [int](Get-Prop $existingMeta 'guardWindowMinutes' 3) } else { 3 }
                Write-SafeBootWrapper -TargetWrapperPath $wrapperPath -TargetApplyScript $applyScript `
                    -TargetGuardPath $guardPath -TargetLogPath $logPath -WindowMinutes $winMin -TargetMetaPath $metaPath
            }
        } catch {}
    }

    $appliedLive = $false
    if (-not $NoLiveApply) {
        if ($null -eq $artifacts -or [string]::IsNullOrWhiteSpace([string]$artifacts.ApplyScript) -or (-not (Test-Path -Path $artifacts.ApplyScript))) {
            throw "Refusing to apply live silicon offsets: Export-FinalArtifacts did not generate a fresh verified Apply-FinalOverclock.ps1 (state must be COMPLETED)."
        }
        $isRealHostLive = [string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)
        if ($isRealHostLive) {
            [void](Ensure-PawnIoDriverRunning -VendorRoot $cfg.Paths.VendorDir -Quiet)
        }
        $freshApplyScript = [string]$artifacts.ApplyScript
        $applyArgs = @{}
        if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
            $applyArgs['SmuCtlPathOverride'] = $SmuCtlPathOverride
        }
        $global:LASTEXITCODE = 0
        & $freshApplyScript @applyArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Apply-FinalOverclock.ps1 failed with exit code $LASTEXITCODE."
        }
        $appliedLive = $true
        if ($isRealHostLive -and (Test-Path -Path $cfg.Paths.SmuCtlExe)) {
            try {
                $infoRawApply = (& $cfg.Paths.SmuCtlExe info 2>$null | Out-String)
                if ($LASTEXITCODE -eq 0 -and (-not [string]::IsNullOrWhiteSpace($infoRawApply))) {
                    $infoObjApply = $infoRawApply | ConvertFrom-Json
                    if ($null -ne $infoObjApply -and [bool](Get-Prop $infoObjApply 'ok' $false)) {
                        [void](Save-LiveSmuCacheSnapshot -Config $cfg -SmuInfoObject $infoObjApply -Source 'boot_apply')
                    }
                }
            } catch {}
        }
        if ($null -ne $existingMeta) {
            $existingMeta['lastAppliedUtc'] = [DateTime]::UtcNow.ToString('O')
            $existingMeta['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
            Save-JsonAtomic -Path $metaPath -Data $existingMeta
            [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $existingMeta)
        }
    }

    $outObj = [ordered]@{
        ok              = $true
        userSafetyAddCo = $SetSafetyMargin
        coMap           = $dialRes.CoMap
        appliedLive     = $appliedLive
        reArmedBoot     = $reArmed
        applyScript     = $artifacts.ApplyScript
    }
    if ($Json) {
        Write-Output ($outObj | ConvertTo-Json -Depth 6 -Compress)
    }
    else {
        Write-Host "[OK] Safety Margin Dial updated to +$SetSafetyMargin (CO Map: $($dialRes.CoMap))." -ForegroundColor Green
        if ($appliedLive) { Write-Host "     Applied live to Ryzen SMU!" -ForegroundColor Green }
        if ($reArmed) { Write-Host "     Re-armed Boot Auto-Apply task '$taskName'." -ForegroundColor Cyan }
    }
    exit 0
}

# ==============================================================================
# MODE 3: -PauseAtStockNow (Reset live SMU CO=0 without deleting saved tune)
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'PauseAtStockNow') {
    $smuResetOk = $false
    $smuExe = $cfg.Paths.SmuCtlExe
    if (Test-Path -Path $smuExe) {
        $global:LASTEXITCODE = 0
        & $smuExe reset-co 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { $smuResetOk = $true }
    }
    $ackOk = Set-PostCrashAlertAcknowledged -StateDirPath $stateDir

    $outObj = [ordered]@{
        ok               = $true
        smuResetToStock  = $smuResetOk
        alertAcknowledged = $ackOk
        message          = 'Live SMU Curve Optimizer reset to stock CO=0; saved tuning profile preserved.'
    }
    if ($Json) {
        Write-Output ($outObj | ConvertTo-Json -Depth 5 -Compress)
    }
    else {
        Write-Host "[OK] Paused at stock CO=0 (live SMU reset=$smuResetOk; saved tune preserved)." -ForegroundColor Yellow
    }
    exit 0
}

# ==============================================================================
# MODE 4: -DismissCrashAlert (Acknowledge alert & clear POST_CRASH_HOLD guard)
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'DismissCrashAlert') {
    $ackOk = Set-PostCrashAlertAcknowledged -StateDirPath $stateDir
    $clearedGuard = $false
    if (Test-Path -Path $guardPath) {
        $gObj = Read-JsonShared -Path $guardPath
        $gSt = if ($null -ne $gObj) { [string](Get-Prop $gObj 'status' '') } else { '' }
        if ($gSt -in @('POST_CRASH_HOLD', 'TRIPPED')) {
            Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
            $clearedGuard = $true
        }
    }

    $existingMeta = Read-JsonShared -Path $metaPath -AsHashtable
    if ($null -ne $existingMeta) {
        $existingMeta['lastGuardStatus'] = 'CLEAR'
        if ([bool](Get-Prop $existingMeta 'installed' $false)) { $existingMeta['status'] = 'ACTIVE' }
        $existingMeta['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
        Save-JsonAtomic -Path $metaPath -Data $existingMeta
        [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $existingMeta)
    }

    $reArmed = $false
    if ($ReArmBoot) {
        try {
            $bt = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if ($null -ne $bt) {
                Enable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
                $reArmed = $true
            }
        } catch {}
    }

    $appliedLive = $false
    if ($ReApplyAfterDismiss -and (Test-Path -Path $applyScript)) {
        $applyArgs = @{}
        if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
            $applyArgs['SmuCtlPathOverride'] = $SmuCtlPathOverride
        }
        $global:LASTEXITCODE = 0
        & $applyScript @applyArgs
        if ($LASTEXITCODE -ne 0) { throw "Apply-FinalOverclock.ps1 failed with exit code $LASTEXITCODE." }
        $appliedLive = $true
    }

    $outObj = [ordered]@{
        ok                = $true
        alertAcknowledged = $ackOk
        guardCleared      = $clearedGuard
        reArmedBoot       = $reArmed
        appliedLive       = $appliedLive
    }
    if ($Json) {
        Write-Output ($outObj | ConvertTo-Json -Depth 5 -Compress)
    }
    else {
        Write-Host "[OK] Crash alert dismissed (acknowledged=$ackOk, guardCleared=$clearedGuard)." -ForegroundColor Green
    }
    exit 0
}

# ==============================================================================
# MODE 5: -Install
# ==============================================================================
if ($Install) {
    $stCheckObj = $null
    $stCheckStatus = ''
    if ([string]::IsNullOrWhiteSpace($ProfileScriptPath)) {
        $stFileCheck = Join-Path $stateDir 'state.json'
        if (Test-Path -Path $stFileCheck) {
            $stCheckObj = Read-JsonShared -Path $stFileCheck -AsHashtable
            $stCheckStatus = if ($null -ne $stCheckObj) { [string](Get-Prop $stCheckObj 'status' '') } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($stCheckStatus) -and $stCheckStatus -ne 'COMPLETED') {
                throw "Cannot install boot overclock while state.json status is '$stCheckStatus' (must be COMPLETED). Finish a tuning run or activate a verified saved profile first."
            }
        }
        if ((-not (Test-Path $applyScript)) -and $null -ne $stCheckObj -and $stCheckStatus -eq 'COMPLETED') {
            New-Item -ItemType Directory -Force -Path $stateDir, $logsDir, $reportsDir | Out-Null
            [void](Export-FinalArtifacts -Config $cfg -State $stCheckObj)
        }
    }
    if (-not (Test-Path $applyScript)) {
        throw "Cannot install boot overclock: '$applyScript' does not exist yet. Complete a tuning run first so reports\Apply-FinalOverclock.ps1 is generated."
    }

    New-Item -ItemType Directory -Force -Path $stateDir, $logsDir, $reportsDir | Out-Null

    # Clear any old tripped / post-crash guard sentinel & acknowledge alert when user explicitly installs
    if (Test-Path $guardPath) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
    }
    [void](Set-PostCrashAlertAcknowledged -StateDirPath $stateDir)

    Write-SafeBootWrapper -TargetWrapperPath $wrapperPath -TargetApplyScript $applyScript `
        -TargetGuardPath $guardPath -TargetLogPath $logPath -WindowMinutes $GuardWindowMinutes -TargetMetaPath $metaPath

    # Stage ACL-locked copy in %ProgramData%\Undervolty (SYSTEM:F, Administrators:F, Users:RX) so SYSTEM never runs user-writable scripts!
    $execWrapperPath = $wrapperPath
    $execWorkDir = $repoRoot
    if ([string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
        try {
            $pdStaged = Sync-ProgramDataBootArtifacts -SourceApplyScript $applyScript `
                -RepoSmuDir (Split-Path -Path $cfg.Paths.SmuCtlExe -Parent) `
                -TargetGuardPath $guardPath -TargetLogPath $logPath -TargetMetaPath $metaPath -WindowMinutes $GuardWindowMinutes
            if ($null -ne $pdStaged -and (Test-Path -Path $pdStaged.WrapperScript)) {
                $execWrapperPath = $pdStaged.WrapperScript
                $execWorkDir = $pdStaged.ProgramDataDir
            }
        } catch {}
    }

    $pwshPath = Resolve-PwshExecutable
    $quotedPwsh = if ($pwshPath -match '\s' -and $pwshPath -notmatch '^"') { "`"$pwshPath`"" } else { $pwshPath }
    $taskAction = New-ScheduledTaskAction -Execute $quotedPwsh `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$execWrapperPath`"" `
        -WorkingDirectory $execWorkDir

    $isStorePwsh = Test-IsStoreMsixPwshPath -Path $pwshPath
    if ($isStorePwsh) {
        Write-Warning "Detected Microsoft Store MSIX PowerShell ($pwshPath). NT AUTHORITY\SYSTEM cannot execute per-user WindowsApps aliases; registering AtLogOn Highest for current Admin user instead (install Win32 PowerShell 7 via 'winget install Microsoft.PowerShell' for pre-logon SYSTEM execution)."
        $taskTrigger = New-ScheduledTaskTrigger -AtLogOn
        $taskTrigger.Delay = "PT${DelaySeconds}S"
        $currentUserId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUserId -LogonType Interactive -RunLevel Highest
    }
    else {
        $taskTrigger = New-ScheduledTaskTrigger -AtStartup
        $taskTrigger.Delay = "PT${DelaySeconds}S"
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    }
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes ([Math]::Max(10, $GuardWindowMinutes + 5))) `
        -RestartCount 0 -MultipleInstances IgnoreNew

    $legacyTask = Get-ScheduledTask -TaskName $legacyTaskName -ErrorAction SilentlyContinue
    if ($null -ne $legacyTask) {
        Unregister-ScheduledTask -TaskName $legacyTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Register-ScheduledTask -TaskName $taskName -Action $taskAction `
        -Trigger $taskTrigger -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null

    $resolvedSid = if (-not [string]::IsNullOrWhiteSpace($OwnerUserSid)) {
        $OwnerUserSid.Trim()
    } else {
        try { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { '' }
    }

    $prevMeta = Read-JsonShared -Path $metaPath
    $trayRegistered = if ($null -ne $prevMeta) { [bool](Get-Prop $prevMeta 'trayStartupRegistered' $false) } else { $false }
    if ($RegisterTrayStartup) {
        try {
            $trayRegistered = Register-TrayStartupKeys -RootPath $repoRoot -TargetUserSid $resolvedSid
        }
        catch {
            Write-Warning "Could not register tray startup key: $($_.Exception.Message)"
        }
    }

    $prevHandledBoot = if ($null -ne $prevMeta) { [string](Get-Prop $prevMeta 'lastHandledCrashBootUtc' '') } else { '' }
    $targetSummary = Get-BootTargetSummaryFromRepo -StateDirPath $stateDir -ApplyScriptPath $applyScript
    $nowIso = [DateTime]::UtcNow.ToString('O')
    $metaData = [ordered]@{
        installed               = $true
        status                  = 'ACTIVE'
        installedUtc            = $nowIso
        updatedUtc              = $nowIso
        delaySeconds            = $DelaySeconds
        guardWindowMinutes      = $GuardWindowMinutes
        profileName             = $targetSummary.profileName
        cpuName                 = $targetSummary.cpuName
        cpuid                   = $targetSummary.cpuid
        physicalCores           = $targetSummary.physicalCores
        siliconVector           = $targetSummary.siliconVector
        coMap                   = $targetSummary.coMap
        applyScript             = $applyScript
        ownerUserSid            = $resolvedSid
        trayStartupRegistered   = [bool]$trayRegistered
        userSafetyAddCo         = [int]$targetSummary.userSafetyAddCo
        bclkMhz                 = [double]$targetSummary.bclkMhz
        lastHandledCrashBootUtc = $prevHandledBoot
        lastGuardStatus         = 'CLEAR'
    }
    Save-JsonAtomic -Path $metaPath -Data $metaData
    [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $metaData)

    if ($ApplyImmediately) {
        Write-Host "Applying profile immediately to live silicon (-ApplyImmediately)..." -ForegroundColor Cyan
        $isRealHostImm = [string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)
        if ($isRealHostImm) {
            [void](Ensure-PawnIoDriverRunning -VendorRoot $cfg.Paths.VendorDir -Quiet)
        }
        $applyArgs = @{}
        if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
            $applyArgs['SmuCtlPathOverride'] = $SmuCtlPathOverride
        }
        $global:LASTEXITCODE = 0
        & $applyScript @applyArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Apply-FinalOverclock.ps1 failed during -ApplyImmediately (exit $LASTEXITCODE)."
        }
        if ($isRealHostImm -and (Test-Path -Path $cfg.Paths.SmuCtlExe)) {
            try {
                $infoRawImm = (& $cfg.Paths.SmuCtlExe info 2>$null | Out-String)
                if ($LASTEXITCODE -eq 0 -and (-not [string]::IsNullOrWhiteSpace($infoRawImm))) {
                    $infoObjImm = $infoRawImm | ConvertFrom-Json
                    if ($null -ne $infoObjImm -and [bool](Get-Prop $infoObjImm 'ok' $false)) {
                        [void](Save-LiveSmuCacheSnapshot -Config $cfg -SmuInfoObject $infoObjImm -Source 'boot_install')
                    }
                }
            } catch {}
        }
        $metaData['lastAppliedUtc'] = [DateTime]::UtcNow.ToString('O')
        $metaData['updatedUtc'] = $metaData['lastAppliedUtc']
        Save-JsonAtomic -Path $metaPath -Data $metaData
        [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $metaData)
    }

    Write-Host ""
    Write-Host "[OK] Installed silent Boot Overclock Scheduled Task '$taskName'!" -ForegroundColor Green
    Write-Host "     Principal       : NT AUTHORITY\SYSTEM (AtStartup +${DelaySeconds}s delay — runs behind lock screen)" -ForegroundColor Gray
    if ($targetSummary.cpuName) {
        Write-Host "     CPU-Swap Guard  : Bound strictly to $($targetSummary.cpuName) ($($targetSummary.physicalCores)C, CPUID=$($targetSummary.cpuid))" -ForegroundColor Cyan
    }
    if ($trayRegistered) {
        Write-Host "     Tray Startup    : Registered HKCU\...\Run\Undervolty (Task Manager Startup toggle honored)" -ForegroundColor Cyan
    }
    Write-Host "     Profile Script  : $applyScript" -ForegroundColor Gray
    Write-Host "     Safe Wrapper    : $wrapperPath" -ForegroundColor Gray
    Write-Host "     Bootloop Guard  : ${GuardWindowMinutes}-minute stability sentinel + post-crash OS Event Log forensics" -ForegroundColor Cyan
    Write-Host "     Note            : If you swap CPUs, disable Undervolty in Task Manager Startup, or experience an OS crash," -ForegroundColor Yellow
    Write-Host "                       Undervolty automatically SKIPS applying offsets so Windows always boots safely." -ForegroundColor Yellow
    exit 0
}

# ==============================================================================
# MODE 6: -Uninstall
# ==============================================================================
if ($Uninstall) {
    $prevMeta = Read-JsonShared -Path $metaPath
    $prevOwnerSid = if (-not [string]::IsNullOrWhiteSpace($OwnerUserSid)) {
        $OwnerUserSid.Trim()
    } elseif ($null -ne $prevMeta) {
        [string](Get-Prop $prevMeta 'ownerUserSid' '')
    } else { '' }

    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "[OK] Removed Scheduled Task '$taskName'." -ForegroundColor Green
    }
    else {
        Write-Host "[OK] Scheduled Task '$taskName' was not registered." -ForegroundColor Gray
    }
    $legacyTask = Get-ScheduledTask -TaskName $legacyTaskName -ErrorAction SilentlyContinue
    if ($null -ne $legacyTask) {
        Unregister-ScheduledTask -TaskName $legacyTaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "[OK] Removed legacy Scheduled Task '$legacyTaskName'." -ForegroundColor Green
    }
    if (Test-Path $guardPath) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Removed anti-bootloop guard sentinel ($guardPath)." -ForegroundColor Green
    }
    if (Test-Path $metaPath) {
        Remove-Item -Path $metaPath -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Removed boot profile metadata ($metaPath)." -ForegroundColor Green
    }
    if (Test-Path $wrapperPath) {
        Remove-Item -Path $wrapperPath -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Removed safe boot wrapper ($wrapperPath)." -ForegroundColor Green
    }
    if ([string]::IsNullOrWhiteSpace($RuntimeRootOverride) -and (-not [string]::IsNullOrWhiteSpace($env:ProgramData))) {
        foreach ($pdRel in @('boot_profile.json', 'Invoke-BootProfileSafe.ps1', 'Apply-FinalOverclock.ps1')) {
            $pdFile = Join-Path $env:ProgramData "Undervolty\$pdRel"
            if (Test-Path -Path $pdFile) {
                Remove-Item -Path $pdFile -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($RemoveTrayStartup) {
        Unregister-TrayStartupKeys -TargetUserSid $prevOwnerSid
        Write-Host "[OK] Removed Undervolty Windows Startup tray entry." -ForegroundColor Green
    }

    if (-not $KeepLiveSmu) {
        $smuExe = $cfg.Paths.SmuCtlExe
        if (Test-Path -Path $smuExe) {
            try {
                & $smuExe reset-co 2>&1 | Out-Null
                Write-Host "[OK] Reset live volatile SMU Curve Optimizer offsets to stock CO=0." -ForegroundColor Green
            }
            catch {
                Write-Warning "Could not reset live SMU CO to 0: $($_.Exception.Message)"
            }
        }
    }
    exit 0
}

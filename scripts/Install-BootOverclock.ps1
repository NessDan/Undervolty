#Requires -Version 7.0
<#
.SYNOPSIS
    Installs, uninstalls, or inspects an automatic boot-time Curve Optimizer & PBO profile applier
    with built-in anti-bootloop protection (ideal for A620 / locked OEM AM5 motherboards without BIOS CO menus).
.DESCRIPTION
    Registers a silent NT AUTHORITY\SYSTEM AtStartup Scheduled Task ('Undervolty-ApplyBootProfile')
    that runs reports\Invoke-BootProfileSafe.ps1 30 seconds after boot.

    Anti-Bootloop Safety Guard:
      1. Before applying Curve Optimizer / PBO offsets, the wrapper atomically flushes a sentinel file
         (state\boot_apply_guard.json with status='ARMED') to disk.
      2. After applying reports\Apply-FinalOverclock.ps1, the wrapper waits 3 minutes (180 seconds)
         and then deletes the sentinel file.
      3. If Windows crashes or reboots within 3 minutes of applying the profile, the sentinel remains
         'ARMED' on the next boot -> the wrapper detects it, marks it 'TRIPPED', logs a warning to
         logs\boot_apply.log, and SKIPS applying offsets so the system can NEVER bootloop!
.EXAMPLE
    .\scripts\Install-BootOverclock.ps1 -Status
    .\scripts\Install-BootOverclock.ps1 -Install
    .\scripts\Install-BootOverclock.ps1 -Uninstall
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Install', Mandatory)][switch]$Install,
    [Parameter(ParameterSetName = 'Uninstall', Mandatory)][switch]$Uninstall,
    [Parameter(ParameterSetName = 'Status')][switch]$Status,
    [string]$ProfileScriptPath = '',
    [ValidateRange(5, 300)][int]$DelaySeconds = 30,
    [ValidateRange(1, 30)][int]$GuardWindowMinutes = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$repoRoot = Get-RepoRoot
$reportsDir = Join-Path $repoRoot 'reports'
$stateDir = Join-Path $repoRoot 'state'
$logsDir = Join-Path $repoRoot 'logs'
$taskName = 'Undervolty-ApplyBootProfile'
$legacyTaskName = 'UndervoltFinder-ApplyBootProfile'

$applyScript = if (-not [string]::IsNullOrWhiteSpace($ProfileScriptPath)) {
    $ProfileScriptPath
} else {
    Join-Path $reportsDir 'Apply-FinalOverclock.ps1'
}
$wrapperPath = Join-Path $reportsDir 'Invoke-BootProfileSafe.ps1'
$guardPath = Join-Path $stateDir 'boot_apply_guard.json'
$metaPath = Join-Path $stateDir 'boot_auto_apply.json'
$logPath = Join-Path $logsDir 'boot_apply.log'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and ($Install -or $Uninstall)) {
    throw "Install-BootOverclock.ps1 -Install/-Uninstall requires Administrator privileges."
}

function Read-BootAutoApplyMeta {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -Path $Path)) { return $null }
    try {
        $raw = Get-Content -Path $Path -Raw -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            return ($raw | ConvertFrom-Json)
        }
    } catch {}
    return $null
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

    $stFile = Join-Path $StateDirPath 'state.json'
    if (Test-Path -Path $stFile) {
        try {
            $st = Get-Content -Path $stFile -Raw | ConvertFrom-Json
            $profileName = [string](Get-Prop $st 'profileName' '')
            $hw = Get-Prop $st 'hardware' $null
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
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($coMap) -and (Test-Path -Path $ApplyScriptPath)) {
        try {
            $rawApply = Get-Content -Path $ApplyScriptPath -Raw
            if ($rawApply -match '--map\s+"([^"]+)"') { $coMap = $Matches[1] }
        } catch {}
    }

    return [ordered]@{
        profileName   = $profileName
        cpuName       = $cpuName
        cpuid         = $cpuid
        physicalCores = $physCores
        siliconVector = $siliconVec
        coMap         = $coMap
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
# Applies reports\Apply-FinalOverclock.ps1 silently at boot with CPU-swap silicon verification & ${WindowMinutes}-minute anti-bootloop guard.
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'

`$applyScript = '$escapedApply'
`$guardPath   = '$escapedGuard'
`$metaPath    = '$escapedMeta'
`$logPath     = '$escapedLog'
`$guardSec    = $($WindowMinutes * 60)

function Write-BootLog {
    param([string]`$Level, [string]`$Message)
    try {
        `$logDir = Split-Path -Path `$logPath -Parent
        if (-not (Test-Path `$logDir)) { New-Item -ItemType Directory -Force -Path `$logDir | Out-Null }
        `$line = "[{0}] [{1}] {2}" -f ([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ssZ')), `$Level, `$Message
        Add-Content -Path `$logPath -Value `$line -Encoding utf8NoBOM
    } catch {}
}

function Save-JsonFileAtomic {
    param([string]`$Path, [hashtable]`$Data)
    `$dir = Split-Path -Path `$Path -Parent
    if (-not (Test-Path `$dir)) { New-Item -ItemType Directory -Force -Path `$dir | Out-Null }
    `$tmp = "`$Path.tmp.`$PID"
    `$json = `$Data | ConvertTo-Json -Depth 5
    `$utf8 = [System.Text.UTF8Encoding]::new(`$false)
    `$fs = [System.IO.FileStream]::new(`$tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        `$bytes = `$utf8.GetBytes(`$json)
        `$fs.Write(`$bytes, 0, `$bytes.Length)
        `$fs.Flush(`$true)
    }
    finally {
        `$fs.Dispose()
    }
    Move-Item -Path `$tmp -Destination `$Path -Force
}

function Update-BootMeta {
    param([hashtable]`$Patch)
    try {
        `$meta = [ordered]@{}
        if (Test-Path -Path `$metaPath) {
            `$existing = Get-Content -Path `$metaPath -Raw | ConvertFrom-Json -AsHashtable
            foreach (`$k in `$existing.Keys) { `$meta["`$k"] = `$existing[`$k] }
        }
        foreach (`$k in `$Patch.Keys) { `$meta["`$k"] = `$Patch[`$k] }
        Save-JsonFileAtomic -Path `$metaPath -Data `$meta
    } catch {}
}

if (-not (Test-Path `$applyScript)) {
    Write-BootLog -Level 'ERROR' -Message "Target profile script not found: `$applyScript"
    exit 1
}

# 1. Anti-Bootloop & CPU-Swap Check: If previous boot left guard ARMED, TRIPPED, or CPU_CHANGED, abort safely!
if (Test-Path `$guardPath) {
    `$prevStatus = 'ARMED'
    `$prevTime = 'unknown'
    try {
        `$prev = Get-Content -Path `$guardPath -Raw | ConvertFrom-Json
        if (`$prev.PSObject.Properties['status']) { `$prevStatus = [string]`$prev.status }
        if (`$prev.PSObject.Properties['appliedUtc']) { `$prevTime = [string]`$prev.appliedUtc }
    } catch {}

    if (`$prevStatus -eq 'CPU_CHANGED') {
        Write-BootLog -Level 'WARN' -Message "CPU SWAP GUARD ACTIVE (status=CPU_CHANGED). Skipping boot overclock until you run Undervolty on the new CPU and re-install Boot Auto-Apply."
        exit 0
    }
    if (`$prevStatus -eq 'ARMED' -or `$prevStatus -eq 'TRIPPED') {
        Write-BootLog -Level 'WARN' -Message "ANTI-BOOTLOOP GUARD TRIGGERED (previous status=`$prevStatus at `$prevTime). System crashed/rebooted within ${WindowMinutes}m of applying offsets. SKIPPING overclock apply to protect Windows boot stability! Re-run Install-BootOverclock.ps1 -Install after tuning safer offsets."
        Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
            status             = 'TRIPPED'
            previousAppliedUtc = `$prevTime
            trippedUtc         = [DateTime]::UtcNow.ToString('O')
            reason             = "Previous boot did not survive the ${WindowMinutes}-minute stability guard."
        })
        Update-BootMeta -Patch @{ lastGuardStatus = 'TRIPPED'; lastTrippedUtc = [DateTime]::UtcNow.ToString('O') }
        exit 0
    }
}

# 2. Record ARMED sentinel on disk (flushed) BEFORE touching SMU
`$bootUtc = ''
try {
    `$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    if (`$os -and `$os.LastBootUpTime) { `$bootUtc = `$os.LastBootUpTime.ToUniversalTime().ToString('O') }
} catch {}

Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
    status             = 'ARMED'
    appliedUtc         = [DateTime]::UtcNow.ToString('O')
    bootTimeUtc        = `$bootUtc
    guardWindowMinutes = $WindowMinutes
    profileScript      = `$applyScript
})
Write-BootLog -Level 'INFO' -Message "Guard ARMED; verifying CPU identity and applying boot overclock profile (`$applyScript)..."

# 3. Apply winning profile (retry up to 3x in case PawnIO driver is still initializing; NEVER retry exit code 42 CPU_SWAP_DETECTED!)
`$applied = `$false
`$cpuSwapped = `$false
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
    }
    Write-BootLog -Level 'WARN' -Message "Apply attempt `$attempt/3 failed (`$lastErr); waiting 5s before retry..."
    Start-Sleep -Seconds 5
}

if (`$cpuSwapped) {
    Write-BootLog -Level 'WARN' -Message "CPU SWAP / HARDWARE CHANGE DETECTED — SKIPPING OVERCLOCK & AUTO-DISABLING BOOT TASK: `$lastErr"
    Save-JsonFileAtomic -Path `$guardPath -Data ([ordered]@{
        status     = 'CPU_CHANGED'
        detectedUtc = [DateTime]::UtcNow.ToString('O')
        reason     = `$lastErr
    })
    Update-BootMeta -Patch @{
        installed       = `$false
        status          = 'DISABLED_CPU_CHANGED'
        lastGuardStatus = 'CPU_CHANGED'
        detail          = `$lastErr
        updatedUtc      = [DateTime]::UtcNow.ToString('O')
    }
    try { Disable-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue | Out-Null } catch {}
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
}
Write-BootLog -Level 'OK' -Message "Boot overclock applied successfully! Monitoring stability for ${WindowMinutes} minutes before clearing anti-bootloop guard..."

# 4. Survive the guard window, then clear sentinel cleanly
Start-Sleep -Seconds `$guardSec
Remove-Item -Path `$guardPath -Force -ErrorAction SilentlyContinue
`$verifiedNowUtc = [DateTime]::UtcNow.ToString('O')
Update-BootMeta -Patch @{
    lastVerifiedStableUtc = `$verifiedNowUtc
    lastGuardStatus       = 'VERIFIED_STABLE'
}
Write-BootLog -Level 'OK' -Message "System remained stable for ${WindowMinutes} minutes — anti-bootloop guard cleared cleanly."
exit 0
"@

    $parent = Split-Path -Path $TargetWrapperPath -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Set-Content -Path $TargetWrapperPath -Value $wrapperContent -Encoding utf8NoBOM
}

if ($Status -or (-not $Install -and -not $Uninstall)) {
    Write-Host ""
    Write-Host "=== Boot Overclock Auto-Apply Status (CPU-Swap Protected) ===" -ForegroundColor Cyan
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $meta = Read-BootAutoApplyMeta -Path $metaPath
    $metaInstalled = ($null -ne $meta -and [bool](Get-Prop $meta 'installed' $false))

    if ($null -ne $task) {
        $principalId = [string](Get-Prop $task.Principal 'UserId' 'Unknown')
        $delayStr = ''
        foreach ($tr in @($task.Triggers)) {
            $d = [string](Get-Prop $tr 'Delay' '')
            if (-not [string]::IsNullOrWhiteSpace($d)) { $delayStr = $d }
        }
        Write-Host "Scheduled Task    : REGISTERED ($taskName)" -ForegroundColor Green
        Write-Host "  State           : $($task.State)" -ForegroundColor Gray
        Write-Host "  Principal       : $principalId (AtStartup, Delay=$delayStr)" -ForegroundColor Gray
    }
    elseif ($metaInstalled) {
        $instAt = [string](Get-Prop $meta 'installedUtc' '')
        $delayVal = [int](Get-Prop $meta 'delaySeconds' 30)
        Write-Host "Scheduled Task    : REGISTERED ($taskName — SYSTEM AtStartup +${delayVal}s)" -ForegroundColor Green
        Write-Host "  Note            : Installed at $instAt (SYSTEM tasks are hidden from non-elevated Task Scheduler queries)." -ForegroundColor Gray
    }
    elseif ($null -ne $meta -and [string](Get-Prop $meta 'status' '') -eq 'DISABLED_CPU_CHANGED') {
        Write-Host "Scheduled Task    : AUTO-DISABLED (CPU SWAP DETECTED!)" -ForegroundColor Yellow
        Write-Host "  Detail          : $(Get-Prop $meta 'detail' '')" -ForegroundColor Yellow
    }
    else {
        Write-Host "Scheduled Task    : NOT INSTALLED" -ForegroundColor Yellow
    }

    $applyExists = Test-Path $applyScript
    Write-Host "Profile Script    : $(if ($applyExists) { "READY ($applyScript)" } else { "MISSING ($applyScript)" })" -ForegroundColor $(if ($applyExists) { 'Green' } else { 'Yellow' })
    Write-Host "Safe Wrapper      : $(if (Test-Path $wrapperPath) { "PRESENT ($wrapperPath)" } else { 'Not generated yet' })" -ForegroundColor Gray

    if ($null -ne $meta) {
        $bCpu = [string](Get-Prop $meta 'cpuName' '')
        $bCpuid = [string](Get-Prop $meta 'cpuid' '')
        $bCores = [int](Get-Prop $meta 'physicalCores' 0)
        $bMap = [string](Get-Prop $meta 'coMap' '')
        if ($bCpu) { Write-Host "Bound CPU Guard   : $bCpu ($bCores cores, CPUID=$bCpuid)" -ForegroundColor Cyan }
        if ($bMap) { Write-Host "Target CO Profile : $bMap" -ForegroundColor Cyan }
        $lastVer = [string](Get-Prop $meta 'lastVerifiedStableUtc' '')
        $lastApp = [string](Get-Prop $meta 'lastAppliedUtc' '')
        if ($lastVer) {
            Write-Host "Last 3m Verified  : $lastVer (Applied & survived 3-minute guard!)" -ForegroundColor Green
        } elseif ($lastApp) {
            Write-Host "Last Applied      : $lastApp" -ForegroundColor Yellow
        }
    }

    if (Test-Path $guardPath) {
        try {
            $g = Get-Content -Path $guardPath -Raw | ConvertFrom-Json
            $gStatus = [string](Get-Prop $g 'status' 'UNKNOWN')
            $gColor = if ($gStatus -eq 'TRIPPED' -or $gStatus -eq 'CPU_CHANGED') { 'Red' } else { 'Yellow' }
            Write-Host "Anti-Bootloop     : $gStatus ($guardPath)" -ForegroundColor $gColor
            $gReason = [string](Get-Prop $g 'reason' '')
            if ($gReason) { Write-Host "  Detail          : $gReason" -ForegroundColor Yellow }
        }
        catch {
            Write-Host "Anti-Bootloop     : SENTINEL PRESENT ($guardPath)" -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "Anti-Bootloop     : CLEAR (ready / verified stable)" -ForegroundColor Green
    }

    $smuExe = Join-Path $repoRoot 'bin\SmuCtl\SmuCtl.exe'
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

if ($Install) {
    if (-not (Test-Path $applyScript)) {
        throw "Cannot install boot overclock: '$applyScript' does not exist yet. Complete a tuning run first so reports\Apply-FinalOverclock.ps1 is generated."
    }

    New-Item -ItemType Directory -Force -Path $stateDir, $logsDir, $reportsDir | Out-Null

    # Clear any old tripped guard sentinel when user explicitly re-installs
    if (Test-Path $guardPath) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
    }

    Write-SafeBootWrapper -TargetWrapperPath $wrapperPath -TargetApplyScript $applyScript `
        -TargetGuardPath $guardPath -TargetLogPath $logPath -WindowMinutes $GuardWindowMinutes -TargetMetaPath $metaPath

    $pwshPath = Resolve-PwshExecutable
    $quotedPwsh = if ($pwshPath -match '\s' -and $pwshPath -notmatch '^"') { "`"$pwshPath`"" } else { $pwshPath }
    $taskAction = New-ScheduledTaskAction -Execute $quotedPwsh `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$wrapperPath`"" `
        -WorkingDirectory $repoRoot
    $taskTrigger = New-ScheduledTaskTrigger -AtStartup
    $taskTrigger.Delay = "PT${DelaySeconds}S"
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes ([Math]::Max(10, $GuardWindowMinutes + 5))) `
        -RestartCount 0 -MultipleInstances IgnoreNew

    $legacyTask = Get-ScheduledTask -TaskName $legacyTaskName -ErrorAction SilentlyContinue
    if ($null -ne $legacyTask) {
        Unregister-ScheduledTask -TaskName $legacyTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Register-ScheduledTask -TaskName $taskName -Action $taskAction `
        -Trigger $taskTrigger -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null

    $targetSummary = Get-BootTargetSummaryFromRepo -StateDirPath $stateDir -ApplyScriptPath $applyScript
    Save-JsonAtomic -Path $metaPath -Data ([ordered]@{
        installed          = $true
        status             = 'ACTIVE'
        installedUtc       = [DateTime]::UtcNow.ToString('O')
        delaySeconds       = $DelaySeconds
        guardWindowMinutes = $GuardWindowMinutes
        profileName        = $targetSummary.profileName
        cpuName            = $targetSummary.cpuName
        cpuid              = $targetSummary.cpuid
        physicalCores      = $targetSummary.physicalCores
        siliconVector      = $targetSummary.siliconVector
        coMap              = $targetSummary.coMap
        applyScript        = $applyScript
    })

    Write-Host ""
    Write-Host "[OK] Installed silent Boot Overclock Scheduled Task '$taskName'!" -ForegroundColor Green
    Write-Host "     Principal       : NT AUTHORITY\SYSTEM (AtStartup +${DelaySeconds}s delay — runs behind lock screen)" -ForegroundColor Gray
    if ($targetSummary.cpuName) {
        Write-Host "     CPU-Swap Guard  : Bound strictly to $($targetSummary.cpuName) ($($targetSummary.physicalCores)C, CPUID=$($targetSummary.cpuid))" -ForegroundColor Cyan
    }
    Write-Host "     Profile Script  : $applyScript" -ForegroundColor Gray
    Write-Host "     Safe Wrapper    : $wrapperPath" -ForegroundColor Gray
    Write-Host "     Bootloop Guard  : ${GuardWindowMinutes}-minute stability sentinel ($guardPath)" -ForegroundColor Cyan
    Write-Host "     Note            : If you swap CPUs (e.g., RMA replacement) OR crash within ${GuardWindowMinutes}m of boot," -ForegroundColor Yellow
    Write-Host "                       Undervolty automatically SKIPS applying offsets so Windows always boots safely." -ForegroundColor Yellow
    exit 0
}

if ($Uninstall) {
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
    exit 0
}

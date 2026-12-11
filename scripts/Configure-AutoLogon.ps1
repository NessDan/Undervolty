#Requires -Version 7.0
<#
.SYNOPSIS
    [OPTIONAL LEGACY UTILITY] Enables or disables Windows AutoLogon using Microsoft Sysinternals Autologon64.exe.
.DESCRIPTION
    IMPORTANT: Windows AutoLogon is NO LONGER REQUIRED in Undervolty!
    Crash recovery now runs automatically at boot via the 'Undervolty-Resume' Scheduled Task
    as NT AUTHORITY\SYSTEM (AtStartup +20s delay) behind the Windows lock screen — keeping your PC
    safely locked behind your normal Windows Hello PIN or Microsoft Account with zero boot login dialogs.

    Keep this utility only if you specifically want an interactive logged-in desktop session after reboots,
    or to cleanly disable/purge legacy AutoLogon & stale Sysinternals LSA Secrets from earlier v1 runs.
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Enable', Mandatory)][switch]$Enable,
    [Parameter(ParameterSetName = 'Disable', Mandatory)][switch]$Disable,
    [Parameter(ParameterSetName = 'Status')][switch]$Status,
    [string]$Username = '',
    [string]$Domain = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and ($Enable -or $Disable)) {
    throw "Configure-AutoLogon.ps1 -Enable/-Disable requires Administrator privileges."
}

$cfg = Get-UndervoltConfig
$repoRoot = $cfg.RepoRoot
$sysDir = Join-Path $cfg.Paths.VendorDir 'sysinternals'
$exe = Join-Path $sysDir 'Autologon64.exe'
$stateDir = $cfg.Paths.StateDir
$origPath = Join-Path $stateDir 'original_system_settings.json'

$winlogonKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$pwlessKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'

function Ensure-AutologonExe {
    if (-not (Test-Path $exe)) {
        New-Item -ItemType Directory -Force -Path $sysDir | Out-Null
        Write-Host "Downloading official Microsoft Sysinternals Autologon64.exe..." -ForegroundColor Yellow
        Invoke-WebRequest -Uri 'https://live.sysinternals.com/Autologon64.exe' -OutFile $exe
    }
}

function Get-DetectedMsaEmail {
    try {
        $keys = Get-ChildItem 'HKCU:\Software\Microsoft\IdentityCRL\UserExtendedProperties' -ErrorAction SilentlyContinue
        foreach ($k in $keys) {
            if ($k.PSChildName -match '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
                return $k.PSChildName
            }
        }
    } catch {}
    return ''
}

function Save-OriginalPasswordLessSetting {
    param([int]$Val)
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    $data = if (Test-Path $origPath) {
        Get-Content -Path $origPath -Raw | ConvertFrom-Json -AsHashtable
    } else {
        [ordered]@{}
    }
    if (-not $data.Contains('devicePasswordLessBuildVersion')) {
        $data['devicePasswordLessBuildVersion'] = $Val
        $json = $data | ConvertTo-Json -Depth 6
        Set-Content -Path $origPath -Value $json -Encoding utf8NoBOM
    }
}

function Get-AutoLogonStatus {
    $wl = Get-ItemProperty -Path $winlogonKey -ErrorAction SilentlyContinue
    $pl = Get-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -ErrorAction SilentlyContinue
    $auto = [string](Get-Prop $wl 'AutoAdminLogon' '')
    $defUser = [string](Get-Prop $wl 'DefaultUserName' '')
    $defDom = [string](Get-Prop $wl 'DefaultDomainName' '')
    $plVal = [int](Get-Prop $pl 'DevicePasswordLessBuildVersion' 0)
    return [PSCustomObject]@{
        Enabled             = ($auto -eq '1' -and -not [string]::IsNullOrWhiteSpace($defUser))
        AutoAdminLogon      = $auto
        DefaultUserName     = $defUser
        DefaultDomainName   = $defDom
        PasswordLessVersion = $plVal
    }
}

function Get-ResumeTaskSummary {
    $resumeTask = Get-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue
    if ($null -eq $resumeTask) {
        $resumeTask = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
    }
    if ($null -eq $resumeTask) {
        return [PSCustomObject]@{
            Exists      = $false
            Mode        = 'NOT REGISTERED'
            State       = 'None'
            Principal   = ''
            TriggerType = 'None'
            Delay       = ''
        }
    }
    $principalId = [string](Get-Prop $resumeTask.Principal 'UserId' 'Unknown')
    $isSystem = ($principalId -match '(^|\\)SYSTEM$' -or $principalId -ieq 'S-1-5-18')
    $isBoot = $false
    $isLogon = $false
    $delayStr = ''
    foreach ($tr in @($resumeTask.Triggers)) {
        $cimName = [string](Get-Prop $tr.CimClass 'CimClassName' '')
        if ($cimName -like '*BootTrigger*') { $isBoot = $true }
        if ($cimName -like '*LogonTrigger*') { $isLogon = $true }
        $d = [string](Get-Prop $tr 'Delay' '')
        if (-not [string]::IsNullOrWhiteSpace($d)) { $delayStr = $d }
    }
    $trigLabel = if ($isBoot) { 'AtStartup' } elseif ($isLogon) { 'AtLogOn' } else { 'Other' }
    $modeLabel = if ($isSystem -and $isBoot) {
        "SYSTEM AtStartup (Zero-AutoLogon v2$(if ($delayStr) { ", Delay=$delayStr" }))"
    } else {
        "Logon / Legacy v1 (User=$principalId, Trigger=$trigLabel)"
    }
    return [PSCustomObject]@{
        Exists      = $true
        Mode        = $modeLabel
        State       = [string](Get-Prop $resumeTask 'State' 'Unknown')
        Principal   = $principalId
        TriggerType = $trigLabel
        Delay       = $delayStr
    }
}

Write-Host ""
Write-Host "[NOTE] Windows AutoLogon is NO LONGER REQUIRED in Undervolty!" -ForegroundColor Cyan
Write-Host "       'Undervolty-Resume' now runs at boot as NT AUTHORITY\SYSTEM behind your lock screen." -ForegroundColor Gray
Write-Host ""

if ($Status -or (-not $Enable -and -not $Disable)) {
    $st = Get-AutoLogonStatus
    $rt = Get-ResumeTaskSummary
    Write-Host "AutoAdminLogon                 : $(if ($st.Enabled) { 'ENABLED (Legacy Optional)' } else { 'DISABLED (Recommended in v2)' })" -ForegroundColor $(if ($st.Enabled) { 'Yellow' } else { 'Green' })
    Write-Host "DefaultUserName                : $($st.DefaultUserName)" -ForegroundColor Gray
    Write-Host "DefaultDomainName              : $($st.DefaultDomainName)" -ForegroundColor Gray
    Write-Host "DevicePasswordLessBuildVersion : $($st.PasswordLessVersion) $(if ($st.PasswordLessVersion -eq 2) { '(Windows Hello-only ON)' } else { '(Password login allowed)' })" -ForegroundColor Gray
    if ($rt.Exists) {
        $rtColor = if ($rt.Mode -like 'SYSTEM AtStartup*') { 'Green' } else { 'Yellow' }
        Write-Host "Undervolty-Resume Task         : REGISTERED ($($rt.Mode) | State=$($rt.State))" -ForegroundColor $rtColor
    }
    else {
        Write-Host "Undervolty-Resume Task         : NOT REGISTERED (run Setup-Environment.ps1 to arm SYSTEM AtStartup)" -ForegroundColor Yellow
    }
    exit 0
}

if ($Enable) {
    Write-Warning "AutoLogon is optional in v2 (SYSTEM AtStartup already resumes behind your lock screen). Continuing with legacy AutoLogon setup..."

    # 1. Check BitLocker pre-boot PIN
    try {
        $bde = & manage-bde -status $env:SystemDrive 2>&1 | Out-String
        if ($bde -match 'Protection On' -and $bde -match 'PIN|Startup Key') {
            Write-Warning "BitLocker with PIN/Key protector detected on $env:SystemDrive! A pre-boot PIN will block unattended crash recovery unless BitLocker is temporarily suspended."
        }
    } catch {}

    # 2. Check Windows Hello-only enforcement (DevicePasswordLessBuildVersion == 2 blocks AutoLogon!)
    $plProp = Get-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -ErrorAction SilentlyContinue
    if ($plProp -and [int](Get-Prop $plProp 'DevicePasswordLessBuildVersion' 0) -ne 0) {
        $origPl = [int]$plProp.DevicePasswordLessBuildVersion
        Save-OriginalPasswordLessSetting -Val $origPl
        Set-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -Value 0 -Type DWord
        Write-Host "[OK] Temporarily set DevicePasswordLessBuildVersion = 0 (was $origPl; will be restored by Restore-SystemSettings.ps1)." -ForegroundColor Yellow
    }

    # 3. Detect Local vs Microsoft Account
    $localUser = Get-LocalUser -Name $env:USERNAME -ErrorAction SilentlyContinue
    $isMsa = ($null -ne $localUser -and [string](Get-Prop $localUser 'PrincipalSource' '') -eq 'MicrosoftAccount')

    if ([string]::IsNullOrWhiteSpace($Username)) {
        if ($isMsa) {
            $detectedEmail = Get-DetectedMsaEmail
            Write-Host ""
            Write-Host "Detected a MICROSOFT ACCOUNT ('$env:USERNAME')." -ForegroundColor Cyan
            Write-Host "Windows AutoLogon for a Microsoft Account requires your Microsoft Account EMAIL and ACCOUNT PASSWORD (NOT your Windows Hello PIN!)." -ForegroundColor Yellow
            if ($detectedEmail) {
                $inp = Read-Host -Prompt "Microsoft Account email [Press Enter for '$detectedEmail']"
                $Username = if ([string]::IsNullOrWhiteSpace($inp)) { $detectedEmail } else { $inp.Trim() }
            }
            else {
                $Username = (Read-Host -Prompt "Enter your Microsoft Account email address").Trim()
            }
            if ([string]::IsNullOrWhiteSpace($Domain)) { $Domain = '' }
        }
        else {
            $Username = $env:USERNAME
            if ([string]::IsNullOrWhiteSpace($Domain)) { $Domain = $env:USERDOMAIN }
        }
    }

    Ensure-AutologonExe
    Write-Host "Configuring encrypted LSA AutoLogon for '$Username'..." -ForegroundColor Cyan
    Write-Host "NOTE: Password is encrypted in Windows LSA Secrets by Sysinternals Autologon (never saved to disk or git)." -ForegroundColor Gray
    $promptLabel = if ($isMsa) { "Enter your MICROSOFT ACCOUNT password (NOT PIN) for $Username" } else { "Enter Windows password for $Domain\$Username (leave blank and press Enter if account has no password)" }
    $sec = Read-Host -Prompt $promptLabel -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)

        if (-not $isMsa -and [string]::IsNullOrEmpty($plain)) {
            # CRITICAL BUGFIX: Always purge any stale Sysinternals LSA Secret DefaultPassword FIRST!
            # Otherwise Windows Winlogon reads the stale LSA Secret instead of blank DefaultPassword=''
            # and pops up "The user name or password is incorrect" on every boot!
            Write-Host "Purging any stale Sysinternals LSA Secret DefaultPassword before configuring blank-password local AutoLogon..." -ForegroundColor Yellow
            & $exe /accepteula -r | Out-Null
            Start-Sleep -Milliseconds 300

            Write-Host "Configuring passwordless local AutoLogon cleanly in Winlogon for '$Domain\$Username'..." -ForegroundColor Cyan
            Set-ItemProperty -Path $winlogonKey -Name 'AutoAdminLogon' -Value '1'
            Set-ItemProperty -Path $winlogonKey -Name 'DefaultUserName' -Value $Username
            Set-ItemProperty -Path $winlogonKey -Name 'DefaultDomainName' -Value $Domain
            Set-ItemProperty -Path $winlogonKey -Name 'DefaultPassword' -Value ''
            Set-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -Value '1'
        }
        else {
            # Try standard CLI invocation first
            $domArg = if ($isMsa) { $env:COMPUTERNAME } else { $Domain }
            & $exe /accepteula $Username $domArg $plain | Out-Null
            Start-Sleep -Milliseconds 300

            $st = Get-AutoLogonStatus
            # For Microsoft Accounts, if computername domain didn't validate, try empty domain & MicrosoftAccount prefix
            if (-not $st.Enabled -and $isMsa) {
                & $exe /accepteula $Username '' $plain | Out-Null
                Start-Sleep -Milliseconds 300
                $st = Get-AutoLogonStatus
            }
            if (-not $st.Enabled -and $isMsa -and ($Username -notlike 'MicrosoftAccount\*')) {
                & $exe /accepteula "MicrosoftAccount\$Username" '' $plain | Out-Null
                Start-Sleep -Milliseconds 300
                $st = Get-AutoLogonStatus
            }
        }
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }

    $st = Get-AutoLogonStatus
    if (-not $st.Enabled) {
        Write-Warning "Sysinternals Autologon CLI did not verify those credentials (AutoAdminLogon is still NOT set)."
        Write-Host "Opening the official Sysinternals Autologon64 GUI so you can verify Username / Domain / Password interactively..." -ForegroundColor Yellow
        Write-Host "  Tip for Microsoft Account: Username = $Username, Domain = (leave blank or $env:COMPUTERNAME), Password = Microsoft Account password (not PIN)." -ForegroundColor Gray
        Start-Process -FilePath $exe -ArgumentList '/accepteula' -Wait
        $st = Get-AutoLogonStatus
    }

    if (-not $st.Enabled) {
        throw "AutoLogon verification FAILED: HKLM Winlogon AutoAdminLogon is still '$($st.AutoAdminLogon)' (DefaultUserName='$($st.DefaultUserName)'). Remember: AutoLogon is NOT required in v2 thanks to SYSTEM AtStartup recovery!"
    }

    Set-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -Value '1' -ErrorAction SilentlyContinue
    Write-Host ""
    Write-Host "[OK] AutoLogon VERIFIED ENABLED in Registry!" -ForegroundColor Green
    Write-Host "     AutoAdminLogon  = $($st.AutoAdminLogon)" -ForegroundColor Gray
    Write-Host "     DefaultUserName = $($st.DefaultUserName)" -ForegroundColor Gray
    Write-Host "     DefaultDomain   = $($st.DefaultDomainName)" -ForegroundColor Gray
    Write-Host "     PasswordLess    = $($st.PasswordLessVersion)" -ForegroundColor Gray
    Write-Host "Tip: Run Configure-AutoLogon.ps1 -Disable or Restore-SystemSettings.ps1 (Menu Option 9) to remove AutoLogon cleanly." -ForegroundColor Yellow
}

if ($Disable) {
    if (Test-Path $exe) {
        & $exe /accepteula -r | Out-Null
    }
    Set-ItemProperty -Path $winlogonKey -Name 'AutoAdminLogon' -Value '0' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'DefaultPassword' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -ErrorAction SilentlyContinue

    # Restore original DevicePasswordLessBuildVersion if we modified it
    if (Test-Path $origPath) {
        try {
            $orig = Get-Content -Path $origPath -Raw | ConvertFrom-Json -AsHashtable
            if ($orig.Contains('devicePasswordLessBuildVersion') -and (Test-Path $pwlessKey)) {
                Set-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -Value ([int]$orig['devicePasswordLessBuildVersion']) -Type DWord -ErrorAction SilentlyContinue
                Write-Host "[OK] Restored DevicePasswordLessBuildVersion = $($orig['devicePasswordLessBuildVersion'])." -ForegroundColor Green
            }
        } catch {}
    }

    Write-Host "[OK] AutoLogon DISABLED and stale LSA/Registry entries (DefaultPassword, ForceAutoLogon) cleaned." -ForegroundColor Green
}

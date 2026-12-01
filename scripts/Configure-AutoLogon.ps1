#Requires -Version 7.0
<#
.SYNOPSIS
    Securely enables or disables Windows AutoLogon using official Microsoft Sysinternals Autologon64.exe.
.DESCRIPTION
    Handles BOTH Local Accounts and Microsoft Accounts (MSA):
    - Detects MicrosoftAccount users and resolves their MSA email (required instead of short username).
    - Temporarily sets DevicePasswordLessBuildVersion = 0 when Windows Hello-only sign-in (2) is active,
      saving the original value so `-Disable` / `Restore-SystemSettings.ps1` restores it cleanly.
    - Encrypts the password in Windows LSA Secrets via Sysinternals Autologon64.exe (never plaintext in Registry).
    - Verifies AutoAdminLogon == '1' in HKLM Winlogon before reporting success.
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

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin -and ($Enable -or $Disable)) {
    throw "Configure-AutoLogon.ps1 -Enable/-Disable requires Administrator privileges."
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$sysDir = Join-Path $repoRoot 'vendor\sysinternals'
$exe = Join-Path $sysDir 'Autologon64.exe'
$stateDir = Join-Path $repoRoot 'state'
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
    $auto = if ($wl -and $wl.PSObject.Properties['AutoAdminLogon']) { [string]$wl.AutoAdminLogon } else { '' }
    $defUser = if ($wl -and $wl.PSObject.Properties['DefaultUserName']) { [string]$wl.DefaultUserName } else { '' }
    $defDom = if ($wl -and $wl.PSObject.Properties['DefaultDomainName']) { [string]$wl.DefaultDomainName } else { '' }
    $plVal = if ($pl -and $pl.PSObject.Properties['DevicePasswordLessBuildVersion']) { [int]$pl.DevicePasswordLessBuildVersion } else { 0 }
    return [PSCustomObject]@{
        Enabled             = ($auto -eq '1' -and -not [string]::IsNullOrWhiteSpace($defUser))
        AutoAdminLogon      = $auto
        DefaultUserName     = $defUser
        DefaultDomainName   = $defDom
        PasswordLessVersion = $plVal
    }
}

if ($Status -or (-not $Enable -and -not $Disable)) {
    $st = Get-AutoLogonStatus
    $resumeTask = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
    Write-Host "AutoAdminLogon                 : $(if ($st.Enabled) { 'ENABLED' } else { 'DISABLED' })" -ForegroundColor $(if ($st.Enabled) { 'Green' } else { 'Yellow' })
    Write-Host "DefaultUserName                : $($st.DefaultUserName)" -ForegroundColor Gray
    Write-Host "DefaultDomainName              : $($st.DefaultDomainName)" -ForegroundColor Gray
    Write-Host "DevicePasswordLessBuildVersion : $($st.PasswordLessVersion) $(if ($st.PasswordLessVersion -eq 2) { '(Windows Hello-only ON — blocks AutoLogon!)' } else { '(Allows password AutoLogon)' })" -ForegroundColor $(if ($st.PasswordLessVersion -eq 2) { 'Red' } else { 'Gray' })
    if ($resumeTask) {
        $taskUser = if ($resumeTask.Principal) { $resumeTask.Principal.UserId } else { 'unknown' }
        Write-Host "Resume Scheduled Task          : REGISTERED (State=$($resumeTask.State), User=$taskUser)" -ForegroundColor $(if ($resumeTask.State -eq 'Ready' -or $resumeTask.State -eq 'Running') { 'Green' } else { 'Yellow' })
    }
    else {
        Write-Host "Resume Scheduled Task          : NOT REGISTERED (will auto-register when Option 3/4 starts)" -ForegroundColor Yellow
    }
    exit 0
}

if ($Enable) {
    # 1. Check BitLocker pre-boot PIN
    try {
        $bde = & manage-bde -status $env:SystemDrive 2>&1 | Out-String
        if ($bde -match 'Protection On' -and $bde -match 'PIN|Startup Key') {
            Write-Warning "BitLocker with PIN/Key protector detected on $env:SystemDrive! A pre-boot PIN will block unattended crash recovery unless BitLocker is temporarily suspended."
        }
    } catch {}

    # 2. Check Windows Hello-only enforcement (DevicePasswordLessBuildVersion == 2 blocks AutoLogon!)
    $plProp = Get-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -ErrorAction SilentlyContinue
    if ($plProp -and [int]$plProp.DevicePasswordLessBuildVersion -ne 0) {
        $origPl = [int]$plProp.DevicePasswordLessBuildVersion
        Save-OriginalPasswordLessSetting -Val $origPl
        Set-ItemProperty -Path $pwlessKey -Name 'DevicePasswordLessBuildVersion' -Value 0 -Type DWord
        Write-Host "[OK] Temporarily set DevicePasswordLessBuildVersion = 0 (was $origPl; will be restored by Restore-SystemSettings.ps1)." -ForegroundColor Yellow
    }

    # 3. Detect Local vs Microsoft Account
    $localUser = Get-LocalUser -Name $env:USERNAME -ErrorAction SilentlyContinue
    $isMsa = ($null -ne $localUser -and [string]$localUser.PrincipalSource -eq 'MicrosoftAccount')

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
            # Local account with blank password (e.g. dedicated 'undervolt' local admin):
            # Sysinternals CLI rejects empty passwords, so configure Winlogon directly with blank DefaultPassword.
            Write-Host "Configuring passwordless local AutoLogon directly in Winlogon for '$Domain\$Username'..." -ForegroundColor Cyan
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
        throw "AutoLogon verification FAILED: HKLM Winlogon AutoAdminLogon is still '$($st.AutoAdminLogon)' (DefaultUserName='$($st.DefaultUserName)'). Check your Microsoft Account password (not PIN) or consider switching to a local Windows password temporarily for the week."
    }

    Set-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -Value '1' -ErrorAction SilentlyContinue
    Write-Host ""
    Write-Host "[OK] AutoLogon VERIFIED ENABLED in Registry!" -ForegroundColor Green
    Write-Host "     AutoAdminLogon  = $($st.AutoAdminLogon)" -ForegroundColor Gray
    Write-Host "     DefaultUserName = $($st.DefaultUserName)" -ForegroundColor Gray
    Write-Host "     DefaultDomain   = $($st.DefaultDomainName)" -ForegroundColor Gray
    Write-Host "     PasswordLess    = $($st.PasswordLessVersion)" -ForegroundColor Gray
    Write-Host "Tip: Use Option 6 to temporarily pause AutoLogon (switch users), or Option 9 (Restore-SystemSettings.ps1) when your run finishes!" -ForegroundColor Yellow
}

if ($Disable) {
    if (Test-Path $exe) {
        & $exe /accepteula -r | Out-Null
    }
    Set-ItemProperty -Path $winlogonKey -Name 'AutoAdminLogon' -Value '0' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'DefaultPassword' -ErrorAction SilentlyContinue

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

    Write-Host "[OK] AutoLogon DISABLED and LSA/Registry entries cleaned." -ForegroundColor Green
}

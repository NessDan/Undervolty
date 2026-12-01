#Requires -Version 7.0
<#
.SYNOPSIS
    Securely enables or disables Windows AutoLogon using official Microsoft Sysinternals Autologon64.exe.
.DESCRIPTION
    Sysinternals Autologon encrypts the user password in Windows LSA Secrets (never plaintext in the Registry).
    Required during a 7-day unattended run so hard crashes automatically return to the interactive desktop and resume testing.
    Always run `-Disable` (or `Restore-SystemSettings.ps1`) once your 7-day run completes!
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Enable', Mandatory)][switch]$Enable,
    [Parameter(ParameterSetName = 'Disable', Mandatory)][switch]$Disable,
    [Parameter(ParameterSetName = 'Status')][switch]$Status,
    [string]$Username = $env:USERNAME,
    [string]$Domain = $env:USERDOMAIN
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

function Ensure-AutologonExe {
    if (-not (Test-Path $exe)) {
        New-Item -ItemType Directory -Force -Path $sysDir | Out-Null
        Write-Host "Downloading official Microsoft Sysinternals Autologon64.exe..." -ForegroundColor Yellow
        Invoke-WebRequest -Uri 'https://live.sysinternals.com/Autologon64.exe' -OutFile $exe
    }
}

$winlogonKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'

if ($Status -or (-not $Enable -and -not $Disable)) {
    $auto = (Get-ItemProperty -Path $winlogonKey -Name 'AutoAdminLogon' -ErrorAction SilentlyContinue).AutoAdminLogon
    $defUser = (Get-ItemProperty -Path $winlogonKey -Name 'DefaultUserName' -ErrorAction SilentlyContinue).DefaultUserName
    Write-Host "AutoAdminLogon  : $(if ($auto -eq '1') { 'ENABLED' } else { 'DISABLED' })" -ForegroundColor $(if ($auto -eq '1') { 'Yellow' } else { 'Green' })
    Write-Host "DefaultUserName : $defUser" -ForegroundColor Gray
    exit 0
}

if ($Enable) {
    # Check BitLocker so user isn't surprised by a pre-boot PIN screen
    try {
        $bde = & manage-bde -status $env:SystemDrive 2>&1 | Out-String
        if ($bde -match 'Protection On' -and $bde -match 'PIN|Startup Key') {
            Write-Warning "BitLocker with PIN/Key protector detected on $env:SystemDrive! A pre-boot PIN will block unattended crash recovery unless BitLocker is temporarily suspended."
        }
    } catch {}

    Ensure-AutologonExe
    Write-Host "Configuring encrypted LSA AutoLogon for '$Domain\$Username'..." -ForegroundColor Cyan
    Write-Host "NOTE: Your password is encrypted in Windows LSA Secrets by Sysinternals Autologon (never saved to disk or git)." -ForegroundColor Gray
    $sec = Read-Host -Prompt "Enter Windows password for $Domain\$Username" -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        & $exe /accepteula $Username $Domain $plain
        if ($LASTEXITCODE -ne 0) { throw "Autologon64.exe exited with code $LASTEXITCODE." }
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }

    # Disable lock-on-wake and screen saver lock during unattended week
    Set-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -Value '1' -ErrorAction SilentlyContinue
    Write-Host "[OK] AutoLogon ENABLED for $Domain\$Username. Remember to run `-Disable` after the 7-day run!" -ForegroundColor Green
}

if ($Disable) {
    if (Test-Path $exe) {
        & $exe /accepteula -r | Out-Null
    }
    Set-ItemProperty -Path $winlogonKey -Name 'AutoAdminLogon' -Value '0' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'ForceAutoLogon' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonKey -Name 'DefaultPassword' -ErrorAction SilentlyContinue
    Write-Host "[OK] AutoLogon DISABLED and LSA/Registry entries cleaned." -ForegroundColor Green
}

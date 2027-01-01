#Requires -Version 7.0
<#
.SYNOPSIS
    1-Click Windows Builder for Undervolty USB (Layer-0 AM5 RAM-Boot ISO & Dual-Partition USB Image).

.DESCRIPTION
    Invokes usb-os/build/build-iso.sh inside WSL2 Ubuntu to compile:
      - Custom Ring-0 Linux kernel module (undervolty_smu.ko) against mainline Linux 6.14+ headers
      - Native C hardware engine (uv-hwctl) with -Wall -Wextra -Werror
      - RAM-resident zstd initramfs (Zero-NVMe blacklist, amd_pstate=active, amd_3d_vcache, sp5100_tco)
      - Hybrid UEFI + Legacy BIOS bootable ISO (undervolty-usb-x86_64.iso)
      - Dual-partition UEFI USB disk image (undervolty-usb-x86_64.img: UVBOOT + writable UVDATA)

.EXAMPLE
    .\scripts\Build-UndervoltyUsb.ps1 -InstallDeps
    .\scripts\Build-UndervoltyUsb.ps1 -BundleStressers -RunQemuTest
#>
[CmdletBinding()]
param(
    [string]$WslDistro = 'Ubuntu',
    [string]$OutDir = '',
    [string]$StressersDir = '',
    [string]$NvidiaBranch = '',
    [switch]$InstallDeps,
    [switch]$IncludeWifiFirmware,
    [switch]$IncludeGpuRuntime,
    [switch]$BundleStressers,
    [switch]$IsoOnly,
    [switch]$RunQemuTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $repoRoot 'usb-os\dist'
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$outFull = (Resolve-Path -Path $OutDir).Path

if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    throw "WSL2 (wsl.exe) is not installed. Run 'wsl --install -d Ubuntu' from an elevated PowerShell prompt, then re-run this script."
}

function ConvertTo-WslPath {
    param([Parameter(Mandatory)][string]$WinPath)
    $p = $WinPath.Replace('\', '/')
    if ($p -match '^([A-Za-z]):/(.*)$') {
        return "/mnt/$($Matches[1].ToLowerInvariant())/$($Matches[2])"
    }
    throw "Cannot convert path '$WinPath' to WSL path."
}

$wslRepo = ConvertTo-WslPath -WinPath $repoRoot
$wslOut  = ConvertTo-WslPath -WinPath $outFull

$buildFlags = [System.Collections.Generic.List[string]]::new()
$buildFlags.Add("--out-dir '$wslOut'")
if ($InstallDeps) {
    $buildFlags.Add('--install-deps')
    if ($RunQemuTest) { $buildFlags.Add('--install-qemu') }
}
if ($IncludeWifiFirmware) { $buildFlags.Add('--include-wifi-firmware') }
if ($IncludeGpuRuntime)   { $buildFlags.Add('--include-gpu-runtime') }
if (-not [string]::IsNullOrWhiteSpace($NvidiaBranch)) { $buildFlags.Add("--nvidia-branch '$NvidiaBranch'") }
if ($BundleStressers)     { $buildFlags.Add('--bundle-stressers') }
if ($IsoOnly)             { $buildFlags.Add('--iso-only') }
if (-not [string]::IsNullOrWhiteSpace($StressersDir)) {
    if (-not (Test-Path -Path $StressersDir -PathType Container)) {
        throw "Specified -StressersDir not found: '$StressersDir'"
    }
    $wslStress = ConvertTo-WslPath -WinPath (Resolve-Path -Path $StressersDir).Path
    $buildFlags.Add("--stressers-dir '$wslStress'")
}
$flagStr = $buildFlags -join ' '

Write-Host ""
Write-Host "=== Undervolty USB — Building Layer-0 AM5 Appliance via WSL2 ($WslDistro) ===" -ForegroundColor Cyan
Write-Host "  Repo:   $repoRoot" -ForegroundColor Gray
Write-Host "  Output: $outFull" -ForegroundColor Gray
Write-Host ""

$cmd = "set -e; bash '$wslRepo/usb-os/build/build-iso.sh' $flagStr"
if ($RunQemuTest) {
    $cmd += "; bash '$wslRepo/usb-os/tests/test-qemu-boot.sh' '$wslOut'"
}

& wsl.exe -d $WslDistro -u root -- bash -lc $cmd
if ($LASTEXITCODE -ne 0) {
    throw "Undervolty USB build failed in WSL2 with exit code $LASTEXITCODE."
}

Write-Host ""
Write-Host "[OK] Undervolty USB artifacts ready in: $outFull" -ForegroundColor Green
Get-ChildItem -Path $outFull -File | Select-Object Name, @{N='SizeMB';E={[Math]::Round($_.Length / 1MB, 1)}}, LastWriteTime | Format-Table -AutoSize
Write-Host "Next step: Insert a blank USB flash drive and run:" -ForegroundColor Cyan
Write-Host "  .\scripts\New-UndervoltyUsb.ps1 -ListDrives" -ForegroundColor White
Write-Host "  .\scripts\New-UndervoltyUsb.ps1 -DiskNumber <N>" -ForegroundColor White
Write-Host "  (Or flash undervolty-usb-x86_64.img / .iso using Rufus or balenaEtcher)" -ForegroundColor Gray

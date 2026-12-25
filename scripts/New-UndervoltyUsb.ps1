#Requires -Version 7.0
<#
.SYNOPSIS
    1-Click Windows UEFI Bootable USB Creator for Undervolty USB (No Rufus Required).

.DESCRIPTION
    Safely formats a removable USB flash drive (strictly enforcing BusType == 'USB',
    IsSystem == $false, IsBoot == $false so internal NVMe/SATA drives can NEVER be touched!)
    into a dual-partition GPT UEFI layout:
      - Partition 1 (UVBOOT, FAT32 ESP, 256 MB): UEFI GRUB bootloader + Linux 7.0 kernel + RAM initramfs
      - Partition 2 (UVDATA, FAT32, writable):   Crash markers, logs, reports, .uvprofile.json, optional wifi.conf

.EXAMPLE
    .\scripts\New-UndervoltyUsb.ps1 -ListDrives
    .\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2 -WifiSsid "MyHomeWiFi" -WifiPassword "secret" -WhatIf
    .\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [switch]$ListDrives,
    [int]$DiskNumber = -1,
    [string]$DistDir = '',
    [string]$WifiSsid = '',
    [string]$WifiPassword = '',
    [string]$ToolsDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
if ([string]::IsNullOrWhiteSpace($DistDir)) {
    $DistDir = Join-Path $repoRoot 'usb-os\dist'
}

function Get-SafeUsbDisks {
    @(Get-Disk | Where-Object {
        $_.BusType -eq 'USB' -and (-not $_.IsSystem) -and (-not $_.IsBoot) -and $_.OperationalStatus -eq 'Online'
    })
}

if ($ListDrives -or $DiskNumber -lt 0) {
    $disks = @(Get-SafeUsbDisks)
    Write-Host ""
    Write-Host "=== Eligible Removable USB Flash Drives (Internal NVMe/SATA Excluded) ===" -ForegroundColor Cyan
    if ($disks.Count -eq 0) {
        Write-Host "  No removable USB flash drives detected. Plug in a USB drive (1 GB+) and retry." -ForegroundColor Yellow
    } else {
        $disks | Select-Object Number, FriendlyName, BusType, PartitionStyle, @{N='SizeGB';E={[Math]::Round($_.Size / 1GB, 2)}} | Format-Table -AutoSize
        Write-Host "To flash a drive (ERASES ALL DATA on that USB stick):" -ForegroundColor Gray
        Write-Host "  .\scripts\New-UndervoltyUsb.ps1 -DiskNumber <Number>" -ForegroundColor White
    }
    exit 0
}

# Enforce hard USB-only safety gate BEFORE checking payload files
$targetDisk = Get-Disk -Number $DiskNumber -ErrorAction Stop
if ($targetDisk.BusType -ne 'USB' -or $targetDisk.IsSystem -or $targetDisk.IsBoot) {
    throw "SAFETY BLOCK: Disk $DiskNumber ('$($targetDisk.FriendlyName)', BusType=$($targetDisk.BusType), IsSystem=$($targetDisk.IsSystem), IsBoot=$($targetDisk.IsBoot)) is NOT a safe removable USB drive. Aborting!"
}
if ($targetDisk.OperationalStatus -ne 'Online' -or $targetDisk.Size -le 0) {
    throw "USB Disk $DiskNumber ('$($targetDisk.FriendlyName)') reports OperationalStatus='$($targetDisk.OperationalStatus)' and Size=0 ('No Media') — the USB flash controller dropped offline or failed. Unplug/replug the drive or use a healthy USB stick."
}
if ($targetDisk.Size -lt 512MB) {
    throw "USB Disk $DiskNumber is too small ($([Math]::Round($targetDisk.Size / 1MB, 1)) MB). Minimum 512 MB required."
}

$bootStage = Join-Path $DistDir 'usb-boot-files'
$reqFiles = @(
    (Join-Path $bootStage 'EFI\BOOT\BOOTX64.EFI'),
    (Join-Path $bootStage 'boot\vmlinuz'),
    (Join-Path $bootStage 'boot\initramfs.img'),
    (Join-Path $bootStage 'boot\.undervolty-usb-boot'),
    (Join-Path $bootStage 'boot\grub\grub.cfg')
)
foreach ($rf in $reqFiles) {
    if (-not (Test-Path -Path $rf -PathType Leaf)) {
        throw "Required boot file missing: '$rf'. Run .\scripts\Build-UndervoltyUsb.ps1 first!"
    }
}

$desc = "ERASE Disk $DiskNumber ($($targetDisk.FriendlyName), $([Math]::Round($targetDisk.Size / 1GB, 2)) GB USB) and write Undervolty USB (UVBOOT + UVDATA)"
if (-not $PSCmdlet.ShouldProcess("Disk $DiskNumber ($($targetDisk.FriendlyName))", $desc)) {
    Write-Host "[Dry-Run] Verified safety checks and boot payload for Disk $DiskNumber. No writes performed." -ForegroundColor Yellow
    exit 0
}

# Require Administrator only when actually partitioning/writing disk
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    throw "Writing to a USB disk requires an elevated (Run as Administrator) PowerShell prompt."
}

Write-Host "[1/4] Clearing and initializing Disk $DiskNumber as GPT..." -ForegroundColor Cyan
$dNow = Get-Disk -Number $DiskNumber -ErrorAction Stop
if ($dNow.IsOffline)  { Set-Disk -Number $DiskNumber -IsOffline $false }
if ($dNow.IsReadOnly) { Set-Disk -Number $DiskNumber -IsReadOnly $false }
$dNow = Get-Disk -Number $DiskNumber -ErrorAction Stop
if ($dNow.PartitionStyle -ne 'RAW') {
    $existingParts = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue)
    if ($existingParts.Count -gt 0 -or $dNow.NumberOfPartitions -gt 0) {
        try {
            Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
        } catch {
            foreach ($ep in @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue)) {
                Remove-Partition -DiskNumber $DiskNumber -PartitionNumber $ep.PartitionNumber -Confirm:$false -ErrorAction SilentlyContinue
            }
        }
    }
}
Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
$dNow = Get-Disk -Number $DiskNumber -ErrorAction Stop
if ($dNow.PartitionStyle -eq 'RAW') {
    Initialize-Disk -Number $DiskNumber -PartitionStyle GPT | Out-Null
} elseif ($dNow.PartitionStyle -ne 'GPT') {
    Set-Disk -Number $DiskNumber -PartitionStyle GPT | Out-Null
}
Update-Disk -Number $DiskNumber -ErrorAction SilentlyContinue

Write-Host "[2/4] Creating UVBOOT (FAT32 UEFI ESP, 256 MB) & UVDATA (FAT32 Writable Persistence)..." -ForegroundColor Cyan
# Create Partition 1 as Basic Data first so Windows reliably assigns a drive letter for file copy,
# then flip its GPT type to UEFI ESP ({c12a7328-f81f-11d2-ba4b-00a0c93ec93b}) and hide the letter at the end!
$pBoot = New-Partition -DiskNumber $DiskNumber -Size 256MB -AssignDriveLetter
Format-Volume -Partition $pBoot -FileSystem FAT32 -NewFileSystemLabel 'UVBOOT' -Confirm:$false | Out-Null

# FAT32 max partition size in Windows Format-Volume is 32 GB
$availBytes = (Get-Disk -Number $DiskNumber).LargestFreeExtent
if ($availBytes -le 31GB) {
    $pData = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -AssignDriveLetter
} else {
    $pData = New-Partition -DiskNumber $DiskNumber -Size 31GB -AssignDriveLetter
}
Format-Volume -Partition $pData -FileSystem FAT32 -NewFileSystemLabel 'UVDATA' -Confirm:$false | Out-Null
Start-Sleep -Milliseconds 500

$pBoot = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber
$pData = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $pData.PartitionNumber
if (-not $pBoot.DriveLetter -or "$($pBoot.DriveLetter)" -notmatch '^[A-Za-z]$') {
    Add-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber -AssignDriveLetter
    $pBoot = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber
}
if (-not $pData.DriveLetter -or "$($pData.DriveLetter)" -notmatch '^[A-Za-z]$') {
    Add-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $pData.PartitionNumber -AssignDriveLetter
    $pData = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $pData.PartitionNumber
}
if ("$($pBoot.DriveLetter)" -notmatch '^[A-Za-z]$' -or "$($pData.DriveLetter)" -notmatch '^[A-Za-z]$') {
    throw "Windows failed to assign drive letters to the new USB partitions (UVBOOT='$($pBoot.DriveLetter)', UVDATA='$($pData.DriveLetter)')."
}

$bootRoot = "$($pBoot.DriveLetter):\"
$dataRoot = "$($pData.DriveLetter):\"

Write-Host "[3/4] Copying UEFI bootloader, Linux 7.0 kernel, and RAM initramfs to $bootRoot..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path (Join-Path $bootRoot 'EFI\BOOT'), (Join-Path $bootRoot 'boot\grub') | Out-Null
Copy-Item -Path (Join-Path $bootStage 'EFI\BOOT\BOOTX64.EFI') -Destination (Join-Path $bootRoot 'EFI\BOOT\BOOTX64.EFI') -Force
Copy-Item -Path (Join-Path $bootStage 'boot\vmlinuz')          -Destination (Join-Path $bootRoot 'boot\vmlinuz') -Force
Copy-Item -Path (Join-Path $bootStage 'boot\initramfs.img')    -Destination (Join-Path $bootRoot 'boot\initramfs.img') -Force
Copy-Item -Path (Join-Path $bootStage 'boot\.undervolty-usb-boot') -Destination (Join-Path $bootRoot 'boot\.undervolty-usb-boot') -Force
Copy-Item -Path (Join-Path $bootStage 'boot\grub\grub.cfg')    -Destination (Join-Path $bootRoot 'boot\grub\grub.cfg') -Force

Write-Host "[4/4] Initializing writable persistence folders on $dataRoot..." -ForegroundColor Cyan
$uvDir = Join-Path $dataRoot 'undervolty'
foreach ($sub in @('state', 'profiles', 'exports', 'reports', 'logs', 'tools', 'firmware')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $uvDir $sub) | Out-Null
}

if (-not [string]::IsNullOrWhiteSpace($WifiSsid)) {
    Set-Content -Path (Join-Path $uvDir 'wifi.conf') -Value "SSID=$WifiSsid`nPSK=$WifiPassword`n" -Encoding utf8NoBOM
    Write-Host "  Pre-seeded Wi-Fi config for SSID '$WifiSsid'." -ForegroundColor Green
} else {
    Set-Content -Path (Join-Path $uvDir 'wifi.conf.example') -Value "# Rename to wifi.conf to auto-connect Wi-Fi on boot`nSSID=YourNetwork`nPSK=YourPassword`n" -Encoding utf8NoBOM
}

if (-not [string]::IsNullOrWhiteSpace($ToolsDir) -and (Test-Path -Path $ToolsDir)) {
    Copy-Item -Path (Join-Path $ToolsDir '*') -Destination (Join-Path $uvDir 'tools') -Recurse -Force
    Write-Host "  Copied external Linux stress tools from '$ToolsDir'." -ForegroundColor Green
}

# Flip Partition 1 GPT type to true UEFI EFI System Partition (ESP) & hide its drive letter from Explorer
try { Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber -AccessPath "$($pBoot.DriveLetter):\" -ErrorAction SilentlyContinue } catch {}
try { Set-Partition -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -ErrorAction SilentlyContinue } catch {}

Write-Host ""
Write-Host "[OK] Undervolty USB is READY!" -ForegroundColor Green
Write-Host "  Writable USB data drive: $dataRoot (label UVDATA)" -ForegroundColor White
Write-Host "  Next: Reboot PC -> Disable Secure Boot in BIOS (if enabled) -> Boot from USB via F8/F11/F12!" -ForegroundColor Cyan

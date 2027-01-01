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
    .\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2 -UpdateBootOnly
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [switch]$ListDrives,
    [int]$DiskNumber = -1,
    [switch]$UpdateBootOnly,
    [switch]$SyncGpuRuntime,
    [string]$DistDir = '',
    [string]$BootFilesZip = '',
    [switch]$DownloadRelease,
    [string]$ReleaseTag = 'latest',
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
$reqRelFiles = @(
    'EFI\BOOT\BOOTX64.EFI',
    'boot\vmlinuz',
    'boot\initramfs.img',
    'boot\.undervolty-usb-boot',
    'boot\grub\grub.cfg'
)

function Copy-FileFlushed {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath
    )
    $dstDir = Split-Path -Path $DestinationPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($dstDir)) {
        [System.IO.Directory]::CreateDirectory($dstDir) | Out-Null
    }
    $srcStream = [System.IO.File]::OpenRead($SourcePath)
    try {
        # FileOptions.WriteThrough + Flush($true) pushes writes through Windows fastfat.sys page cache to physical USB NAND!
        $dstStream = [System.IO.FileStream]::new(
            $DestinationPath,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            65536,
            [System.IO.FileOptions]::WriteThrough
        )
        try {
            $srcStream.CopyTo($dstStream)
            $dstStream.Flush($true)
        } finally {
            $dstStream.Dispose()
        }
    } finally {
        $srcStream.Dispose()
    }
}

$tempExtractedStage = ''
if (-not [string]::IsNullOrWhiteSpace($BootFilesZip)) {
    if (-not (Test-Path -Path $BootFilesZip -PathType Leaf)) {
        throw "Specified -BootFilesZip not found: '$BootFilesZip'"
    }
    $tempExtractedStage = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-usb-stage-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $tempExtractedStage | Out-Null
    Expand-Archive -Path $BootFilesZip -DestinationPath $tempExtractedStage -Force
    $bootStage = if (Test-Path -Path (Join-Path $tempExtractedStage 'usb-boot-files\boot\vmlinuz')) {
        Join-Path $tempExtractedStage 'usb-boot-files'
    } else {
        $tempExtractedStage
    }
} elseif ($DownloadRelease -or (-not (Test-Path -Path (Join-Path $bootStage 'boot\vmlinuz') -PathType Leaf))) {
    if ($DownloadRelease) {
        Write-Host "Downloading official Undervolty USB boot payload from GitHub Releases ($ReleaseTag)..." -ForegroundColor Cyan
        $relApi = if ($ReleaseTag -eq 'latest') {
            'https://api.github.com/repos/NessDan/undervolt-finder/releases/latest'
        } else {
            "https://api.github.com/repos/NessDan/undervolt-finder/releases/tags/$ReleaseTag"
        }
        $relHeaders = @{ 'User-Agent' = 'Undervolty-USB-Creator'; 'Accept' = 'application/vnd.github+json' }
        $relObj = Invoke-RestMethod -Uri $relApi -Headers $relHeaders -ErrorAction Stop
        $zipAsset = @($relObj.assets | Where-Object { $_.name -ieq 'Undervolty-USB-BootFiles-x86_64.zip' }) | Select-Object -First 1
        if (-not $zipAsset) {
            throw "Release '$($relObj.tag_name)' does not contain 'Undervolty-USB-BootFiles-x86_64.zip'."
        }
        $tempExtractedStage = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-usb-dl-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $tempExtractedStage | Out-Null
        $dlZip = Join-Path $tempExtractedStage 'Undervolty-USB-BootFiles-x86_64.zip'
        Invoke-WebRequest -Uri $zipAsset.browser_download_url -OutFile $dlZip -UseBasicParsing -ErrorAction Stop
        $shaAsset = @($relObj.assets | Where-Object { $_.name -ieq 'SHA256SUMS.txt' }) | Select-Object -First 1
        if ($shaAsset) {
            $shaText = (Invoke-WebRequest -Uri $shaAsset.browser_download_url -UseBasicParsing -ErrorAction Stop).Content
            foreach ($line in ($shaText -split "`r?`n")) {
                if ($line -match '^([0-9a-fA-F]{64})\s+\*?Undervolty-USB-BootFiles-x86_64\.zip\s*$') {
                    $expSha = $Matches[1].ToUpperInvariant()
                    $actSha = (Get-FileHash -Path $dlZip -Algorithm SHA256).Hash.ToUpperInvariant()
                    if ($actSha -ne $expSha) {
                        throw "Downloaded Undervolty-USB-BootFiles-x86_64.zip SHA-256 mismatch ($actSha != $expSha)!"
                    }
                    Write-Host "  [OK] Verified release ZIP SHA-256 ($($actSha.Substring(0, 12))...)" -ForegroundColor Green
                }
            }
        }
        $extDir = Join-Path $tempExtractedStage 'extracted'
        Expand-Archive -Path $dlZip -DestinationPath $extDir -Force
        $bootStage = if (Test-Path -Path (Join-Path $extDir 'usb-boot-files\boot\vmlinuz')) {
            Join-Path $extDir 'usb-boot-files'
        } else {
            $extDir
        }
    }
}

$reqFiles = @($reqRelFiles | ForEach-Object { Join-Path $bootStage $_ })
foreach ($rf in $reqFiles) {
    if (-not (Test-Path -Path $rf -PathType Leaf)) {
        throw "Required boot file missing: '$rf'. Run .\scripts\Build-UndervoltyUsb.ps1 first (or pass -DownloadRelease / -BootFilesZip)!"
    }
}

$desc = if ($UpdateBootOnly) {
    "UPDATE Partition 1 (UVBOOT) boot payload ONLY on Disk $DiskNumber ($($targetDisk.FriendlyName), USB) — Partition 2 (UVDATA) preserved untouched"
} else {
    "ERASE Disk $DiskNumber ($($targetDisk.FriendlyName), $([Math]::Round($targetDisk.Size / 1GB, 2)) GB USB) and write Undervolty USB (UVBOOT + UVDATA)"
}
if (-not $PSCmdlet.ShouldProcess("Disk $DiskNumber ($($targetDisk.FriendlyName))", $desc)) {
    Write-Host "[Dry-Run] Verified safety checks and boot payload for Disk $DiskNumber (UpdateBootOnly=$UpdateBootOnly). No writes performed." -ForegroundColor Yellow
    exit 0
}

# Require Administrator only when actually partitioning/writing disk
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    throw "Writing to a USB disk requires an elevated (Run as Administrator) PowerShell prompt."
}

if ($UpdateBootOnly) {
    Write-Host "[1/3] Validating existing dual-partition Undervolty USB layout on Disk $DiskNumber..." -ForegroundColor Cyan
    $parts = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Sort-Object PartitionNumber)
    $pBoot = $parts | Where-Object { $_.PartitionNumber -eq 1 } | Select-Object -First 1
    $pData = $parts | Where-Object { $_.PartitionNumber -eq 2 } | Select-Object -First 1
    if (-not $pBoot -or -not $pData) {
        throw "Disk $DiskNumber does not have the expected dual-partition (UVBOOT + UVDATA) layout. Run without -UpdateBootOnly to initialize it."
    }
    $bootVolPath = @($pBoot.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}\' }) | Select-Object -First 1
    $bootVolInfo = Get-CimInstance Win32_Volume -ErrorAction SilentlyContinue | Where-Object { $_.DeviceID -eq $bootVolPath } | Select-Object -First 1
    $dataVolPath = @($pData.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}\' }) | Select-Object -First 1
    $dataVolInfo = Get-CimInstance Win32_Volume -ErrorAction SilentlyContinue | Where-Object { $_.DeviceID -eq $dataVolPath } | Select-Object -First 1
    if ($bootVolInfo -and ($bootVolInfo.Label -ne 'UVBOOT')) {
        throw "SAFETY BLOCK: Partition 1 on Disk $DiskNumber has label '$($bootVolInfo.Label)' (expected 'UVBOOT'). Aborting!"
    }
    if ($dataVolInfo -and ($dataVolInfo.Label -ne 'UVDATA')) {
        throw "SAFETY BLOCK: Partition 2 on Disk $DiskNumber has label '$($dataVolInfo.Label)' (expected 'UVDATA'). Aborting!"
    }
    if ($pBoot.Size -gt 1GB) {
        throw "SAFETY BLOCK: Partition 1 size ($([Math]::Round($pBoot.Size / 1MB, 1)) MB) exceeds expected UVBOOT ESP ceiling (1024 MB). Aborting!"
    }

    $relFiles = @(
        'EFI\BOOT\BOOTX64.EFI',
        'boot\vmlinuz',
        'boot\initramfs.img',
        'boot\.undervolty-usb-boot',
        'boot\grub\grub.cfg'
    )

    function Assert-UvBootSha256 {
        param(
            [Parameter(Mandatory)][string]$SourceRoot,
            [Parameter(Mandatory)][string]$TargetRoot,
            [Parameter(Mandatory)][string[]]$RelativeFiles
        )
        foreach ($rel in $RelativeFiles) {
            $srcHash = (Get-FileHash -Path (Join-Path $SourceRoot $rel) -Algorithm SHA256).Hash
            $fs = [System.IO.File]::OpenRead((Join-Path $TargetRoot $rel))
            try {
                $sha = [System.Security.Cryptography.SHA256]::Create()
                try {
                    $dstHash = ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '')
                } finally { $sha.Dispose() }
            } finally { $fs.Dispose() }
            if ($srcHash -ne $dstHash) {
                throw "SHA-256 verification FAILED for UVBOOT:\$rel ($srcHash != $dstHash)!"
            }
            Write-Host "  [OK] $rel ($($dstHash.Substring(0, 12))...)" -ForegroundColor Green
        }
    }

    Write-Host "[2/3] Updating ONLY Partition 1 (UVBOOT) boot payload (Partition 2 UVDATA untouched)..." -ForegroundColor Cyan
    $copiedViaGuid = $false
    $verified = $false
    if ($bootVolPath) {
        try {
            [System.IO.Directory]::CreateDirectory((Join-Path $bootVolPath 'EFI\BOOT')) | Out-Null
            [System.IO.Directory]::CreateDirectory((Join-Path $bootVolPath 'boot\grub')) | Out-Null
            foreach ($rel in $relFiles) {
                $src = Join-Path $bootStage $rel
                $dst = Join-Path $bootVolPath $rel
                Copy-FileFlushed -SourcePath $src -DestinationPath $dst
            }
            $copiedViaGuid = $true
        } catch {
            Write-Host "  Direct volume-GUID copy unavailable ($($_.Exception.Message)); falling back to temporary drive letter..." -ForegroundColor Yellow
        }
    }

    if ($copiedViaGuid) {
        Write-Host "[3/3] Verifying SHA-256 checksums of all 5 updated UVBOOT files..." -ForegroundColor Cyan
        Assert-UvBootSha256 -SourceRoot $bootStage -TargetRoot $bootVolPath -RelativeFiles $relFiles
        $verified = $true
    } else {
        $origGptType = $pBoot.GptType
        $tempLetter = ''
        $flippedType = $false
        try {
            if ($origGptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}') {
                Set-Partition -DiskNumber $DiskNumber -PartitionNumber 1 -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -ErrorAction Stop
                $flippedType = $true
            }
            $pBootNow = Get-Partition -DiskNumber $DiskNumber -PartitionNumber 1
            if (-not $pBootNow.DriveLetter -or "$($pBootNow.DriveLetter)" -notmatch '^[A-Za-z]$') {
                Add-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber 1 -AssignDriveLetter -ErrorAction Stop
                Start-Sleep -Milliseconds 400
                $pBootNow = Get-Partition -DiskNumber $DiskNumber -PartitionNumber 1
            }
            $tempLetter = "$($pBootNow.DriveLetter)"
            if ($tempLetter -notmatch '^[A-Za-z]$') {
                throw "Failed to assign temporary drive letter to UVBOOT on Disk $DiskNumber."
            }
            $bootRoot = "${tempLetter}:\"
            New-Item -ItemType Directory -Force -Path (Join-Path $bootRoot 'EFI\BOOT'), (Join-Path $bootRoot 'boot\grub') | Out-Null
            foreach ($rel in $relFiles) {
                Copy-FileFlushed -SourcePath (Join-Path $bootStage $rel) -DestinationPath (Join-Path $bootRoot $rel)
            }
            try { Write-VolumeCache -DriveLetter $tempLetter -ErrorAction SilentlyContinue } catch {}
            Write-Host "[3/3] Verifying SHA-256 checksums of all 5 updated UVBOOT files..." -ForegroundColor Cyan
            Assert-UvBootSha256 -SourceRoot $bootStage -TargetRoot $bootRoot -RelativeFiles $relFiles
            $verified = $true
        } finally {
            if ($tempLetter -match '^[A-Za-z]$') {
                try { Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber 1 -AccessPath "${tempLetter}:\" -ErrorAction SilentlyContinue } catch {}
            }
            if ($flippedType) {
                try { Set-Partition -DiskNumber $DiskNumber -PartitionNumber 1 -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -ErrorAction SilentlyContinue } catch {}
            }
        }
    }

    if (-not $verified) {
        throw "UVBOOT update failed SHA-256 verification on Disk $DiskNumber!"
    }

    if ($SyncGpuRuntime) {
        $gpuSqfsSrc = Join-Path $DistDir 'gpu-runtime.sqfs'
        if (-not (Test-Path -Path $gpuSqfsSrc -PathType Leaf)) {
            throw "Requested -SyncGpuRuntime, but '$gpuSqfsSrc' was not found. Build with .\scripts\Build-UndervoltyUsb.ps1 -IncludeGpuRuntime first."
        }
        $dataTarget = if ($pData.DriveLetter -and "$($pData.DriveLetter)" -match '^[A-Za-z]$') {
            "$($pData.DriveLetter):\undervolty\gpu-runtime.sqfs"
        } elseif ($dataVolPath) {
            Join-Path $dataVolPath 'undervolty\gpu-runtime.sqfs'
        } else {
            throw "Could not resolve writable UVDATA path on Disk $DiskNumber for -SyncGpuRuntime."
        }
        Write-Host "[GPU] Syncing RAM-loadable gpu-runtime.sqfs to UVDATA (existing profiles/state preserved)..." -ForegroundColor Cyan
        Copy-FileFlushed -SourcePath $gpuSqfsSrc -DestinationPath $dataTarget
        if ($pData.DriveLetter -and "$($pData.DriveLetter)" -match '^[A-Za-z]$') {
            try { Write-VolumeCache -DriveLetter "$($pData.DriveLetter)" -ErrorAction SilentlyContinue } catch {}
        }
        $srcSqSha = (Get-FileHash -Path $gpuSqfsSrc -Algorithm SHA256).Hash
        $dstFs = [System.IO.File]::OpenRead($dataTarget)
        try {
            $dstSha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $dstSqSha = ([BitConverter]::ToString($dstSha.ComputeHash($dstFs))).Replace('-', '')
            } finally { $dstSha.Dispose() }
        } finally { $dstFs.Dispose() }
        if ($srcSqSha -ne $dstSqSha) {
            throw "SHA-256 verification FAILED for UVDATA:\undervolty\gpu-runtime.sqfs ($srcSqSha != $dstSqSha)!"
        }
        Write-Host "  [OK] gpu-runtime.sqfs synced & verified ($($dstSqSha.Substring(0, 12))...)" -ForegroundColor Green
    }

    Write-Host ""
    if ($SyncGpuRuntime) {
        Write-Host "[OK] UVBOOT + gpu-runtime.sqfs updated cleanly on Disk $DiskNumber! Existing UVDATA profiles/state preserved." -ForegroundColor Green
    } else {
        Write-Host "[OK] UVBOOT updated cleanly on Disk $DiskNumber! Partition 2 (UVDATA) was NOT touched." -ForegroundColor Green
    }
    exit 0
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
foreach ($rel in $reqRelFiles) {
    Copy-FileFlushed -SourcePath (Join-Path $bootStage $rel) -DestinationPath (Join-Path $bootRoot $rel)
}
try { Write-VolumeCache -DriveLetter "$($pBoot.DriveLetter)" -ErrorAction SilentlyContinue } catch {}
foreach ($rel in $reqRelFiles) {
    $hSrc = (Get-FileHash -Path (Join-Path $bootStage $rel) -Algorithm SHA256).Hash
    $hDst = (Get-FileHash -Path (Join-Path $bootRoot $rel) -Algorithm SHA256).Hash
    if ($hSrc -ne $hDst) {
        throw "SHA-256 verification FAILED for UVBOOT:\$rel ($hSrc != $hDst)!"
    }
}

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

$gpuSqfsSrc = Join-Path $DistDir 'gpu-runtime.sqfs'
if (Test-Path -Path $gpuSqfsSrc -PathType Leaf) {
    Write-Host "  Copying RAM-loadable Linux GPU Runtime Pack (gpu-runtime.sqfs) to UVDATA..." -ForegroundColor Cyan
    $gpuSqfsDst = Join-Path $uvDir 'gpu-runtime.sqfs'
    Copy-FileFlushed -SourcePath $gpuSqfsSrc -DestinationPath $gpuSqfsDst
    $sqSrcSha = (Get-FileHash -Path $gpuSqfsSrc -Algorithm SHA256).Hash
    $sqDstSha = (Get-FileHash -Path $gpuSqfsDst -Algorithm SHA256).Hash
    if ($sqSrcSha -ne $sqDstSha) {
        throw "SHA-256 verification FAILED for UVDATA:\undervolty\gpu-runtime.sqfs ($sqSrcSha != $sqDstSha)!"
    }
    Write-Host "  [OK] gpu-runtime.sqfs verified ($($sqDstSha.Substring(0, 12))...)" -ForegroundColor Green
}

try { Write-VolumeCache -DriveLetter "$($pData.DriveLetter)" -ErrorAction SilentlyContinue } catch {}

# Flip Partition 1 GPT type to true UEFI EFI System Partition (ESP) & hide its drive letter from Explorer
try { Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber -AccessPath "$($pBoot.DriveLetter):\" -ErrorAction SilentlyContinue } catch {}
try { Set-Partition -DiskNumber $DiskNumber -PartitionNumber $pBoot.PartitionNumber -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -ErrorAction SilentlyContinue } catch {}
if (-not [string]::IsNullOrWhiteSpace($tempExtractedStage) -and (Test-Path -Path $tempExtractedStage)) {
    Remove-Item -Path $tempExtractedStage -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "[OK] Undervolty USB is READY!" -ForegroundColor Green
Write-Host "  Writable USB data drive: $dataRoot (label UVDATA)" -ForegroundColor White
Write-Host "  Next: Reboot PC -> Disable Secure Boot in BIOS (if enabled) -> Boot from USB via F8/F11/F12!" -ForegroundColor Cyan

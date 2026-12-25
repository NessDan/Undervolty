#Requires -Version 7.0
<#
.SYNOPSIS
    Auto-Detect Undervolty USB Drives & 1-Click Import Profiles into Windows Undervolty.

.DESCRIPTION
    Scans plugged-in removable USB drives (UVDATA volume or explicit -UsbPath) for
    finished Undervolty USB tunes (.uvprofile.json, state.json, or UV1 transfer code),
    displays the verified per-core CO summary, and imports directly into Windows
    Undervolty's local Profile Vault via scripts/lib/ProfileVault.ps1.

.EXAMPLE
    .\scripts\Import-UndervoltyUsb.ps1
    .\scripts\Import-UndervoltyUsb.ps1 -UsbPath "E:\undervolty" -Activate -AddSafetyMargin 1
#>
[CmdletBinding()]
param(
    [string]$UsbPath = '',
    [string]$Name = '',
    [string]$Notes = '',
    [ValidateRange(0, 10)][int]$AddSafetyMargin = 0,
    [switch]$Activate,
    [switch]$ApplyNow,
    [switch]$ForceCpuMismatch,
    [switch]$SyncCloud,
    [switch]$ListOnly,
    [switch]$Json,
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
if (Test-Path (Join-Path $PSScriptRoot 'lib\QrCode.ps1')) { . (Join-Path $PSScriptRoot 'lib\QrCode.ps1') }
if (Test-Path (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')) { . (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1') }
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')
. (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1')

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride

function Find-UndervoltyUsbSources {
    param([string]$ExplicitPath = '')
    $found = [System.Collections.Generic.List[object]]::new()
    $roots = [System.Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (-not (Test-Path -Path $ExplicitPath)) {
            throw "Specified -UsbPath not found: '$ExplicitPath'"
        }
        $roots.Add((Resolve-Path -Path $ExplicitPath).Path)
    } else {
        foreach ($vol in @(Get-Volume | Where-Object { $_.DriveLetter -and ($_.DriveType -eq 'Removable' -or $_.FileSystemLabel -ieq 'UVDATA') })) {
            $cand = Join-Path "$($vol.DriveLetter):\" 'undervolty'
            if (Test-Path -Path $cand -PathType Container) {
                $roots.Add($cand)
            }
        }
    }

    foreach ($r in $roots) {
        $profDir = Join-Path $r 'profiles'
        if (Test-Path -Path $profDir -PathType Container) {
            foreach ($f in @(Get-ChildItem -Path $profDir -Filter '*.uvprofile.json' -File | Sort-Object LastWriteTimeUtc -Descending)) {
                $found.Add([PSCustomObject]@{ Kind = 'uvprofile'; Path = $f.FullName; Root = $r; ModifiedUtc = $f.LastWriteTimeUtc.ToString('O') })
            }
        }
        $stPath = Join-Path $r 'state\state.json'
        if (Test-Path -Path $stPath -PathType Leaf) {
            $found.Add([PSCustomObject]@{ Kind = 'state'; Path = $stPath; Root = $r; ModifiedUtc = (Get-Item $stPath).LastWriteTimeUtc.ToString('O') })
        }
        $uv1Path = Join-Path $r 'exports\transfer_code.txt'
        if (Test-Path -Path $uv1Path -PathType Leaf) {
            $found.Add([PSCustomObject]@{ Kind = 'uv1'; Path = $uv1Path; Root = $r; ModifiedUtc = (Get-Item $uv1Path).LastWriteTimeUtc.ToString('O') })
        }
    }
    return @($found)
}

$sources = @(Find-UndervoltyUsbSources -ExplicitPath $UsbPath)
if ($sources.Count -eq 0) {
    if ($Json) {
        Write-Output (@{ ok = $false; error = 'NO_USB_PROFILES_FOUND'; sources = @() } | ConvertTo-Json -Compress)
    } else {
        Write-Host "No Undervolty USB profiles found on removable USB drives (label UVDATA)." -ForegroundColor Yellow
        Write-Host "Plug in your Undervolty USB stick or pass -UsbPath 'E:\undervolty'." -ForegroundColor Gray
    }
    exit 1
}

if ($ListOnly) {
    if ($Json) {
        Write-Output (@{ ok = $true; count = $sources.Count; sources = $sources } | ConvertTo-Json -Depth 5 -Compress)
    } else {
        $sources | Format-Table Kind, Path, ModifiedUtc -AutoSize
    }
    exit 0
}

# Prefer newest .uvprofile.json, else state.json, else UV1 transfer code
$chosen = $sources | Where-Object { $_.Kind -eq 'uvprofile' } | Select-Object -First 1
if ($null -eq $chosen) { $chosen = $sources | Where-Object { $_.Kind -eq 'state' } | Select-Object -First 1 }
if ($null -eq $chosen) { $chosen = $sources[0] }

$importTarget = if ($chosen.Kind -eq 'uv1') {
    (Get-Content -Path $chosen.Path -Raw).Trim()
} else {
    $chosen.Path
}

$saved = Import-SavedProfile -Config $cfg -SourcePath $importTarget -Name $Name -Notes $Notes -SyncCloud:$SyncCloud
$activated = $null
if ($Activate) {
    $activated = Invoke-ActivateSavedProfile -Config $cfg -ProfileId $saved['id'] `
        -AddSafetyMargin $AddSafetyMargin -ApplyNow:$ApplyNow -ForceCpuMismatch:$ForceCpuMismatch
}

$result = [ordered]@{
    ok          = $true
    sourceKind  = $chosen.Kind
    sourcePath  = $chosen.Path
    profileId   = $saved['id']
    profileName = $saved['name']
    cpuName     = $saved['cpuName']
    avgCo       = $saved['avgCo']
    coSummary   = $saved['coSummary']
    activated   = ($null -ne $activated)
    appliedLive = if ($null -ne $activated) { [bool]$activated.AppliedLive } else { $false }
}

if ($Json) {
    Write-Output ($result | ConvertTo-Json -Depth 6 -Compress)
} else {
    Write-Host ""
    Write-Host "[OK] Imported Undervolty USB profile into Windows Undervolty!" -ForegroundColor Green
    Write-Host "  Source:  $($chosen.Path)" -ForegroundColor Gray
    Write-Host "  Profile: $($saved['name']) (id=$($saved['id']))" -ForegroundColor White
    Write-Host "  CPU:     $($saved['cpuName'])" -ForegroundColor White
    Write-Host "  Avg CO:  $($saved['avgCo'])  |  Per-Core: $($saved['coSummary'])" -ForegroundColor Cyan
    if ($null -ne $activated) {
        Write-Host "  Activated in Windows Undervolty (Safety Dial +$($activated.UserSafetyAddCo), Live Applied=$($activated.AppliedLive))." -ForegroundColor Green
    } else {
        Write-Host "  Tip: Activate & apply with .\scripts\Manage-Profiles.ps1 -Load -Id $($saved['id']) -ApplyNow" -ForegroundColor Gray
    }
    Write-Host ""
}

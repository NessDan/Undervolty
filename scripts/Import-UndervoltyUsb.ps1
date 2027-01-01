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
if (Test-Path (Join-Path $PSScriptRoot 'lib\GpuTuner.ps1')) { . (Join-Path $PSScriptRoot 'lib\GpuTuner.ps1') }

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
            foreach ($gf in @(Get-ChildItem -Path $profDir -Filter '*.uvgpu.json' -File | Sort-Object LastWriteTimeUtc -Descending)) {
                $found.Add([PSCustomObject]@{ Kind = 'uvgpu'; Path = $gf.FullName; Root = $r; ModifiedUtc = $gf.LastWriteTimeUtc.ToString('O') })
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

# Prefer newest .uvprofile.json, else state.json, else UV1 transfer code; also support GPU-only (.uvgpu.json) USB sticks!
$chosen = $sources | Where-Object { $_.Kind -eq 'uvprofile' } | Select-Object -First 1
if ($null -eq $chosen) { $chosen = $sources | Where-Object { $_.Kind -eq 'state' } | Select-Object -First 1 }
if ($null -eq $chosen) { $chosen = $sources | Where-Object { $_.Kind -eq 'uv1' } | Select-Object -First 1 }

if ($null -eq $chosen) {
    # GPU-only USB stick: import all .uvgpu.json profiles cleanly without requiring a CPU tune!
    $gpuRoot = ($sources | Where-Object { $_.Kind -eq 'uvgpu' } | Select-Object -First 1).Root
    $gpuImportResult = if (Get-Command Import-UsbGpuProfiles -ErrorAction SilentlyContinue) {
        Import-UsbGpuProfiles -UsbPath $gpuRoot -Config $cfg
    } else { $null }
    $importedGpuCount = if ($null -ne $gpuImportResult) { [int]$gpuImportResult.ImportedCount } else { 0 }
    $gpuOnlyRes = [ordered]@{
        ok                  = ($importedGpuCount -gt 0)
        sourceKind          = 'uvgpu'
        sourcePath          = $gpuRoot
        profileId           = ''
        profileName         = ''
        cpuName             = ''
        avgCo               = $null
        coSummary           = ''
        activated           = $false
        appliedLive         = $false
        telemetrySynced     = $false
        siliconLottery      = $null
        importedGpuProfiles = $importedGpuCount
        gpuProfiles         = if ($null -ne $gpuImportResult) { @($gpuImportResult.Profiles) } else { @() }
    }
    if ($Json) {
        Write-Output ($gpuOnlyRes | ConvertTo-Json -Depth 6 -Compress)
    } else {
        Write-Host ""
        Write-Host "[OK] Imported $importedGpuCount Undervolty USB GPU profile(s) (.uvgpu.json) into Windows Undervolty!" -ForegroundColor Green
        Write-Host "  Target: $($gpuImportResult.TargetDir)" -ForegroundColor Cyan
        Write-Host ""
    }
    exit $(if ($importedGpuCount -gt 0) { 0 } else { 1 })
}

$importTarget = if ($chosen.Kind -eq 'uv1') {
    (Get-Content -Path $chosen.Path -Raw).Trim()
} else {
    $chosen.Path
}

$saved = Import-SavedProfile -Config $cfg -SourcePath $importTarget -Name $Name -Notes $Notes -SyncCloud:$SyncCloud

# Seamless zero-click Silicon Lottery leaderboard sync when opted in
$telemetrySynced = $false
$liveSiliconLottery = $null
try {
    $consent = Get-TelemetryConsent -Config $cfg
    $embState = if ($null -ne $saved) { Get-Prop $saved 'state' $null } else { $null }
    if ($consent.OptedIn -and
        $null -ne $embState -and
        ([string](Get-Prop $embState 'status' '') -eq 'COMPLETED') -and
        (-not [bool](Get-Prop $embState 'simulated' $false))) {
        $impBclk = [double](Get-Prop $saved 'bclkMhz' 100.0)
        $tRes = Send-UndervoltyTelemetry -Config $cfg -State $embState -BclkOverride $impBclk -SkipLocalCsv -SkipStateWrite -SkipCloudVaultAutoSave
        if ($null -ne $tRes -and $tRes.Ok -and $null -ne $tRes.SiliconLottery) {
            $telemetrySynced = $true
            $liveSiliconLottery = $tRes.SiliconLottery
            if ($embState -is [System.Collections.IDictionary]) {
                $embState['siliconLottery'] = $liveSiliconLottery
            }
            $saved['lotteryTier'] = [string](Get-Prop $liveSiliconLottery 'tier' '')
            $pctVal = Get-Prop $liveSiliconLottery 'percentile' $null
            if ($null -ne $pctVal) { $saved['lotteryPercentile'] = [int][Math]::Round([double]$pctVal) }
            $profDirPath = Get-ProfilesDirectory -Config $cfg
            $savedFilePath = Join-Path $profDirPath "$($saved['id']).uvprofile.json"
            if (Test-Path -Path $savedFilePath) {
                Save-JsonAtomic -Path $savedFilePath -Data $saved
            }
        }
    }
}
catch {
    # Offline or network errors must never fail USB profile import
}

# Automatically import any companion .uvgpu.json GPU undervolt profiles from the USB stick
$gpuImportResult = $null
if (Get-Command Import-UsbGpuProfiles -ErrorAction SilentlyContinue) {
    try {
        $gpuImportResult = Import-UsbGpuProfiles -UsbPath $chosen.Root -Config $cfg
    }
    catch {
        $gpuImportResult = $null
    }
}
$importedGpuCount = if ($null -ne $gpuImportResult) { [int]$gpuImportResult.ImportedCount } else { 0 }

$activated = $null
if ($Activate) {
    $activated = Invoke-ActivateSavedProfile -Config $cfg -ProfileId $saved['id'] `
        -AddSafetyMargin $AddSafetyMargin -ApplyNow:$ApplyNow -ForceCpuMismatch:$ForceCpuMismatch
}

$result = [ordered]@{
    ok                  = $true
    sourceKind          = $chosen.Kind
    sourcePath          = $chosen.Path
    profileId           = $saved['id']
    profileName         = $saved['name']
    cpuName             = $saved['cpuName']
    avgCo               = $saved['avgCo']
    coSummary           = $saved['coSummary']
    activated           = ($null -ne $activated)
    appliedLive         = if ($null -ne $activated) { [bool]$activated.AppliedLive } else { $false }
    telemetrySynced     = $telemetrySynced
    siliconLottery      = $liveSiliconLottery
    importedGpuProfiles = $importedGpuCount
    gpuProfiles         = if ($null -ne $gpuImportResult) { @($gpuImportResult.Profiles) } else { @() }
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
    if ($telemetrySynced -and $null -ne $liveSiliconLottery) {
        $tierDisp = [string](Get-Prop $liveSiliconLottery 'tier' '')
        $topDisp = Get-Prop $liveSiliconLottery 'topPercent' $null
        Write-Host "  Rank:    $tierDisp (Top ${topDisp}% • Live Global Cohort synced)" -ForegroundColor Magenta
    }
    if ($importedGpuCount -gt 0) {
        Write-Host "  GPU Lab: Imported $importedGpuCount .uvgpu.json profile(s) into $($gpuImportResult.TargetDir)" -ForegroundColor Cyan
    }
    if ($null -ne $activated) {
        Write-Host "  Activated in Windows Undervolty (Safety Dial +$($activated.UserSafetyAddCo), Live Applied=$($activated.AppliedLive))." -ForegroundColor Green
    } else {
        Write-Host "  Tip: Activate & apply with .\scripts\Manage-Profiles.ps1 -Load -Id $($saved['id']) -ApplyNow" -ForegroundColor Gray
    }
    Write-Host ""
}

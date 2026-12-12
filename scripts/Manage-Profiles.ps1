#Requires -Version 7.0
<#
.SYNOPSIS
    Manage Undervolty Named Local Profiles, Portable Tune Imports, and Opt-In Cloudflare Cloud Vault backups.
.EXAMPLE
    .\scripts\Manage-Profiles.ps1 -List
    .\scripts\Manage-Profiles.ps1 -Save -Name "BCLK2 105.5 Max" -Notes "BCLK2=105.5 MHz, PBO +200" -BclkMhz 105.5 -SyncCloud
    .\scripts\Manage-Profiles.ps1 -Load -Id bclk2-105-5-max -AddSafetyMargin 2
    .\scripts\Manage-Profiles.ps1 -Import -Path "$env:USERPROFILE\Downloads\Undervolty-Portable"
    .\scripts\Manage-Profiles.ps1 -CloudLookup -Json
    .\scripts\Manage-Profiles.ps1 -CloudRestore -Slug auto-overnight -AddSafetyMargin 2 -Activate
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List')][switch]$List,

    [Parameter(ParameterSetName = 'Save', Mandatory)][switch]$Save,
    [Parameter(ParameterSetName = 'Save', Mandatory)]
    [Parameter(ParameterSetName = 'Import')]
    [string]$Name = '',
    [Parameter(ParameterSetName = 'Save')]
    [Parameter(ParameterSetName = 'Import')]
    [string]$Notes = '',
    [Parameter(ParameterSetName = 'Save')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidateRange(95.0, 120.0)]
    [double]$BclkMhz = 100.0,
    [Parameter(ParameterSetName = 'Save')]
    [Parameter(ParameterSetName = 'Import')]
    [switch]$SyncCloud,
    [Parameter(ParameterSetName = 'Save')]
    [string]$SlugOverride = '',

    [Parameter(ParameterSetName = 'Load', Mandatory)][switch]$Load,
    [Parameter(ParameterSetName = 'Delete', Mandatory)][switch]$Delete,
    [Parameter(ParameterSetName = 'Export', Mandatory)][switch]$Export,
    [Parameter(ParameterSetName = 'Load', Mandatory)]
    [Parameter(ParameterSetName = 'Delete', Mandatory)]
    [Parameter(ParameterSetName = 'Export', Mandatory)]
    [string]$Id = '',

    [Parameter(ParameterSetName = 'Import', Mandatory)][switch]$Import,
    [Parameter(ParameterSetName = 'Export', Mandatory)]
    [Parameter(ParameterSetName = 'Import', Mandatory)]
    [string]$Path = '',

    [Parameter(ParameterSetName = 'Load')]
    [Parameter(ParameterSetName = 'CloudRestore')]
    [ValidateRange(0, 10)]
    [int]$AddSafetyMargin = 0,
    [Parameter(ParameterSetName = 'Load')]
    [Parameter(ParameterSetName = 'CloudRestore')]
    [switch]$ApplyNow,
    [Parameter(ParameterSetName = 'Load')]
    [Parameter(ParameterSetName = 'CloudRestore')]
    [switch]$ForceCpuMismatch,

    [Parameter(ParameterSetName = 'CloudLookup', Mandatory)][switch]$CloudLookup,

    [Parameter(ParameterSetName = 'CloudRestore', Mandatory)][switch]$CloudRestore,
    [Parameter(ParameterSetName = 'CloudRestore', Mandatory)]
    [Parameter(ParameterSetName = 'CloudDelete')]
    [string]$Slug = '',
    [Parameter(ParameterSetName = 'CloudRestore')][switch]$Activate,

    [Parameter(ParameterSetName = 'CloudSyncAll', Mandatory)][switch]$CloudSyncAll,

    [Parameter(ParameterSetName = 'CloudDelete', Mandatory)][switch]$CloudDelete,
    [Parameter(ParameterSetName = 'CloudDelete')][switch]$All,

    [Parameter(ParameterSetName = 'ScanPortable', Mandatory)][switch]$ScanPortable,

    [switch]$Json,
    [string]$RuntimeRootOverride = '',
    [string]$SmuCtlPathOverride = '',
    [string]$VaultHashOverride = '',
    [string]$VaultBaseUrlOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
if (Test-Path (Join-Path $PSScriptRoot 'lib\QrCode.ps1')) { . (Join-Path $PSScriptRoot 'lib\QrCode.ps1') }
if (Test-Path (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')) { . (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1') }
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')
. (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1')

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride
if (-not [string]::IsNullOrWhiteSpace($SmuCtlPathOverride)) {
    $cfg.Paths.SmuCtlExe = $SmuCtlPathOverride
}

function Write-ResultOutput {
    param(
        [Parameter(Mandatory)]$Payload,
        [switch]$AsJson
    )
    if ($AsJson) {
        Write-Output ($Payload | ConvertTo-Json -Depth 10 -Compress)
    }
}

# ==============================================================================
# MODE: -List
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'List') {
    $profiles = @(Get-SavedProfiles -Config $cfg)
    $liveId = $null
    try { $liveId = Get-LiveProcessorIdentity } catch {}

    $summaries = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $profiles) {
        $st = Get-Prop $p 'state' $null
        $hwMatch = if ($null -ne $st) { Test-StateMatchesHardware -State $st -LiveIdentity $liveId } else { $null }
        $summaries.Add([ordered]@{
            id                = [string](Get-Prop $p 'id' '')
            name              = [string](Get-Prop $p 'name' '')
            notes             = [string](Get-Prop $p 'notes' '')
            bclkMhz           = ConvertTo-SafeBclkMhz -Value (Get-Prop $p 'bclkMhz' 100.0)
            savedUtc          = Convert-IsoUtcString (Get-Prop $p 'savedUtc' '')
            cloudSyncedUtc    = $( $csRaw = Get-Prop $p 'cloudSyncedUtc' $null; if ($null -ne $csRaw -and (-not [string]::IsNullOrWhiteSpace([string]$csRaw))) { Convert-IsoUtcString $csRaw } else { $null } )
            cpuName           = [string](Get-Prop $p 'cpuName' '')
            cpuid             = [string](Get-Prop $p 'cpuid' '')
            physicalCores     = [int](Get-Prop $p 'physicalCores' 0)
            ccds              = [int](Get-Prop $p 'ccds' 1)
            isX3d             = [bool](Get-Prop $p 'isX3d' $false)
            tuningProfile     = [string](Get-Prop $p 'tuningProfile' '')
            avgCo             = [double](Get-Prop $p 'avgCo' 0.0)
            minCo             = [int](Get-Prop $p 'minCo' 0)
            maxCo             = [int](Get-Prop $p 'maxCo' 0)
            coSummary         = [string](Get-Prop $p 'coSummary' '')
            pboMode           = [string](Get-Prop $p 'pboMode' '')
            pboPpt            = Get-Prop $p 'pboPpt' $null
            pboTdc            = Get-Prop $p 'pboTdc' $null
            pboEdc            = Get-Prop $p 'pboEdc' $null
            fmaxMhz           = Get-Prop $p 'fmaxMhz' $null
            allCoreOpsPerSec  = Get-Prop $p 'allCoreOpsPerSec' $null
            ycMultiSec        = Get-Prop $p 'ycMultiSec' $null
            peakTempC         = Get-Prop $p 'peakTempC' $null
            lotteryTier       = [string](Get-Prop $p 'lotteryTier' '')
            lotteryPercentile = Get-Prop $p 'lotteryPercentile' $null
            matchesLiveCpu    = if ($null -ne $hwMatch) { [bool]$hwMatch.Matches } else { $false }
        })
    }

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok          = $true
            profilesDir = Get-ProfilesDirectory -Config $cfg
            count       = $summaries.Count
            profiles    = $summaries.ToArray()
        })
        exit 0
    }

    if ($summaries.Count -eq 0) {
        Write-Host "No saved profiles yet in $(Get-ProfilesDirectory -Config $cfg)." -ForegroundColor Yellow
        Write-Host "Use: .\scripts\Manage-Profiles.ps1 -Save -Name `"Daily Tune`" to save your active state.json." -ForegroundColor Gray
        exit 0
    }

    Write-Host ""
    Write-Host "=== Undervolty Saved Local Profiles ($($summaries.Count)) ===" -ForegroundColor Cyan
    foreach ($s in $summaries) {
        $cpuTag = if ($s['matchesLiveCpu']) { '[This CPU]' } else { '[Other CPU]' }
        $cloudTag = if (-not [string]::IsNullOrWhiteSpace([string]$s['cloudSyncedUtc'])) { '[Cloud Synced]' } else { '[Local Only]' }
        $bclkFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1} MHz', [double]$s['bclkMhz'])
        $avgFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', [double]$s['avgCo'])
        Write-Host ("  {0,-28} {1}  {2} {3}" -f $s['id'], $s['name'], $cpuTag, $cloudTag) -ForegroundColor White
        Write-Host ("    CPU: {0} | Depth: {1} | Avg CO: {2} ({3}) | BCLK: {4}" -f $s['cpuName'], $s['tuningProfile'], $avgFmt, $s['coSummary'], $bclkFmt) -ForegroundColor Gray
        if (-not [string]::IsNullOrWhiteSpace($s['notes'])) {
            Write-Host ("    Notes: {0}" -f $s['notes']) -ForegroundColor DarkGray
        }
    }
    Write-Host ""
    exit 0
}

# ==============================================================================
# MODE: -Save
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Save') {
    $stFile = $cfg.Paths.StateFile
    if (-not (Test-Path -Path $stFile)) {
        throw "No active tuning state found at '$stFile'. Complete a tuning run or import a profile first."
    }
    $state = Read-JsonShared -Path $stFile -AsHashtable
    if ($null -eq $state) {
        throw "Failed to parse state file '$stFile'."
    }
    $saved = Save-NamedProfile -Config $cfg -State $state -Name $Name -Notes $Notes -BclkMhz $BclkMhz `
        -SyncCloud:$SyncCloud -SlugOverride $SlugOverride `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok             = $true
            id             = $saved['id']
            name           = $saved['name']
            savedUtc       = $saved['savedUtc']
            cloudSyncedUtc = $saved['cloudSyncedUtc']
            avgCo          = $saved['avgCo']
            coSummary      = $saved['coSummary']
            bclkMhz        = $saved['bclkMhz']
        })
    }
    else {
        Write-Host "[OK] Saved profile '$($saved['name'])' (id=$($saved['id']), avg CO=$($saved['avgCo']), CO=$($saved['coSummary']))." -ForegroundColor Green
        if (-not [string]::IsNullOrWhiteSpace([string]$saved['cloudSyncedUtc'])) {
            Write-Host "     Synced to Cloudflare Cloud Vault ($($saved['cloudSyncedUtc']))." -ForegroundColor Cyan
        }
    }
    exit 0
}

# ==============================================================================
# MODE: -Load
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Load') {
    $res = Invoke-ActivateSavedProfile -Config $cfg -ProfileId $Id -AddSafetyMargin $AddSafetyMargin `
        -ApplyNow:$ApplyNow -ForceCpuMismatch:$ForceCpuMismatch -SmuCtlPathOverride $SmuCtlPathOverride

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok              = $true
            id              = $res.ProfileId
            name            = $res.ProfileName
            userSafetyAddCo = $res.UserSafetyAddCo
            coSummary       = $res.CoSummary
            appliedLive     = $res.AppliedLive
            bootRefreshed   = $res.BootRefreshed
            applyScript     = if ($null -ne $res.Artifacts) { $res.Artifacts.ApplyScript } else { $null }
        })
    }
    else {
        Write-Host "[OK] Activated profile '$($res.ProfileName)' (id=$($res.ProfileId), safety=+$($res.UserSafetyAddCo), CO=$($res.CoSummary))." -ForegroundColor Green
        Write-Host "     Regenerated reports\Apply-FinalOverclock.ps1, FINAL_REPORT.md, dashboard.html, and CoreCycler-Export.ini." -ForegroundColor Gray
        if ($res.BootRefreshed) {
            Write-Host "     Refreshed Boot Auto-Apply staging for this CPU." -ForegroundColor Cyan
        }
        if ($res.AppliedLive) {
            Write-Host "     Applied live to Ryzen SMU!" -ForegroundColor Green
        }
    }
    exit 0
}

# ==============================================================================
# MODE: -Delete
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Delete') {
    $res = Remove-SavedProfile -Config $cfg -ProfileId $Id
    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok      = $true
            id      = $res.ProfileId
            deleted = $res.Deleted
        })
    }
    else {
        if ($res.Deleted) {
            Write-Host "[OK] Deleted local profile '$($res.ProfileId)'." -ForegroundColor Green
        } else {
            Write-Host "[WARN] Local profile '$($res.ProfileId)' was not found." -ForegroundColor Yellow
        }
    }
    exit 0
}

# ==============================================================================
# MODE: -Export
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Export') {
    $res = Export-SavedProfile -Config $cfg -ProfileId $Id -DestinationPath $Path
    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok   = $true
            id   = $res.ProfileId
            name = $res.Name
            path = $res.Path
        })
    }
    else {
        Write-Host "[OK] Exported profile '$($res.Name)' (id=$($res.ProfileId)) to $($res.Path)." -ForegroundColor Green
    }
    exit 0
}

# ==============================================================================
# MODE: -Import
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'Import') {
    $bclkArg = if ($PSBoundParameters.ContainsKey('BclkMhz')) { [Nullable[double]]$BclkMhz } else { $null }
    $saved = Import-SavedProfile -Config $cfg -SourcePath $Path -Name $Name -Notes $Notes `
        -BclkMhz $bclkArg -SyncCloud:$SyncCloud `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok        = $true
            id        = $saved['id']
            name      = $saved['name']
            cpuName   = $saved['cpuName']
            avgCo     = $saved['avgCo']
            coSummary = $saved['coSummary']
            bclkMhz   = $saved['bclkMhz']
        })
    }
    else {
        Write-Host "[OK] Imported profile '$($saved['name'])' (id=$($saved['id']), CPU=$($saved['cpuName']), avg CO=$($saved['avgCo']))." -ForegroundColor Green
    }
    exit 0
}

# ==============================================================================
# MODE: -CloudLookup
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'CloudLookup') {
    $st = if (Test-Path -Path $cfg.Paths.StateFile) { Read-JsonShared -Path $cfg.Paths.StateFile } else { $null }
    $res = Get-CloudVaultProfiles -Config $cfg -State $st `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok        = $res.Ok
            vaultHash = $res.VaultHash
            count     = $res.Count
            profiles  = @($res.Profiles)
            reason    = $res.Reason
        })
        if (-not $res.Ok) { exit 1 }
        exit 0
    }

    if (-not $res.Ok) {
        Write-Host "[WARN] Cloud Vault lookup failed: $($res.Reason)" -ForegroundColor Yellow
        exit 1
    }
    if ($res.Count -eq 0) {
        Write-Host "No Cloud Vault backups found for this Motherboard + CPU hardware hash." -ForegroundColor Yellow
        exit 0
    }
    Write-Host ""
    Write-Host "=== Cloud Profile Vault Backups ($($res.Count)) ===" -ForegroundColor Cyan
    foreach ($cp in @($res.Profiles)) {
        $slugVal = [string](Get-Prop $cp 'profileSlug' '')
        $lblVal = [string](Get-Prop $cp 'profileLabel' $slugVal)
        $avgVal = [double](Get-Prop $cp 'avgFinalCo' 0.0)
        $coSum = [string](Get-Prop $cp 'coSummary' '')
        $upd = Convert-IsoUtcString (Get-Prop $cp 'updatedUtc' '')
        $avgFmt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1}', $avgVal)
        Write-Host ("  {0,-28} {1} (Avg CO {2} | {3})" -f $slugVal, $lblVal, $avgFmt, $coSum) -ForegroundColor White
        Write-Host ("    Updated: {0} | Tuning: {1}" -f $upd, (Get-Prop $cp 'tuningProfile' '')) -ForegroundColor Gray
    }
    Write-Host ""
    exit 0
}

# ==============================================================================
# MODE: -CloudRestore
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'CloudRestore') {
    $st = if (Test-Path -Path $cfg.Paths.StateFile) { Read-JsonShared -Path $cfg.Paths.StateFile } else { $null }
    $lookup = Get-CloudVaultProfiles -Config $cfg -State $st `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride
    if (-not $lookup.Ok) {
        throw "Cloud Vault lookup failed: $($lookup.Reason)"
    }
    $targetSlug = ConvertTo-ProfileSlug -Name $Slug
    $match = @($lookup.Profiles) | Where-Object {
        $s = [string](Get-Prop $_ 'profileSlug' '')
        ($s -ieq $Slug) -or ($s -ieq $targetSlug)
    } | Select-Object -First 1

    if ($null -eq $match) {
        throw "Cloud Vault profile '$Slug' not found for this Motherboard + CPU."
    }

    $restoredState = ConvertFrom-CloudVaultProfileToState -CloudProfile $match
    $lbl = [string](Get-Prop $match 'profileLabel' $Slug)
    if ([string]::IsNullOrWhiteSpace($lbl)) { $lbl = $Slug }
    $cNotes = [string](Get-Prop $match 'notes' '')
    $cBclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $match 'bclkMhz' 100.0)
    $cUpd = Convert-IsoUtcString (Get-Prop $match 'updatedUtc' ([DateTime]::UtcNow.ToString('O')))
    $cSlug = [string](Get-Prop $match 'profileSlug' $targetSlug)

    $saved = Save-NamedProfile -Config $cfg -State $restoredState -Name $lbl -Notes $cNotes -BclkMhz $cBclk `
        -SlugOverride $cSlug -CloudSyncedUtcOverride $cUpd

    $activated = $null
    if ($Activate) {
        $activated = Invoke-ActivateSavedProfile -Config $cfg -ProfileId $saved['id'] `
            -AddSafetyMargin $AddSafetyMargin -ApplyNow:$ApplyNow `
            -ForceCpuMismatch:$ForceCpuMismatch -SmuCtlPathOverride $SmuCtlPathOverride
    }

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok              = $true
            id              = $saved['id']
            name            = $saved['name']
            coSummary       = if ($null -ne $activated) { $activated.CoSummary } else { $saved['coSummary'] }
            activated       = ($null -ne $activated)
            userSafetyAddCo = if ($null -ne $activated) { $activated.UserSafetyAddCo } else { 0 }
            appliedLive     = if ($null -ne $activated) { $activated.AppliedLive } else { $false }
        })
    }
    else {
        Write-Host "[OK] Restored Cloud Vault profile '$($saved['name'])' (id=$($saved['id'])) into local Profile Vault." -ForegroundColor Green
        if ($null -ne $activated) {
            Write-Host "     Activated with +$($activated.UserSafetyAddCo) safety margin (CO: $($activated.CoSummary))." -ForegroundColor Cyan
        }
    }
    exit 0
}

# ==============================================================================
# MODE: -CloudSyncAll
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'CloudSyncAll') {
    $consent = Get-TelemetryConsent -Config $cfg
    if (-not $consent.OptedIn) {
        if ($Json) {
            Write-ResultOutput -AsJson -Payload ([ordered]@{ ok = $false; reason = 'OptedOut'; synced = 0; skipped = 0; failed = 0 })
        } else {
            Write-Host "[WARN] Cloud Vault sync requires opt-in consent. Run Submit-Telemetry.ps1 -OptIn or toggle Cloud Sync in the app first." -ForegroundColor Yellow
        }
        exit 1
    }

    $profiles = @(Get-SavedProfiles -Config $cfg)
    $synced = 0; $skipped = 0; $failed = 0
    foreach ($p in $profiles) {
        $pSt = Get-Prop $p 'state' $null
        if ($null -eq $pSt -or [bool](Get-Prop $pSt 'simulated' $false)) {
            $skipped++
            continue
        }
        try {
            $profId = [string](Get-Prop $p 'id' '')
            $pName = [string](Get-Prop $p 'name' $profId)
            $pNotes = [string](Get-Prop $p 'notes' '')
            $pBclk = ConvertTo-SafeBclkMhz -Value (Get-Prop $p 'bclkMhz' 100.0)
            $cRes = Save-CloudVaultProfile -Config $cfg -State $pSt -ProfileSlug $profId -ProfileLabel $pName `
                -Notes $pNotes -BclkMhz $pBclk `
                -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride
            if ($null -ne $cRes -and $cRes.Ok -and $cRes.Saved) {
                $pHt = ConvertTo-OrderedHashtableRecursive -InputObject $p
                $pHt['cloudSyncedUtc'] = if (-not [string]::IsNullOrWhiteSpace($cRes.UpdatedUtc)) { $cRes.UpdatedUtc } else { [DateTime]::UtcNow.ToString('O') }
                Save-JsonAtomic -Path (Resolve-SafeProfilePath -Config $cfg -ProfileId $profId) -Data $pHt
                $synced++
            }
            else {
                $failed++
            }
        }
        catch {
            $failed++
        }
    }

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok      = ($failed -eq 0)
            total   = $profiles.Count
            synced  = $synced
            skipped = $skipped
            failed  = $failed
        })
    }
    else {
        Write-Host "[OK] Cloud Vault sync finished: $synced synced, $skipped skipped, $failed failed (total $($profiles.Count))." -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Yellow' })
    }
    if ($failed -gt 0) { exit 1 }
    exit 0
}

# ==============================================================================
# MODE: -CloudDelete
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'CloudDelete') {
    if (-not $All -and [string]::IsNullOrWhiteSpace($Slug)) {
        throw "Specify -Slug <slug> or -All when using -CloudDelete."
    }
    $st = if (Test-Path -Path $cfg.Paths.StateFile) { Read-JsonShared -Path $cfg.Paths.StateFile } else { $null }
    $res = Remove-CloudVaultProfile -Config $cfg -ProfileSlug $Slug -DeleteAll:$All -State $st `
        -VaultHashOverride $VaultHashOverride -VaultBaseUrlOverride $VaultBaseUrlOverride

    if ($res.Ok) {
        # Determine the target CPU identity of the deleted cloud vault so -CloudDelete -All never clears other CPUs' local sync badges
        $targetCpuName = ''
        $targetCpuid = ''
        if ($null -ne $st) {
            $stHw = Get-Prop $st 'hardware' $null
            $targetCpuName = Convert-NormalizedCpuName ([string](Get-Prop $stHw 'cpuName' ''))
            $targetCpuid = Convert-NormalizedCpuid ([string](Get-Prop $stHw 'cpuid' ''))
        }
        if ([string]::IsNullOrWhiteSpace($targetCpuName)) {
            try {
                $liveDel = Get-LiveProcessorIdentity
                if ($null -ne $liveDel) {
                    $targetCpuName = Convert-NormalizedCpuName ([string](Get-Prop $liveDel 'CpuName' ''))
                    $targetCpuid = Convert-NormalizedCpuid ([string](Get-Prop $liveDel 'Cpuid' ''))
                }
            } catch {}
        }

        # Clear cloudSyncedUtc stamp on matching local profile(s) for this CPU only
        foreach ($p in @(Get-SavedProfiles -Config $cfg)) {
            $profId = [string](Get-Prop $p 'id' '')
            $slugHit = ($All -or ($profId -ieq $Slug) -or ($profId -ieq (ConvertTo-ProfileSlug -Name $Slug)))
            if (-not $slugHit) { continue }
            $pCpu = Convert-NormalizedCpuName ([string](Get-Prop $p 'cpuName' ''))
            $pCpuid = Convert-NormalizedCpuid ([string](Get-Prop $p 'cpuid' ''))
            $cpuMatch = [string]::IsNullOrWhiteSpace($targetCpuName) -or ($pCpu -ieq $targetCpuName)
            if ($cpuMatch -and (-not [string]::IsNullOrWhiteSpace($targetCpuid)) -and (-not [string]::IsNullOrWhiteSpace($pCpuid))) {
                $cpuMatch = ($pCpuid -ieq $targetCpuid)
            }
            if ($cpuMatch -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $p 'cloudSyncedUtc' '')))) {
                try {
                    $pHt = ConvertTo-OrderedHashtableRecursive -InputObject $p
                    $pHt['cloudSyncedUtc'] = $null
                    Save-JsonAtomic -Path (Resolve-SafeProfilePath -Config $cfg -ProfileId $profId) -Data $pHt
                } catch {}
            }
        }
    }

    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok      = $res.Ok
            deleted = $res.Deleted
            all     = [bool]$All
            slug    = $Slug
            reason  = $res.Reason
        })
    }
    else {
        if ($res.Ok) {
            Write-Host "[OK] Deleted $($res.Deleted) profile(s) from Cloudflare Cloud Vault." -ForegroundColor Green
        } else {
            Write-Host "[WARN] Cloud Vault delete failed: $($res.Reason)" -ForegroundColor Yellow
        }
    }
    if (-not $res.Ok) { exit 1 }
    exit 0
}

# ==============================================================================
# MODE: -ScanPortable
# ==============================================================================
if ($PSCmdlet.ParameterSetName -eq 'ScanPortable') {
    $found = @(Find-ImportablePortableTunes -Config $cfg)
    if ($Json) {
        Write-ResultOutput -AsJson -Payload ([ordered]@{
            ok    = $true
            count = $found.Count
            tunes = $found
        })
        exit 0
    }
    if ($found.Count -eq 0) {
        Write-Host "No importable portable Undervolty folders found." -ForegroundColor Yellow
        exit 0
    }
    Write-Host "Found $($found.Count) importable portable Undervolty folder(s):" -ForegroundColor Cyan
    foreach ($f in $found) {
        Write-Host ("  {0}  |  {1} ({2}, Avg CO {3})" -f $f.FolderPath, $f.CpuName, $f.TuningProfile, $f.AvgCo) -ForegroundColor White
    }
    exit 0
}

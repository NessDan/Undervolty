#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-RepoRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
}

function Get-InstallManifest {
    param([string]$RepoRoot = '')
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = Get-RepoRoot
    }
    $manifestPath = Join-Path $RepoRoot 'install_manifest.json'
    if (-not (Test-Path -Path $manifestPath)) {
        return $null
    }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($manifestPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $raw = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            return ($raw | ConvertFrom-Json)
        }
    } catch {}
    return $null
}

function Get-DataRoot {
    param([string]$RepoRoot = '')
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = Get-RepoRoot
    }
    $envOverride = [string]$env:UNDERVOLTY_DATA_ROOT
    if (-not [string]::IsNullOrWhiteSpace($envOverride)) {
        return $envOverride.TrimEnd('\', '/')
    }
    $manifest = Get-InstallManifest -RepoRoot $RepoRoot
    if ($null -ne $manifest) {
        $dataDir = ([string](Get-Prop $manifest 'dataDir' '')).Trim()
        if (-not [string]::IsNullOrWhiteSpace($dataDir)) {
            if (-not [System.IO.Path]::IsPathRooted($dataDir)) {
                $dataDir = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $dataDir))
            }
            return $dataDir.TrimEnd('\', '/')
        }
    }
    return $RepoRoot.TrimEnd('\', '/')
}

function Get-Prop {
    param(
        $Obj,
        [Parameter(Mandatory)][string]$Name,
        $Default = $null
    )
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name) -and $null -ne $Obj[$Name]) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    return $Default
}

function Get-OwnerUserProfileFromPath {
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if ($Path -match '^([a-zA-Z]:\\Users\\[^\\\/]+)') {
        $cand = $Matches[1]
        if (Test-Path -Path $cand -ErrorAction SilentlyContinue) { return $cand }
    }
    return ''
}

function Find-CoreCyclerFallbackToolDir {
    param(
        [Parameter(Mandatory)][string[]]$RelativeSubDirs,
        [Parameter(Mandatory)][string]$ExpectedExeName,
        [string]$DataRoot = '',
        [string]$RepoRoot = ''
    )
    $profileRoots = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @(
        (Get-OwnerUserProfileFromPath -Path $DataRoot),
        (Get-OwnerUserProfileFromPath -Path $RepoRoot),
        [string]$env:USERPROFILE
    )) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -Path $p -ErrorAction SilentlyContinue)) {
            $norm = $p.TrimEnd('\', '/')
            if ($profileRoots -notcontains $norm) {
                $profileRoots.Add($norm)
            }
        }
    }

    $vendorLeaf = if ($ExpectedExeName -ieq 'prime95.exe') { 'prime95' } elseif ($ExpectedExeName -ieq 'y-cruncher.exe') { 'y-cruncher' } else { '' }

    foreach ($profRoot in $profileRoots) {
        try {
            $downloadsDir = Join-Path $profRoot 'Downloads'
            if (Test-Path -Path $downloadsDir -ErrorAction SilentlyContinue) {
                $ccDirs = @(Get-ChildItem -Path $downloadsDir -Directory -Filter 'CoreCycler*' -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending)
                foreach ($cc in $ccDirs) {
                    foreach ($sub in $RelativeSubDirs) {
                        $candidate = Join-Path $cc.FullName $sub
                        if (Test-Path (Join-Path $candidate $ExpectedExeName) -ErrorAction SilentlyContinue) {
                            return $candidate
                        }
                    }
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($vendorLeaf)) {
                foreach ($relRepo in @('Documents\Code\undervolt-finder\vendor', 'Documents\Code\Undervolty\vendor')) {
                    $candVendor = Join-Path $profRoot (Join-Path $relRepo $vendorLeaf)
                    if (Test-Path (Join-Path $candVendor $ExpectedExeName) -ErrorAction SilentlyContinue) {
                        return $candVendor
                    }
                }
            }
        }
        catch {
            # Best-effort scan; never fail config loading
        }
    }
    return $null
}

function Get-UndervoltConfig {
    param(
        [string]$ConfigPath = '',
        [ValidateSet('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')]
        [string]$ProfileName = 'Standard',
        [string]$RuntimeRootOverride = '',
        [string]$RepoRootOverride = ''
    )
    $root = if (-not [string]::IsNullOrWhiteSpace($RepoRootOverride)) {
        $RepoRootOverride.TrimEnd('\', '/')
    } else {
        Get-RepoRoot
    }

    if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        $repoCfg = Join-Path $root 'config\config.json'
        $ConfigPath = if (Test-Path -Path $repoCfg) { $repoCfg } else { Join-Path (Get-RepoRoot) 'config\config.json' }
    }
    if (-not (Test-Path $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }
    $raw = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $prof = Get-Prop $raw.profiles $ProfileName
    if ($null -eq $prof) {
        throw "Profile '$ProfileName' not found in $ConfigPath"
    }

    $dataRoot = if (-not [string]::IsNullOrWhiteSpace($RuntimeRootOverride)) {
        $RuntimeRootOverride.TrimEnd('\', '/')
    } else {
        Get-DataRoot -RepoRoot $root
    }
    $isInstalledMode = Test-Path -Path (Join-Path $root 'install_manifest.json')
    $repoVendorDir = Join-Path $root 'vendor'
    $repoHasVendorTools = (Test-Path -Path (Join-Path $repoVendorDir 'y-cruncher')) -or
                          (Test-Path -Path (Join-Path $repoVendorDir 'prime95'))
    $useDataVendor = ($isInstalledMode -and (-not $repoHasVendorTools))
    $vendorRoot = if ($useDataVendor) {
        Join-Path $dataRoot 'vendor'
    } else {
        $repoVendorDir
    }

    $resolveTool = {
        param([string]$relOrAbs)
        if ([string]::IsNullOrWhiteSpace($relOrAbs)) { return $null }
        if ([System.IO.Path]::IsPathRooted($relOrAbs)) { return $relOrAbs }
        return (Join-Path $root $relOrAbs)
    }

    $resolveVendorTool = {
        param([string]$relOrAbs, [string]$expectedExe)
        if ([string]::IsNullOrWhiteSpace($relOrAbs)) { return $null }
        if ([System.IO.Path]::IsPathRooted($relOrAbs)) { return $relOrAbs }
        $inData = Join-Path $dataRoot $relOrAbs
        $inRepo = Join-Path $root $relOrAbs
        if ($useDataVendor) {
            if (Test-Path (Join-Path $inData $expectedExe)) { return $inData }
            if (Test-Path (Join-Path $inRepo $expectedExe)) { return $inRepo }
            return $inData
        }
        if (Test-Path (Join-Path $inRepo $expectedExe)) { return $inRepo }
        if (Test-Path (Join-Path $inData $expectedExe)) { return $inData }
        return $inRepo
    }

    $smuCtl = & $resolveTool ([string](Get-Prop $raw.tools 'smuCtlPath' 'bin\SmuCtl\SmuCtl.exe'))

    # Resolve y-cruncher: VendorDir -> alternate root -> configured fallback -> dynamic Downloads\CoreCycler* scan
    $ycDir = & $resolveVendorTool ([string](Get-Prop $raw.tools 'yCruncherDir' 'vendor\y-cruncher')) 'y-cruncher.exe'
    if (-not (Test-Path (Join-Path $ycDir 'y-cruncher.exe'))) {
        $fbYc = [string](Get-Prop $raw.tools 'fallbackYCruncherDir' '')
        if (-not [string]::IsNullOrWhiteSpace($fbYc) -and (Test-Path (Join-Path $fbYc 'y-cruncher.exe'))) {
            $ycDir = $fbYc
        }
        else {
            $autoYc = Find-CoreCyclerFallbackToolDir -RelativeSubDirs @('test_programs\y-cruncher', 'y-cruncher') -ExpectedExeName 'y-cruncher.exe' -DataRoot $dataRoot -RepoRoot $root
            if ($autoYc) { $ycDir = $autoYc }
        }
    }

    # Resolve Prime95: VendorDir -> alternate root -> configured fallback -> dynamic Downloads\CoreCycler* scan
    $p95Dir = & $resolveVendorTool ([string](Get-Prop $raw.tools 'prime95Dir' 'vendor\prime95')) 'prime95.exe'
    if (-not (Test-Path (Join-Path $p95Dir 'prime95.exe'))) {
        $fbP95 = [string](Get-Prop $raw.tools 'fallbackPrime95Dir' '')
        if (-not [string]::IsNullOrWhiteSpace($fbP95) -and (Test-Path (Join-Path $fbP95 'prime95.exe'))) {
            $p95Dir = $fbP95
        }
        else {
            $autoP95 = Find-CoreCyclerFallbackToolDir -RelativeSubDirs @('test_programs\p95', 'test_programs\prime95', 'p95', 'prime95') -ExpectedExeName 'prime95.exe' -DataRoot $dataRoot -RepoRoot $root
            if ($autoP95) { $p95Dir = $autoP95 }
        }
    }

    $sevenZipExe = Join-Path $vendorRoot '7zip\7zr.exe'

    $cinebenchExe = [string](Get-Prop $raw.tools 'cinebenchExe' '')
    if ([string]::IsNullOrWhiteSpace($cinebenchExe) -or (-not (Test-Path -Path $cinebenchExe -ErrorAction SilentlyContinue))) {
        $cbCandidates = [System.Collections.Generic.List[string]]::new()
        foreach ($stdCb in @(
            'C:\Program Files (x86)\Cinebench\Cinebench.exe',
            'C:\Program Files\Cinebench\Cinebench.exe',
            (Join-Path $vendorRoot 'Cinebench\Cinebench.exe')
        )) {
            $cbCandidates.Add($stdCb)
        }
        $ownerProf = Get-OwnerUserProfileFromPath -Path $dataRoot
        if ([string]::IsNullOrWhiteSpace($ownerProf)) { $ownerProf = [string]$env:USERPROFILE }
        if (-not [string]::IsNullOrWhiteSpace($ownerProf)) {
            $ownerDl = Join-Path $ownerProf 'Downloads'
            if (Test-Path -Path $ownerDl -ErrorAction SilentlyContinue) {
                try {
                    $cbDirs = @(Get-ChildItem -Path $ownerDl -Directory -Filter 'Cinebench*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
                    foreach ($cbd in $cbDirs) {
                        $cbCandidates.Add((Join-Path $cbd.FullName 'Cinebench.exe'))
                    }
                } catch {}
            }
        }
        foreach ($candCb in $cbCandidates) {
            if (-not [string]::IsNullOrWhiteSpace($candCb) -and (Test-Path -Path $candCb -ErrorAction SilentlyContinue)) {
                $cinebenchExe = $candCb
                break
            }
        }
    }

    $effectiveSafetyBufferCo = [int](Get-Prop $prof 'safetyBufferCo' ([int](Get-Prop $raw.safety 'safetyBufferCo' 1)))
    if ($null -ne $raw.safety) {
        if ($null -eq $raw.safety.PSObject.Properties['c0WarmHandoffEnabled']) {
            $raw.safety | Add-Member -NotePropertyName 'c0WarmHandoffEnabled' -NotePropertyValue $true -Force
        }
        if ($null -eq $raw.safety.PSObject.Properties['allowFmaxClampWithPboBoost']) {
            $raw.safety | Add-Member -NotePropertyName 'allowFmaxClampWithPboBoost' -NotePropertyValue $false -Force
        }
    }
    $includeCinebench = [bool](Get-Prop $prof 'includeCinebench' $false)
    $telemetryCfg = Get-Prop $raw 'telemetry' $null
    if ($null -eq $telemetryCfg) {
        $telemetryCfg = [PSCustomObject]@{
            enabledByDefault = $false
            endpointUrl      = 'https://undervolty-api.undervolty.workers.dev/api/v1/telemetry'
            statsUrl         = 'https://undervolty-api.undervolty.workers.dev/api/v1/stats'
            publicStatsUrl   = 'https://undervolty-api.undervolty.workers.dev/stats'
            vaultBaseUrl     = 'https://undervolty-api.undervolty.workers.dev/api/v1/vault'
            timeoutSec       = 10
        }
    }

    $curveShaperCfg = Get-Prop $raw 'curveShaper' $null
    if ($null -eq $curveShaperCfg) {
        $curveShaperCfg = [PSCustomObject]@{
            enabled             = $true
            stepSize            = 3
            maxNegativeMedFreq  = -15
            maxNegativeHighFreq = -15
            maxNegativeMaxFreq  = -12
            safetyBackoff       = 3
        }
    }

    return [PSCustomObject]@{
        RepoRoot                = $root
        DataRoot                = $dataRoot
        IsInstalledMode         = $isInstalledMode
        ConfigPath              = $ConfigPath
        ProfileName             = $ProfileName
        EffectiveSafetyBufferCo = $effectiveSafetyBufferCo
        IncludeCinebench        = $includeCinebench
        Raw                     = $raw
        Safety                  = $raw.safety
        PboSweep                = $raw.pboSweep
        CurveShaper             = $curveShaperCfg
        Telemetry               = $telemetryCfg
        Profile                 = $prof
        Paths                   = [PSCustomObject]@{
            SmuCtlExe                = $smuCtl
            VendorDir                = $vendorRoot
            YCruncherDir             = $ycDir
            YCruncherExe             = Join-Path $ycDir 'y-cruncher.exe'
            YCruncherBin             = Join-Path $ycDir 'Binaries'
            Prime95Dir               = $p95Dir
            Prime95Exe               = Join-Path $p95Dir 'prime95.exe'
            SevenZipExe              = $sevenZipExe
            CinebenchExe             = $cinebenchExe
            StateDir                 = Join-Path $dataRoot 'state'
            StateFile                = Join-Path $dataRoot 'state\state.json'
            TelemetryConsentFile     = Join-Path $dataRoot 'state\telemetry_consent.json'
            ProfilesDir              = Join-Path $dataRoot 'profiles'
            LogsDir                  = Join-Path $dataRoot 'logs'
            EventsLog                = Join-Path $dataRoot 'logs\events.jsonl'
            TelemetryCsv             = Join-Path $dataRoot 'logs\telemetry.csv'
            TelemetryLastPayloadFile = Join-Path $dataRoot 'logs\telemetry_last_payload.json'
            WorkDir                  = Join-Path $dataRoot 'work'
            ReportsDir               = Join-Path $dataRoot 'reports'
        }
    }
}

function Initialize-WorkingDirectories {
    param([Parameter(Mandatory)]$Config)
    foreach ($dir in @($Config.Paths.StateDir, $Config.Paths.ProfilesDir, $Config.Paths.LogsDir, $Config.Paths.WorkDir, $Config.Paths.ReportsDir)) {
        if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path $dir))) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
    }
}

function ConvertFrom-UtcTimestamp {
    param(
        $Value,
        [DateTime]$Default = [DateTime]::MinValue
    )
    if ($null -eq $Value) { return $Default }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
        }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    $s = ([string]$Value).Replace([string][char]0, '').Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $Default }
    try {
        $dto = [DateTimeOffset]::MinValue
        $utcStyles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([DateTimeOffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $utcStyles, [ref]$dto)) {
            return $dto.UtcDateTime
        }
        $dt = [DateTime]::MinValue
        if ([DateTime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $utcStyles, [ref]$dt)) {
            return $dt.ToUniversalTime()
        }
    } catch {}
    return $Default
}

function Initialize-NativeFileOps {
    if ('Undervolty.NativeFileOps' -as [type]) { return $true }
    try {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
namespace Undervolty {
    public static class NativeFileOps {
        public const uint MOVEFILE_REPLACE_EXISTING = 0x00000001;
        public const uint MOVEFILE_WRITE_THROUGH    = 0x00000008;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool MoveFileExW(string lpExistingFileName, string lpNewFileName, uint dwFlags);

        public static void MoveReplaceWriteThrough(string sourcePath, string destPath) {
            if (!MoveFileExW(sourcePath, destPath, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
                int err = Marshal.GetLastWin32Error();
                throw new Win32Exception(err, "MoveFileExW(MOVEFILE_REPLACE_EXISTING|MOVEFILE_WRITE_THROUGH) failed with Win32 error " + err);
            }
        }
    }
}
"@ -ErrorAction Stop
        return $true
    }
    catch {
        return $false
    }
}

function Save-JsonAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Data
    )
    $parent = Split-Path -Path $Path -Parent
    if (-not (Test-Path $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    if (Test-Path -Path $Path) {
        $existingAttrs = [System.IO.File]::GetAttributes($Path)
        if (($existingAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to overwrite NTFS reparse point/symlink: $Path"
        }
    }
    $rand = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $tmp = "$Path.tmp.$PID.$rand"
    $json = ConvertTo-Json -InputObject $Data -Depth 14
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $bytes = $utf8NoBom.GetBytes($json)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true) # Flush OS file data buffers to disk before atomic rename
    }
    finally {
        $fs.Dispose()
    }
    $useWriteThrough = Initialize-NativeFileOps
    # Retry atomic write-through NTFS overwrite (MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)
    # so directory metadata is durable on disk before SMU mutations while surviving transient reader handles
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            if ($useWriteThrough) {
                [Undervolty.NativeFileOps]::MoveReplaceWriteThrough($tmp, $Path)
            }
            else {
                [System.IO.File]::Move($tmp, $Path, $true)
            }
            break
        }
        catch {
            if ($attempt -eq 5) {
                Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
                throw
            }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Write-RunEvent {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$EventType,
        [string]$Phase = '',
        [string]$Message = '',
        $Data = $null,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')]
        [string]$Level = 'INFO'
    )
    $entry = [ordered]@{
        timestampUtc = [DateTime]::UtcNow.ToString('O')
        level        = $Level
        phase        = $Phase
        eventType    = $EventType
        message      = $Message
        data         = $Data
    }
    $line = ($entry | ConvertTo-Json -Depth 10 -Compress)
    $logPath = $Config.Paths.EventsLog
    $parent = Split-Path -Path $logPath -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    if (Test-Path -Path $logPath) {
        $logAttrs = [System.IO.File]::GetAttributes($logPath)
        if (($logAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to append through NTFS reparse point/symlink: $logPath"
        }
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $fs = [System.IO.FileStream]::new($logPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    try {
        $bytes = $utf8NoBom.GetBytes($line + "`n")
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    }
    finally {
        $fs.Dispose()
    }

    $color = switch ($Level) {
        'SUCCESS' { 'Green' }
        'WARN'    { 'Yellow' }
        'ERROR'   { 'Red' }
        default   { 'Cyan' }
    }
    $ts = [DateTime]::Now.ToString('HH:mm:ss')
    $phaseTag = if ($Phase) { "[$Phase] " } else { '' }
    Write-Host "[$ts][$Level] $phaseTag$Message" -ForegroundColor $color
}

function Write-TelemetryRow {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$Phase,
        [string]$TestName,
        [string]$TargetCore,
        [string]$CoMapStr,
        [double]$TctlC,
        [double]$ReportedMhz,
        [double]$EffectiveMhz,
        [double]$StretchRatio,
        [double]$VcoreV
    )
    $csvPath = $Config.Paths.TelemetryCsv
    $parent = Split-Path -Path $csvPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parent) -and (-not (Test-Path -Path $parent))) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    if (Test-Path -Path $csvPath) {
        $csvAttrs = [System.IO.File]::GetAttributes($csvPath)
        if (($csvAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to append through NTFS reparse point/symlink: $csvPath"
        }
    }
    $row = [string]::Format(
        [System.Globalization.CultureInfo]::InvariantCulture,
        '{0},{1},{2},{3},"{4}",{5:F2},{6:F1},{7:F1},{8:F4},{9:F4}',
        ([DateTime]::UtcNow.ToString('O')), $Phase, $TestName, $TargetCore, $CoMapStr,
        $TctlC, $ReportedMhz, $EffectiveMhz, $StretchRatio, $VcoreV
    )
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $fs = [System.IO.FileStream]::new($csvPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
    try {
        if ($fs.Length -eq 0) {
            $payload = "TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV`n$row`n"
            $bytes = $utf8NoBom.GetBytes($payload)
            $fs.Write($bytes, 0, $bytes.Length)
        }
        else {
            [void]$fs.Seek(-1, [System.IO.SeekOrigin]::End)
            $lastByte = $fs.ReadByte()
            [void]$fs.Seek(0, [System.IO.SeekOrigin]::End)
            $prefix = if ($lastByte -ne 10) { "`n" } else { '' }
            $bytes = $utf8NoBom.GetBytes("$prefix$row`n")
            $fs.Write($bytes, 0, $bytes.Length)
        }
        $fs.Flush($true)
    }
    finally {
        $fs.Dispose()
    }
}

function Test-IsStoreMsixPwshPath {
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    return ($Path -imatch '\\WindowsApps\\')
}

function Test-ValidPwshExecutablePath {
    param([string]$CandidatePath = '')
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) { return $false }
    try {
        if (-not (Test-Path -LiteralPath $CandidatePath -PathType Leaf -ErrorAction SilentlyContinue)) { return $false }
        $fi = Get-Item -LiteralPath $CandidatePath -ErrorAction SilentlyContinue
        if ($null -eq $fi -or $fi.Length -le 0) { return $false }
        return $true
    }
    catch {
        return $false
    }
}

function Resolve-PwshExecutable {
    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $candidates.Add((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'))
        $candidates.Add((Join-Path $env:ProgramFiles 'PowerShell\7-preview\pwsh.exe'))
    }
    $candidates.Add('C:\Program Files\PowerShell\7\pwsh.exe')
    $candidates.Add('C:\Program Files\PowerShell\7-preview\pwsh.exe')
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\PowerShell\7\pwsh.exe'))
    }

    try {
        $regRoot = 'HKLM:\SOFTWARE\Microsoft\PowerShellCore\InstalledVersions'
        if (Test-Path -LiteralPath $regRoot) {
            foreach ($sk in @(Get-ChildItem -LiteralPath $regRoot -ErrorAction SilentlyContinue)) {
                try {
                    $props = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction SilentlyContinue
                    if ($null -ne $props -and $null -ne $props.PSObject.Properties['ApplicationBase']) {
                        $appBase = [string]$props.ApplicationBase
                        if (-not [string]::IsNullOrWhiteSpace($appBase)) {
                            $candidates.Add((Join-Path $appBase 'pwsh.exe'))
                        }
                    }
                } catch {}
            }
        }
    } catch {}

    foreach ($c in $candidates) {
        if ((-not (Test-IsStoreMsixPwshPath -Path $c)) -and (Test-ValidPwshExecutablePath -CandidatePath $c)) {
            return $c
        }
    }
    $cmd = Get-Command -Name 'pwsh' -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
        if (Test-ValidPwshExecutablePath -CandidatePath $cmd.Source) {
            return $cmd.Source
        }
    }
    return 'pwsh.exe'
}

function Install-Win32PowerShell7IfNeeded {
    param([switch]$DryRun)

    $cur = Resolve-PwshExecutable
    if (-not [string]::IsNullOrWhiteSpace($cur) -and
        (-not (Test-IsStoreMsixPwshPath -Path $cur)) -and
        ($cur -ine 'pwsh.exe') -and
        (Test-Path -Path $cur -ErrorAction SilentlyContinue)) {
        return $cur
    }

    if ($DryRun) {
        return ''
    }

    # Primary: Direct official Microsoft-signed Win32 MSI from GitHub Releases.
    # Avoids winget's Store-MSIX "already installed" no-op when Microsoft Store PowerShell is present.
    $msiUrl = ''
    try {
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest' `
            -Headers @{ 'User-Agent' = 'Undervolty-Setup'; 'Accept' = 'application/vnd.github+json' } `
            -TimeoutSec 20 -ErrorAction Stop
        if ($null -ne $rel -and $null -ne $rel.assets) {
            $msiAsset = @($rel.assets | Where-Object { $_.name -match '^PowerShell-7\.\d+\.\d+-win-x64\.msi$' } | Select-Object -First 1)
            if ($msiAsset.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$msiAsset[0].browser_download_url)) {
                $msiUrl = [string]$msiAsset[0].browser_download_url
            }
        }
    } catch {}

    if ([string]::IsNullOrWhiteSpace($msiUrl)) {
        # Redirect fallback if GitHub API is rate-limited
        try {
            $req = [System.Net.HttpWebRequest]::Create('https://github.com/PowerShell/PowerShell/releases/latest')
            $req.AllowAutoRedirect = $false
            $req.Timeout = 15000
            $req.UserAgent = 'Undervolty-Setup'
            $resp = $req.GetResponse()
            try {
                $loc = [string]$resp.Headers['Location']
                if ($loc -match '/tag/v?(7\.\d+\.\d+)') {
                    $ver = $Matches[1]
                    $msiUrl = "https://github.com/PowerShell/PowerShell/releases/download/v$ver/PowerShell-$ver-win-x64.msi"
                }
            } finally { $resp.Dispose() }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($msiUrl)) {
        $msiUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.5.0/PowerShell-7.5.0-win-x64.msi'
    }

    $tempMsi = Join-Path ([System.IO.Path]::GetTempPath()) "PowerShell-win-x64-$PID.msi"
    try {
        Remove-Item -Path $tempMsi -Force -ErrorAction SilentlyContinue
        $dlOk = $false
        try {
            Invoke-WebRequest -Uri $msiUrl -OutFile $tempMsi -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
            if ((Test-Path -Path $tempMsi) -and (Get-Item -Path $tempMsi).Length -gt 50000000) {
                $dlOk = $true
            }
        } catch {
            $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
            if (Test-Path -Path $curlExe) {
                & $curlExe -fsSL --max-time 120 -o $tempMsi $msiUrl 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0 -and (Test-Path -Path $tempMsi) -and (Get-Item -Path $tempMsi).Length -gt 50000000) {
                    $dlOk = $true
                }
            }
        }

        if ($dlOk) {
            $sig = Get-AuthenticodeSignature -FilePath $tempMsi -ErrorAction SilentlyContinue
            if ($null -ne $sig -and $sig.Status -eq 'Valid') {
                $mProc = Start-Process -FilePath 'msiexec.exe' `
                    -ArgumentList @('/i', "`"$tempMsi`"", '/qn', '/norestart', 'ADD_EXPLORER_CONTEXT_MENU_OPENPOWERSHELL=0', 'ENABLE_PSREMOTING=0', 'REGISTER_MANIFEST=1') `
                    -Wait -PassThru -ErrorAction Stop
                if ($mProc.ExitCode -eq 0 -or $mProc.ExitCode -eq 3010) {
                    $resolved = Resolve-PwshExecutable
                    if (-not [string]::IsNullOrWhiteSpace($resolved) -and
                        (-not (Test-IsStoreMsixPwshPath -Path $resolved)) -and
                        ($resolved -ine 'pwsh.exe') -and
                        (Test-Path -Path $resolved -ErrorAction SilentlyContinue)) {
                        return $resolved
                    }
                }
            }
        }
    }
    catch {}
    finally {
        Remove-Item -Path $tempMsi -Force -ErrorAction SilentlyContinue
    }

    # Secondary fallback: winget --force
    try {
        $wingetCmd = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
        if ($null -ne $wingetCmd) {
            & winget install --id Microsoft.PowerShell --source winget -e --force --accept-source-agreements --accept-package-agreements | Out-Null
        }
    } catch {}

    return (Resolve-PwshExecutable)
}

function Get-LocalLanIPv4 {
    try {
        $configs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_.IPv4DefaultGateway -and $null -ne $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' })
        foreach ($c in $configs) {
            foreach ($ipObj in @($c.IPv4Address)) {
                $ip = [string](Get-Prop $ipObj 'IPAddress' '')
                if ($ip -and $ip -notmatch '^(127\.|169\.254\.)') {
                    return $ip
                }
            }
        }
    } catch {}

    # Pure routing-table UDP lookup fallback (sends zero packets)
    try {
        $sock = [System.Net.Sockets.Socket]::new(
            [System.Net.Sockets.AddressFamily]::InterNetwork,
            [System.Net.Sockets.SocketType]::Dgram,
            [System.Net.Sockets.ProtocolType]::Udp
        )
        try {
            $sock.Connect('1.1.1.1', 53)
            $ep = [System.Net.IPEndPoint]$sock.LocalEndPoint
            $ip = $ep.Address.ToString()
            if ($ip -and $ip -notmatch '^(127\.|169\.254\.|0\.)') {
                return $ip
            }
        }
        finally {
            $sock.Dispose()
        }
    } catch {}

    return ''
}

function Test-LocalTcpPortOpen {
    param(
        [int]$Port = 8484,
        [int]$TimeoutMs = 250
    )
    $tcp = [System.Net.Sockets.TcpClient]::new()
    try {
        $ar = $tcp.BeginConnect('127.0.0.1', $Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $tcp.EndConnect($ar)
            return $true
        }
        return $false
    }
    catch {
        return $false
    }
    finally {
        $tcp.Dispose()
    }
}

function Clear-OrphanedTempFiles {
    param(
        [Parameter(Mandatory)][string]$StateDir,
        [int]$MinAgeSeconds = 15
    )
    if ([string]::IsNullOrWhiteSpace($StateDir) -or (-not (Test-Path -Path $StateDir))) { return 0 }
    $removed = 0
    try {
        $cutoffUtc = [DateTime]::UtcNow.AddSeconds(-[Math]::Max(0, $MinAgeSeconds))
        $tmpFiles = @(Get-ChildItem -Path $StateDir -Filter '*.tmp.*' -File -ErrorAction SilentlyContinue)
        foreach ($tf in $tmpFiles) {
            try {
                $shouldDelete = ($tf.LastWriteTimeUtc -le $cutoffUtc)
                if (-not $shouldDelete -and $tf.Name -match '\.tmp\.(\d+)\.') {
                    $ownerPid = [int]$Matches[1]
                    if ($ownerPid -gt 0 -and $ownerPid -ne $PID) {
                        $p = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
                        if ($null -eq $p) { $shouldDelete = $true }
                    }
                }
                if ($shouldDelete) {
                    Remove-Item -Path $tf.FullName -Force -ErrorAction Stop
                    $removed++
                }
            } catch {}
        }
    } catch {}
    return $removed
}

$script:LiveNominalMaxClockMhzCache = 0

function Get-LiveEffectiveBclkMhz {
    param(
        [Nullable[double]]$MockRegMhz = $null,
        [Nullable[double]]$MockMaxClockMhz = $null
    )
    $regMhz = 0.0
    $maxClockMhz = 0.0

    if ($null -ne $MockRegMhz -or $null -ne $MockMaxClockMhz) {
        if ($null -ne $MockRegMhz) { $regMhz = [double]$MockRegMhz }
        if ($null -ne $MockMaxClockMhz) { $maxClockMhz = [double]$MockMaxClockMhz }
    }
    else {
        try {
            $cpuReg = Get-ItemProperty -Path 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -Name '~MHz' -ErrorAction SilentlyContinue
            if ($null -ne $cpuReg) {
                $rawM = Get-Prop $cpuReg '~MHz' 0
                if ($null -ne $rawM) { $regMhz = [double]$rawM }
            }
        } catch {}

        if ($script:LiveNominalMaxClockMhzCache -gt 0) {
            $maxClockMhz = [double]$script:LiveNominalMaxClockMhzCache
        }
        else {
            try {
                $wmiCpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($null -ne $wmiCpu) {
                    $mc = [int](Get-Prop $wmiCpu 'MaxClockSpeed' 0)
                    if ($mc -gt 0) {
                        $script:LiveNominalMaxClockMhzCache = $mc
                        $maxClockMhz = [double]$mc
                    }
                }
            } catch {}
        }
    }

    if ($regMhz -le 0.0 -or $maxClockMhz -le 0.0) {
        return 100.0
    }
    $ratioBclk = [Math]::Round(100.0 * ($regMhz / $maxClockMhz), 3)
    if ($ratioBclk -lt 95.0 -or $ratioBclk -gt 120.0) {
        return 100.0
    }
    if ([Math]::Abs($ratioBclk - 100.0) -lt 0.25) {
        return 100.0
    }
    return $ratioBclk
}

function Set-ActiveRunHeartbeat {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ProfileName = '',
        [string]$Stage = 'Running'
    )
    try {
        $hbPath = Join-Path $Config.Paths.StateDir 'active_run.json'
        $sessId = try { [System.Diagnostics.Process]::GetCurrentProcess().SessionId } catch { -1 }
        $who = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { '' }
        $data = [ordered]@{
            pid         = $PID
            sessionId   = $sessId
            principal   = $who
            profileName = $ProfileName
            stage       = $Stage
            updatedUtc  = [DateTime]::UtcNow.ToString('O')
        }
        Save-JsonAtomic -Path $hbPath -Data $data
    } catch {}
}

function Clear-ActiveRunHeartbeat {
    param([Parameter(Mandatory)]$Config)
    try {
        $hbPath = Join-Path $Config.Paths.StateDir 'active_run.json'
        if (Test-Path -Path $hbPath) {
            Remove-Item -Path $hbPath -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

function Get-LiveOrchestratorWmiProcesses {
    param(
        [Parameter(Mandatory)]$Config,
        [object[]]$CandidateProcesses = $null
    )
    $procs = @(if ($null -ne $CandidateProcesses) {
        $CandidateProcesses | Where-Object {
            $cmd = [string](Get-Prop $_ 'CommandLine' '')
            $cmd -like '*Start-OverclockFinder.ps1*' -and ([int](Get-Prop $_ 'ProcessId' 0) -ne $PID)
        }
    } else {
        try {
            Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object {
                    $cmd = [string](Get-Prop $_ 'CommandLine' '')
                    $cmd -like '*Start-OverclockFinder.ps1*' -and ([int]$_.ProcessId -ne $PID)
                }
        } catch {}
    })
    if ($procs.Count -eq 0) { return @() }

    # Exclude isolated test/override runs whose -RuntimeRootOverride targets a different DataRoot
    $cfgRootNorm = ''
    try {
        if (-not [string]::IsNullOrWhiteSpace([string]$Config.Paths.StateDir)) {
            $cfgRootNorm = [System.IO.Path]::GetFullPath((Split-Path -Path $Config.Paths.StateDir -Parent)).TrimEnd('\', '/')
        }
    } catch {}
    if (-not [string]::IsNullOrWhiteSpace($cfgRootNorm)) {
        $procs = @($procs | Where-Object {
            $cmd = [string](Get-Prop $_ 'CommandLine' '')
            if ($cmd -imatch '-RuntimeRootOverride(?:\s+|:)(?:"([^"]+)"|''([^'']+)''|(\S+))') {
                $ovRaw = if (-not [string]::IsNullOrWhiteSpace($Matches[1])) { $Matches[1] } elseif (-not [string]::IsNullOrWhiteSpace($Matches[2])) { $Matches[2] } else { $Matches[3] }
                try {
                    $ovNorm = [System.IO.Path]::GetFullPath($ovRaw).TrimEnd('\', '/')
                    return ($ovNorm -ieq $cfgRootNorm)
                } catch {
                    return ($ovRaw.TrimEnd('\', '/') -ieq $cfgRootNorm)
                }
            }
            return $true
        })
        if ($procs.Count -eq 0) { return @() }
    }

    # If active_run.json is absent AND state.json exists with status != 'RUNNING',
    # filter out idle '-NoExit' console windows left open from before the run finished!
    $hbPath = Join-Path $Config.Paths.StateDir 'active_run.json'
    $stPath = $Config.Paths.StateFile
    if ((-not (Test-Path -Path $hbPath)) -and (-not [string]::IsNullOrWhiteSpace($stPath)) -and (Test-Path -Path $stPath)) {
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($stPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $rawSt = try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            if (-not [string]::IsNullOrWhiteSpace($rawSt)) {
                $stObj = $rawSt | ConvertFrom-Json
                $stStatus = [string](Get-Prop $stObj 'status' '')
                if ($stStatus -ne 'RUNNING') {
                    $updVal = Get-Prop $stObj 'updatedUtc' (Get-Prop $stObj 'completedUtc' $null)
                    $updUtc = ConvertFrom-UtcTimestamp -Value $updVal
                    $procs = @($procs | Where-Object {
                        $cd = Get-Prop $_ 'CreationDate' $null
                        if ($null -eq $cd) { return $false }
                        try {
                            $cdUtc = ConvertFrom-UtcTimestamp -Value $cd
                            # Keep only processes launched AFTER the finished state was written (e.g. a brand-new run starting up)
                            return ($updUtc -gt [DateTime]::MinValue -and $cdUtc -gt $updUtc.AddSeconds(2))
                        } catch { return $false }
                    })
                }
            }
        } catch {}
    }
    return $procs
}

$script:CachedOsLastBootUtc = $null

function Get-CachedOsLastBootUtc {
    if ($null -ne $script:CachedOsLastBootUtc) {
        return $script:CachedOsLastBootUtc
    }
    try {
        $osObj = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
        $osBoot = if ($null -ne $osObj) { Get-Prop $osObj 'LastBootUpTime' $null } else { $null }
        if ($null -ne $osBoot) {
            $script:CachedOsLastBootUtc = $osBoot.ToUniversalTime()
        }
    } catch {}
    return $script:CachedOsLastBootUtc
}

function Get-ActiveRunInfo {
    param([Parameter(Mandatory)]$Config)

    # Layer 1: Cross-elevation heartbeat file (Get-Process -Id works even from Medium -> Admin/SYSTEM!)
    $hbPath = Join-Path $Config.Paths.StateDir 'active_run.json'
    if (Test-Path -Path $hbPath) {
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($hbPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $rawHb = try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            if (-not [string]::IsNullOrWhiteSpace($rawHb)) {
                $hb = $rawHb | ConvertFrom-Json
                $hbPid = [int](Get-Prop $hb 'pid' 0)
                $hbUpdUtc = ConvertFrom-UtcTimestamp -Value (Get-Prop $hb 'updatedUtc' $null)
                $staleBeforeBoot = $false
                if ($hbUpdUtc -gt [DateTime]::MinValue) {
                    $osBootUtc = Get-CachedOsLastBootUtc
                    if ($null -ne $osBootUtc -and $hbUpdUtc -lt $osBootUtc) {
                        $staleBeforeBoot = $true
                    }
                }
                if ($hbPid -gt 0 -and (-not $staleBeforeBoot)) {
                    $proc = Get-Process -Id $hbPid -ErrorAction SilentlyContinue
                    if ($null -ne $proc -and $proc.ProcessName -imatch '^pwsh|^powershell') {
                        $pidReused = $false
                        if ($hbUpdUtc -gt [DateTime]::MinValue) {
                            try {
                                if ($proc.StartTime.ToUniversalTime() -gt $hbUpdUtc.AddSeconds(5)) {
                                    $pidReused = $true
                                }
                            } catch {}
                        }
                        if (-not $pidReused) {
                            return [PSCustomObject]@{
                                IsActive    = $true
                                Pids        = @($hbPid)
                                SessionId   = [int](Get-Prop $hb 'sessionId' -1)
                                Principal   = [string](Get-Prop $hb 'principal' '')
                                ProfileName = [string](Get-Prop $hb 'profileName' '')
                                Stage       = [string](Get-Prop $hb 'stage' 'Running')
                                UpdatedUtc  = [string](Get-Prop $hb 'updatedUtc' '')
                                Source      = 'heartbeat'
                            }
                        }
                    }
                }
            }
        } catch {}
    }

    # Layer 2: Win32_Process CommandLine scan (works when same elevation or Admin/SYSTEM, ignoring finished -NoExit windows)
    try {
        $wmiProcs = @(Get-LiveOrchestratorWmiProcesses -Config $Config)
        if ($wmiProcs.Count -gt 0) {
            return [PSCustomObject]@{
                IsActive    = $true
                Pids        = @($wmiProcs | ForEach-Object { [int]$_.ProcessId })
                SessionId   = -1
                Principal   = ''
                ProfileName = ''
                Stage       = ''
                UpdatedUtc  = ''
                Source      = 'wmi'
            }
        }
    } catch {}

    # Layer 3: Fallback for elevated runs started without active_run.json (fresh state.json + active stress tool)
    $stPath = $Config.Paths.StateFile
    if (Test-Path -Path $stPath) {
        try {
            $item = Get-Item -Path $stPath -ErrorAction Stop
            $ageSec = ([DateTime]::Now - $item.LastWriteTime).TotalSeconds
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($stPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $rawSt = try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                try { $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $fs.Dispose() }
            if (-not [string]::IsNullOrWhiteSpace($rawSt)) {
                $stObj = $rawSt | ConvertFrom-Json
                if ([string](Get-Prop $stObj 'status' '') -eq 'RUNNING') {
                    $stressProcs = @(Get-Process -Name 'y-cruncher', 'prime95', 'SmuCtl' -ErrorAction SilentlyContinue)
                    if ($stressProcs.Count -gt 0 -or $ageSec -lt 180) {
                        return [PSCustomObject]@{
                            IsActive    = $true
                            Pids        = @()
                            SessionId   = -1
                            Principal   = ''
                            ProfileName = [string](Get-Prop $stObj 'profileName' '')
                            Stage       = [string](Get-Prop $stObj 'currentPhase' 'Running')
                            UpdatedUtc  = [string](Get-Prop $stObj 'updatedUtc' '')
                            Source      = 'state-fresh'
                        }
                    }
                }
            }
        } catch {}
    }

    return [PSCustomObject]@{
        IsActive    = $false
        Pids        = @()
        SessionId   = -1
        Principal   = ''
        ProfileName = ''
        Stage       = ''
        UpdatedUtc  = ''
        Source      = 'none'
    }
}

function Get-UndervoltProfileRank {
    param([string]$ProfileName = '')
    switch ($ProfileName) {
        'Express'   { return 1 }
        'Quick'     { return 2 }
        'Standard'  { return 2 }
        'Overnight' { return 3 }
        'FullWeek'  { return 4 }
        default     { return 0 }
    }
}

function Test-CanUpgradeStateToProfile {
    param(
        $State,
        [Parameter(Mandatory)][string]$TargetProfile,
        $LiveIdentity = $null
    )
    $fail = {
        param([string]$why, [string]$src = '')
        return [PSCustomObject]@{
            CanUpgrade    = $false
            SourceProfile = $src
            AvgFinalCo    = $null
            Reason        = $why
        }
    }

    if ($null -eq $State) { return (& $fail 'No existing state loaded.') }
    $savedProf = [string](Get-Prop $State 'profileName' '')

    $hwCheck = Test-StateMatchesHardware -State $State -LiveIdentity $LiveIdentity
    if ($hwCheck.IsCpuMismatch) {
        return (& $fail "Hardware mismatch ($($hwCheck.Reason)) — cannot deepen a tune from a different CPU; start a fresh run." $savedProf)
    }

    $srcRank = Get-UndervoltProfileRank -ProfileName $savedProf
    $dstRank = Get-UndervoltProfileRank -ProfileName $TargetProfile
    if ($srcRank -lt 1) { return (& $fail "Saved profile '$savedProf' is not eligible for deepening." $savedProf) }
    if ($dstRank -le $srcRank) { return (& $fail "Target profile '$TargetProfile' (rank $dstRank) is not deeper than '$savedProf' (rank $srcRank)." $savedProf) }

    $st = [string](Get-Prop $State 'status' '')
    $phase = [string](Get-Prop $State 'currentPhase' '')
    $deepPhases = @('Phase4_DeepIsolated', 'Phase5_CombinedValidation', 'Phase6_LongSoak', 'Phase7_FinalBenchmarkAndReport')
    $statusEligible = ($st -eq 'COMPLETED') -or (($st -in @('PAUSED', 'RUNNING')) -and ($deepPhases -contains $phase))
    if (-not $statusEligible) {
        return (& $fail "Saved '$savedProf' run has not completed discovery Phases 0-3 yet (status=$st, phase=$phase)." $savedProf)
    }

    if ($null -eq (Get-Prop $State 'baseline' $null) -or $null -eq (Get-Prop $State 'pboEnvelope' $null)) {
        return (& $fail "Saved '$savedProf' state is missing baseline or PBO envelope data." $savedProf)
    }

    $hw = Get-Prop $State 'hardware' $null
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $State 'cores' $null
    if ($physCores -le 0 -or $null -eq $coresMap) {
        return (& $fail 'Saved state has no physical core map.' $savedProf)
    }

    $coSum = 0.0
    $coCount = 0
    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { return (& $fail "Core $i missing from saved state." $savedProf) }
        $rl = Get-Prop $cs 'roughLimit' $null
        $pk = Get-Prop $cs 'perfKnee' $null
        if ($null -eq $rl -or $null -eq $pk) {
            return (& $fail "Core $i is missing Phase 2/3 roughLimit or perfKnee." $savedProf)
        }
        $fin = Get-Prop $cs 'finalRecommendedCo' (Get-Prop $cs 'combinedLimit' (Get-Prop $cs 'deepIsolatedLimit' $pk))
        if ($null -ne $fin) {
            $coSum += [double]$fin
            $coCount++
        }
    }

    $avgCo = if ($coCount -gt 0) { [Math]::Round($coSum / $coCount, 1) } else { 0.0 }
    return [PSCustomObject]@{
        CanUpgrade    = $true
        SourceProfile = $savedProf
        AvgFinalCo    = $avgCo
        Reason        = "Eligible to deepen $savedProf (avg CO $avgCo) -> $TargetProfile starting at Phase 4."
    }
}

function Disable-ConsoleQuickEdit {
    try {
        if (-not ('Undervolty.NativeConsole' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Undervolty {
    public static class NativeConsole {
        private const int STD_INPUT_HANDLE = -10;
        private const uint ENABLE_QUICK_EDIT_MODE = 0x0040;
        private const uint ENABLE_EXTENDED_FLAGS = 0x0080;

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

        public static bool DisableQuickEdit() {
            IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
            if (hIn == IntPtr.Zero || hIn == new IntPtr(-1)) return false;
            if (!GetConsoleMode(hIn, out uint mode)) return false;
            uint newMode = (mode & ~ENABLE_QUICK_EDIT_MODE) | ENABLE_EXTENDED_FLAGS;
            return SetConsoleMode(hIn, newMode);
        }
    }
}
"@ -ErrorAction Stop
        }
        return [bool][Undervolty.NativeConsole]::DisableQuickEdit()
    }
    catch {
        return $false
    }
}

function Get-Am5RamAndBiosAdvisory {
    param(
        [Nullable[int]]$DimmCount = $null,
        [Nullable[int]]$TotalGb = $null,
        [Nullable[int]]$ConfiguredMts = $null,
        [string]$CpuName = '',
        [string]$MbVendor = '',
        [string]$MbName = ''
    )

    $dimms = if ($null -ne $DimmCount) { [int]$DimmCount } else { 0 }
    $gb = if ($null -ne $TotalGb) { [int]$TotalGb } else { 0 }
    $mts = if ($null -ne $ConfiguredMts) { [int]$ConfiguredMts } else { 0 }

    if ($null -eq $DimmCount -or $null -eq $TotalGb -or $null -eq $ConfiguredMts) {
        try {
            $memRows = @(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction SilentlyContinue)
            if ($memRows.Count -gt 0) {
                if ($null -eq $DimmCount) { $dimms = $memRows.Count }
                $bytesSum = [int64]0
                $maxSpd = 0
                foreach ($m in $memRows) {
                    $bytesSum += [int64](Get-Prop $m 'Capacity' 0)
                    $spd = [int](Get-Prop $m 'ConfiguredClockSpeed' 0)
                    if ($spd -le 0) { $spd = [int](Get-Prop $m 'Speed' 0) }
                    if ($spd -gt $maxSpd) { $maxSpd = $spd }
                }
                if ($null -eq $TotalGb) { $gb = [int][Math]::Round($bytesSum / 1GB, 0) }
                if ($null -eq $ConfiguredMts) { $mts = $maxSpd }
            }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($CpuName)) {
        try {
            $proc = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $proc) { $CpuName = ([string](Get-Prop $proc 'Name' '')).Trim() }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($MbVendor) -and [string]::IsNullOrWhiteSpace($MbName)) {
        try {
            $bb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $bb) {
                $MbVendor = ([string](Get-Prop $bb 'Manufacturer' '')).Trim()
                $MbName   = ([string](Get-Prop $bb 'Product' '')).Trim()
            }
        } catch {}
    }

    $vendor = 'Generic AM5'
    if ($MbVendor -imatch 'ASUS|ASUSTEK' -or $MbName -imatch 'ASUS|\bROG\b|\bTUF\b|STRIX|CROSSHAIR|PROART|\bPRIME\b') { $vendor = 'ASUS' }
    elseif ($MbVendor -imatch 'MSI|MICRO-STAR' -or $MbName -imatch '\bMSI\b|\bMPG\b|\bMAG\b|\bMEG\b|TOMAHAWK|CARBON|MORTAR|GODLIKE') { $vendor = 'MSI' }
    elseif ($MbVendor -imatch 'GIGABYTE' -or $MbName -imatch 'GIGABYTE|AORUS|\bAERO\b|\bEAGLE\b|DS3H') { $vendor = 'Gigabyte' }
    elseif ($MbVendor -imatch 'ASROCK' -or $MbName -imatch 'ASROCK|TAICHI|STEEL LEGEND|PHANTOM GAMING|PRO RS|RIPTIDE|LIVEMIXER|\bNOVA\b') { $vendor = 'ASRock' }

    $expoPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Ai Overclock Tuner (EXPO I / EXPO II) & Memory Frequency' }
        'MSI'      { 'OC -> EXPO / A-XMP & Adjusted DRAM Frequency' }
        'Gigabyte' { 'Tweaker -> Extreme Memory Profile (EXPO/XMP) & System Memory Multiplier' }
        'ASRock'   { 'OC Tweaker -> DRAM Profile Configuration & DRAM Frequency' }
        default    { 'BIOS Memory / DRAM Configuration -> EXPO / XMP & DRAM Frequency' }
    }

    $perStickGb = if ($dimms -gt 0 -and $gb -gt 0) { [int][Math]::Round($gb / [double]$dimms, 0) } else { 0 }
    $isDualRank = ($perStickGb -ge 32)
    $is8000Apu  = ($CpuName -match '8\d{3}[GF]')
    $is7000X3d  = ($CpuName -match '7\d{3}X3D')

    $ramLevel = 'INFO'
    $ramHeadline = 'DDR5 speed not reported by SMBIOS.'
    $ramAdvice = "Enable your daily EXPO/XMP profile in BIOS ($expoPath) before CPU tuning."

    if ($dimms -ge 4) {
        if ($mts -ge 5600) {
            $ramLevel = 'WARN'
            $ramHeadline = "4 DDR5 sticks (${gb} GB @ ${mts} MT/s) -- High AM5 IMC Load"
            $ramAdvice = "AMD's official 4-DIMM spec is DDR5-3600; 6000 MT/s rarely passes heavy IMC stress on 4 sticks. Note: EXPO I and EXPO II both keep full 6000 MT/s -- if Phase 0 RAM Gate fails, keep EXPO enabled and manually lower DRAM Frequency to DDR5-5200 or 5400 ($expoPath)."
        }
        elseif ($mts -gt 0) {
            $ramLevel = 'OK'
            $ramHeadline = "4 DDR5 sticks (${gb} GB @ ${mts} MT/s) -- Sensible 4-DIMM Speed"
            $ramAdvice = "Good 4-stick speed for AM5 IMC stability. Keep Memory Context Restore and Power Down Enable matched in BIOS."
        }
    }
    elseif ($isDualRank -and $dimms -gt 0) {
        if ($mts -gt 0 -and $mts -le 4800) {
            $ramLevel = 'TIP'
            $ramHeadline = "${gb} GB Dual-Rank DDR5 (${dimms}x${perStickGb} GB) running at stock JEDEC ${mts} MT/s"
            $ramAdvice = "Enable EXPO II in BIOS before CPU tuning ($expoPath). Note: EXPO II defaults to full kit speed (e.g. 6000 MT/s); ~25-35% of AM5 CPUs need DRAM Frequency manually stepped down to 5600 or 5400 MT/s for Dual-Rank stability."
        }
        elseif ($mts -ge 6000) {
            $ramLevel = 'WARN'
            $ramHeadline = "${gb} GB Dual-Rank DDR5 (${dimms}x${perStickGb} GB @ ${mts} MT/s) -- Above Official Dual-Rank IMC Spec"
            $ramAdvice = "6000 MT/s on Dual-Rank exceeds AMD's official 5200-5600 Dual-Rank spec (~65-75% of CPUs pass; ~25-35% hit an IMC wall). Note: EXPO II still defaults to 6000 MT/s -- if Phase 0 RAM Gate fails, keep EXPO II enabled and manually drop DRAM Frequency to 5600 or 5400 MT/s (keep VSOC <= 1.25V)."
        }
        elseif ($mts -ge 5000) {
            $ramLevel = 'OK'
            $ramHeadline = "${gb} GB Dual-Rank DDR5 (${dimms}x${perStickGb} GB @ ${mts} MT/s) -- Dual-Rank Stability Sweet Spot"
            $ramAdvice = "Well-tuned Dual-Rank speed for AM5 IMC stability. Keep Memory Context Restore and Power Down Enable matched."
        }
    }
    elseif ($dimms -gt 0) {
        if ($mts -gt 0 -and $mts -le 4800) {
            $ramLevel = 'TIP'
            $ramHeadline = "${gb} GB DDR5 (${dimms}x${perStickGb} GB) running at stock JEDEC ${mts} MT/s (EXPO appears OFF)"
            $ramAdvice = "Enable EXPO / XMP (e.g. DDR5-6000) in BIOS BEFORE CPU undervolting ($expoPath) -- turning EXPO on afterward increases CPU/IMC load and can make your tune unstable."
        }
        elseif ($mts -gt 6200 -and (-not $is8000Apu)) {
            $ramLevel = 'WARN'
            $ramHeadline = "${gb} GB DDR5 (${dimms}x${perStickGb} GB @ ${mts} MT/s) -- Above 1:1 AM5 Sweet Spot"
            $ramAdvice = "Above 6000-6200 MT/s on chiplet AM5 often drops UCLK to 1:2 mode or stresses the IMC. DDR5-6000 (1:1) is recommended if Phase 0 RAM Gate fails."
        }
        elseif ($mts -gt 4800) {
            $ramLevel = 'OK'
            $ramHeadline = "${gb} GB Single-Rank DDR5 (${dimms}x${perStickGb} GB @ ${mts} MT/s) -- Ideal AM5 Sweet Spot"
            $ramAdvice = "Single-Rank DDR5 at ${mts} MT/s is right in the AM5 IMC sweet spot (~95%+ pass rate)."
        }
    }

    $cpuBiosTip = if ($is7000X3d) {
        "7000X3D BIOS Tip ($vendor): Keep CPU Boost Clock Override = Auto (locked on 7000X3D) and BIOS Curve Optimizer = 0 for fresh discovery."
    }
    else {
        "BIOS Tip ($vendor): Keep BIOS Curve Optimizer = 0 for fresh runs (optional +200 MHz Boost Override must be set in BIOS beforehand)."
    }

    return [PSCustomObject]@{
        DimmCount     = $dimms
        TotalGb       = $gb
        PerStickGb    = $perStickGb
        ConfiguredMts = $mts
        IsDualRank    = $isDualRank
        Vendor        = $vendor
        ExpoBiosPath  = $expoPath
        RamLevel      = $ramLevel
        RamHeadline   = $ramHeadline
        RamAdvice     = $ramAdvice
        CpuBiosTip    = $cpuBiosTip
    }
}

function Open-CompletedResultsInBrowser {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [int]$Port = 8484
    )
    try {
        # Never open a browser from Session 0 (NT AUTHORITY\SYSTEM) or non-interactive headless sessions
        if (-not [Environment]::UserInteractive) { return $false }
        if ([System.Diagnostics.Process]::GetCurrentProcess().SessionId -le 0) { return $false }

        $marker = Convert-IsoUtcString (Get-Prop $State 'completedUtc' (Get-Prop $State 'updatedUtc' ''))
        $openedFile = Join-Path $Config.Paths.StateDir 'last_completion_opened.txt'
        if (-not [string]::IsNullOrWhiteSpace($marker) -and (Test-Path -Path $openedFile)) {
            $prev = ([string](Get-Content -Path $openedFile -Raw -ErrorAction SilentlyContinue)).Trim()
            if ($prev -eq $marker) { return $false }
            $prevDt = ConvertFrom-UtcTimestamp -Value $prev
            $curDt = ConvertFrom-UtcTimestamp -Value $marker
            if ($prevDt -gt [DateTime]::MinValue -and $curDt -gt [DateTime]::MinValue -and [Math]::Abs(($curDt - $prevDt).TotalSeconds) -le 1.5) {
                return $false
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($marker)) {
            New-Item -ItemType Directory -Force -Path $Config.Paths.StateDir | Out-Null
            Set-Content -Path $openedFile -Value $marker -Encoding utf8NoBOM
            # Also sync last_logon_shown.txt in canonical ISO-8601 UTC so subsequent Windows logons won't re-open the same finished run
            $updMarker = Convert-IsoUtcString (Get-Prop $State 'updatedUtc' $marker)
            Set-Content -Path (Join-Path $Config.Paths.StateDir 'last_logon_shown.txt') -Value $updMarker -Encoding utf8NoBOM
        }

        $targetUrl = $null
        if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 350) {
            $targetUrl = "http://localhost:$Port/"
        }
        else {
            $dashHtml = Join-Path $Config.Paths.ReportsDir 'dashboard.html'
            if (Test-Path -Path $dashHtml) {
                $targetUrl = $dashHtml
            }
        }
        if ([string]::IsNullOrWhiteSpace($targetUrl)) { return $false }

        Start-Process -FilePath $targetUrl -ErrorAction SilentlyContinue | Out-Null
        return $true
    }
    catch {
        return $false
    }
}

function Convert-IsoUtcString {
    param($Value)
    $dt = ConvertFrom-UtcTimestamp -Value $Value
    if ($dt -gt [DateTime]::MinValue) { return $dt.ToString('O') }
    if ($null -eq $Value) { return '' }
    return ([string]$Value).Trim()
}

function Build-RunHistoryEntry {
    param(
        [Parameter(Mandatory)]$State,
        [string]$ArchivedApplyScript = ''
    )
    if ([string](Get-Prop $State 'status' '') -ne 'COMPLETED') { return $null }
    if ([bool](Get-Prop $State 'simulated' $false)) { return $null }

    $hw = Get-Prop $State 'hardware' $null
    $cpuName = ([string](Get-Prop $hw 'cpuName' 'AMD Ryzen AM5')).Trim()
    $cpuid = ([string](Get-Prop $hw 'cpuid' '')).Trim()
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresObj = Get-Prop $State 'cores' $null
    $buf = [int](Get-Prop $State 'safetyBufferCo' 1)
    $coMax = [int](Get-Prop $hw 'coMax' 5)

    $coNums = [System.Collections.Generic.List[int]]::new()
    $coPairs = [System.Collections.Generic.List[string]]::new()
    $totHard = 0
    $totSoft = 0
    if ($null -ne $coresObj -and $physCores -gt 0) {
        for ($i = 0; $i -lt $physCores; $i++) {
            $cs = Get-Prop $coresObj "$i" $null
            $finRec = Get-Prop $cs 'finalRecommendedCo' $null
            $combLim = Get-Prop $cs 'combinedLimit' $null
            $deepLim = Get-Prop $cs 'deepIsolatedLimit' $null
            $finalCo = if ($null -ne $finRec) { [int]$finRec }
                       elseif ($null -ne $combLim) { [Math]::Min($coMax, [int]$combLim + $buf) }
                       elseif ($null -ne $deepLim) { [Math]::Min($coMax, [int]$deepLim + $buf) }
                       else { $null }
            if ($null -eq $finalCo) { continue }
            $coNums.Add($finalCo)
            $coPairs.Add("${i}:${finalCo}")
            $totHard += [int](Get-Prop $cs 'hardCrashes' 0)
            $totSoft += [int](Get-Prop $cs 'softErrors' 0)
        }
    }
    if ($coNums.Count -eq 0) { return $null }

    $histHard = 0
    $histSoft = 0
    foreach ($ch in @(Get-Prop $State 'crashHistory' @())) {
        if ($null -eq $ch) { continue }
        $chType = [string](Get-Prop $ch 'type' '')
        if ([string]::IsNullOrWhiteSpace($chType)) { continue }
        if ($chType -ieq 'HARD_CRASH') { $histHard++ }
        else { $histSoft++ }
    }
    $totHard = [Math]::Max($totHard, $histHard)
    $totSoft = [Math]::Max($totSoft, $histSoft)

    $avgCo = [Math]::Round((($coNums | Measure-Object -Average).Average), 1)
    $startedIso = Convert-IsoUtcString (Get-Prop $State 'startedUtc' '')
    $completedIso = Convert-IsoUtcString (Get-Prop $State 'completedUtc' (Get-Prop $State 'updatedUtc' ''))
    $profName = [string](Get-Prop $State 'profileName' 'Standard')
    $upgFrom = [string](Get-Prop $State 'upgradedFromProfile' '')

    $soakObj = Get-Prop $State 'soak' $null
    $soakHrs = [Math]::Round(([double](Get-Prop $soakObj 'cleanSecondsElapsed' 0.0)) / 3600.0, 2)
    $finBench = Get-Prop $State 'finalBench' $null
    $acObj = Get-Prop $finBench 'allCoreBench' $null
    $ycObj = Get-Prop $finBench 'ycruncherMulti' $null
    $acOps = Get-Prop $acObj 'totalScoreOpsPerSec' $null
    $yc250 = Get-Prop $ycObj 'computeTimeSec' $null
    $peakTempRaw = Get-Prop $ycObj 'peakTempC' (Get-Prop $acObj 'peakTempC' $null)
    $peakTempC = if ($null -ne $peakTempRaw -and [double]$peakTempRaw -gt 0.0) { [Math]::Round([double]$peakTempRaw, 1) } else { $null }
    $pboObj = Get-Prop $State 'pboEnvelope' $null
    $pboPptRaw = if ($null -ne $pboObj) { Get-Prop $pboObj 'ppt' $null } else { $null }
    $pboPpt = if ($null -ne $pboPptRaw) { [int]$pboPptRaw } else { $null }
    $slObj = Get-Prop $State 'siliconLottery' $null
    $slTierStr = [string](Get-Prop $slObj 'tier' '')

    $bclkVal = 100.0
    $bclkResolved = $false
    foreach ($rawB in @((Get-Prop $hw 'bclkMhz' $null), (Get-Prop $State 'bclkMhz' $null), (Get-Prop $slObj 'bclkMhz' $null))) {
        if ($null -eq $rawB) { continue }
        $parsedB = 0.0
        if ([double]::TryParse([string]$rawB, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedB) -and
            (-not [double]::IsNaN($parsedB)) -and (-not [double]::IsInfinity($parsedB)) -and $parsedB -ge 95.0 -and $parsedB -le 120.0) {
            $bclkVal = [Math]::Round($parsedB, 3)
            $bclkResolved = $true
            break
        }
    }
    if ((-not $bclkResolved) -and (-not [string]::IsNullOrWhiteSpace($slTierStr))) {
        $mTierBclk = [regex]::Match($slTierStr, 'eCLK Overclock \(([0-9]+(?:\.[0-9]+)?)\s*MHz\)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($mTierBclk.Success) {
            $parsedTB = 0.0
            if ([double]::TryParse($mTierBclk.Groups[1].Value, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedTB) -and $parsedTB -ge 95.0 -and $parsedTB -le 120.0) {
                $bclkVal = [Math]::Round($parsedTB, 3)
            }
        }
    }

    $truePeakFmax = $null
    $tpfRaw = Get-Prop $hw 'truePeakFmaxMhz' (Get-Prop $slObj 'truePeakFmaxMhz' $null)
    if ($null -ne $tpfRaw -and [double]$tpfRaw -gt 0.0) {
        $truePeakFmax = [int][Math]::Round([double]$tpfRaw, [System.MidpointRounding]::AwayFromZero)
    }
    else {
        $initFmaxRaw = Get-Prop $hw 'initialFmaxMhz' (Get-Prop $pboObj 'fmaxMhz' $null)
        if ($null -ne $initFmaxRaw -and [double]$initFmaxRaw -gt 0.0) {
            $truePeakFmax = [int][Math]::Round(([double]$initFmaxRaw) * ($bclkVal / 100.0), [System.MidpointRounding]::AwayFromZero)
        }
    }

    $keyTs = if ($completedIso.Length -ge 19) { $completedIso.Substring(0, 19) } else { $completedIso }
    $entryKey = "$profName|$keyTs|$($coPairs -join ',')"

    return [ordered]@{
        id                  = $entryKey
        completedUtc        = $completedIso
        startedUtc          = $startedIso
        profileName         = $profName
        upgradedFromProfile = $upgFrom
        cpuName             = $cpuName
        cpuid               = $cpuid
        physicalCores       = $physCores
        bclkMhz             = $bclkVal
        truePeakFmaxMhz     = $truePeakFmax
        safetyBufferCo      = $buf
        avgFinalCo          = $avgCo
        coMap               = ($coPairs -join ',')
        soakHours           = $soakHrs
        allCoreOpsPerSec    = if ($null -ne $acOps) { [Math]::Round([double]$acOps, 1) } else { $null }
        yc250mSec           = if ($null -ne $yc250) { [Math]::Round([double]$yc250, 3) } else { $null }
        peakTempC           = $peakTempC
        pboPpt              = $pboPpt
        hardCrashes         = $totHard
        softErrors          = $totSoft
        siliconTier         = $slTierStr
        siliconTopPercent   = Get-Prop $slObj 'topPercent' $null
        archivedApplyScript = $ArchivedApplyScript
    }
}

function Get-CompletedRunHistory {
    param([Parameter(Mandatory)]$Config)
    $histPath = Join-Path $Config.Paths.StateDir 'run_history.json'
    if (-not (Test-Path -Path $histPath)) {
        return @(Sync-CompletedRunHistory -Config $Config)
    }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($histPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $raw = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $parsed = $raw | ConvertFrom-Json
            if ($null -ne $parsed) { return @($parsed) }
        }
    } catch {}
    return @()
}

function Sync-CompletedRunHistory {
    param(
        [Parameter(Mandatory)]$Config,
        $CurrentState = $null,
        $Artifacts = $null
    )
    $stateDir = $Config.Paths.StateDir
    $histPath = Join-Path $stateDir 'run_history.json'
    $byId = [ordered]@{}

    # Load existing saved history entries first (shared FileShare.ReadWrite|Delete reader)
    if (Test-Path -Path $histPath) {
        try {
            $existingParsed = Read-JsonShared -Path $histPath
            if ($null -ne $existingParsed) {
                foreach ($item in @($existingParsed)) {
                    $eid = [string](Get-Prop $item 'id' '')
                    if (-not [string]::IsNullOrWhiteSpace($eid)) {
                        $ht = [ordered]@{}
                        foreach ($p in $item.PSObject.Properties) { $ht[$p.Name] = $p.Value }
                        $byId[$eid] = $ht
                    }
                }
            }
        } catch {}
    }

    # Backfill from any completed real state snapshots in stateDir (state.json, pre-upgrade.*, bak.*)
    if (Test-Path -Path $stateDir) {
        $snapFiles = @(Get-ChildItem -Path $stateDir -Filter 'state.json*' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)
        foreach ($sf in $snapFiles) {
            try {
                $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
                $fs = [System.IO.FileStream]::new($sf.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
                $rawSnap = try {
                    $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                    try { $sr.ReadToEnd() } finally { $sr.Dispose() }
                } finally { $fs.Dispose() }
                if ([string]::IsNullOrWhiteSpace($rawSnap)) { continue }
                $stObj = $rawSnap | ConvertFrom-Json -AsHashtable
                $entry = Build-RunHistoryEntry -State $stObj
                if ($null -ne $entry) {
                    if ($byId.Contains($entry.id) -and (-not [string]::IsNullOrWhiteSpace([string]$byId[$entry.id]['archivedApplyScript']))) {
                        $entry['archivedApplyScript'] = $byId[$entry.id]['archivedApplyScript']
                    }
                    $byId[$entry.id] = $entry
                }
            } catch {}
        }
    }

    # Archive reports & upsert current completed run if provided
    if ($null -ne $CurrentState -and [string](Get-Prop $CurrentState 'status' '') -eq 'COMPLETED' -and (-not [bool](Get-Prop $CurrentState 'simulated' $false))) {
        $archApply = ''
        if ($null -ne $Artifacts) {
            try {
                $tsSlug = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
                $profSlug = ([string](Get-Prop $CurrentState 'profileName' 'Run')) -replace '[^A-Za-z0-9_-]', ''
                $histRunDir = Join-Path $Config.Paths.ReportsDir "history\${tsSlug}-${profSlug}"
                New-Item -ItemType Directory -Force -Path $histRunDir | Out-Null
                foreach ($propName in @('MarkdownReport', 'ApplyScript', 'CoreCyclerIni')) {
                    $srcFile = [string](Get-Prop $Artifacts $propName '')
                    if (-not [string]::IsNullOrWhiteSpace($srcFile) -and (Test-Path -Path $srcFile)) {
                        Copy-Item -Path $srcFile -Destination (Join-Path $histRunDir (Split-Path -Leaf $srcFile)) -Force
                    }
                }
                $archCandidate = Join-Path $histRunDir 'Apply-FinalOverclock.ps1'
                if (Test-Path -Path $archCandidate) { $archApply = $archCandidate }
            } catch {}
        }
        $curEntry = Build-RunHistoryEntry -State $CurrentState -ArchivedApplyScript $archApply
        if ($null -ne $curEntry) {
            if ([string]::IsNullOrWhiteSpace($curEntry['archivedApplyScript']) -and $byId.Contains($curEntry.id)) {
                $curEntry['archivedApplyScript'] = $byId[$curEntry.id]['archivedApplyScript']
            }
            $byId[$curEntry.id] = $curEntry
        }
    }

    $sorted = @($byId.Values | Sort-Object { [string](Get-Prop $_ 'completedUtc' '') } -Descending)
    if ($sorted.Count -gt 0 -or (Test-Path -Path $histPath)) {
        try {
            New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
            Save-JsonAtomic -Path $histPath -Data $sorted
        } catch {}
    }
    return $sorted
}

# ==============================================================================
# CPU-SWAP DETECTION, SAFETY MARGIN DIAL, STARTUP APPROVAL & UNIFIED BOOT STATUS
# ==============================================================================

$script:LiveProcessorIdentityCache = $null
$script:LiveProcessorIdentityCacheUtc = [DateTime]::MinValue

function Read-JsonShared {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$AsHashtable
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or (-not (Test-Path -Path $Path))) { return $null }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $raw = try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            try { $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        if ($AsHashtable) { return ($raw | ConvertFrom-Json -AsHashtable) }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Invoke-RotateTelemetryCsv {
    param([Parameter(Mandatory)]$Config)
    $csvPath = [string](Get-Prop $Config.Paths 'TelemetryCsv' '')
    if ([string]::IsNullOrWhiteSpace($csvPath) -or (-not (Test-Path -Path $csvPath))) { return $null }
    try {
        $fi = Get-Item -Path $csvPath -ErrorAction Stop
        if ($fi.Length -le 0) { return $null }
        $ts = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
        $dest = "$csvPath.$ts.bak"
        $seq = 1
        while (Test-Path -Path $dest) {
            $dest = "$csvPath.$ts.$seq.bak"
            $seq++
        }
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                Move-Item -Path $csvPath -Destination $dest -Force -ErrorAction Stop
                return $dest
            }
            catch {
                if ($attempt -eq 5) {
                    Copy-Item -Path $csvPath -Destination $dest -Force -ErrorAction SilentlyContinue
                    Clear-Content -Path $csvPath -ErrorAction SilentlyContinue
                    return $dest
                }
                Start-Sleep -Milliseconds 60
            }
        }
    }
    catch {}
    return $null
}

function Convert-NormalizedCpuid {
    param([string]$Cpuid = '')
    if ([string]::IsNullOrWhiteSpace($Cpuid)) { return '' }
    $clean = $Cpuid.Trim() -replace '^0[xX]', ''
    $clean = $clean.TrimStart('0')
    if ([string]::IsNullOrWhiteSpace($clean)) { return '' }
    return ('0x' + $clean.ToUpperInvariant().PadLeft(8, '0'))
}

function Convert-NormalizedCpuName {
    param([string]$CpuName = '')
    if ([string]::IsNullOrWhiteSpace($CpuName)) { return '' }
    return (($CpuName.Trim()) -replace '\s+', ' ')
}

function Get-LiveProcessorIdentity {
    param(
        [switch]$NoCache,
        [string]$SmuCtlPath = '',
        $MockWmiProcessor = $null,
        $MockSmuInfo = $null
    )
    $hasMock = ($null -ne $MockWmiProcessor -or $null -ne $MockSmuInfo)
    if (-not $NoCache -and (-not $hasMock) -and [string]::IsNullOrWhiteSpace($SmuCtlPath)) {
        $ageSec = ([DateTime]::UtcNow - $script:LiveProcessorIdentityCacheUtc).TotalSeconds
        if ($null -ne $script:LiveProcessorIdentityCache -and $ageSec -lt 60) {
            return $script:LiveProcessorIdentityCache
        }
    }

    $cpuName = ''
    $cpuid = ''
    $physCores = 0
    $logicalThreads = 0
    $source = 'none'

    $wmiProc = $MockWmiProcessor
    if ($null -eq $wmiProc -and $null -eq $MockSmuInfo) {
        try {
            $wmiProc = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
        } catch {}
    }

    if ($null -ne $wmiProc) {
        $cpuName = Convert-NormalizedCpuName ([string](Get-Prop $wmiProc 'Name' ''))
        $physCores = [int](Get-Prop $wmiProc 'NumberOfCores' 0)
        $logicalThreads = [int](Get-Prop $wmiProc 'NumberOfLogicalProcessors' 0)
        $procId = ([string](Get-Prop $wmiProc 'ProcessorId' '')).Trim()
        # On x86/x64 Windows WMI, Win32_Processor.ProcessorId is 16 hex chars: high 8 = EDX features, low 8 = EAX CPUID leaf 1 signature
        if ($procId -match '^[0-9a-fA-F]{8,16}$') {
            $eaxHex = if ($procId.Length -ge 8) { $procId.Substring($procId.Length - 8) } else { $procId }
            $cpuid = Convert-NormalizedCpuid $eaxHex
        }
        $source = 'wmi'
    }

    $smuObj = $MockSmuInfo
    if ($null -eq $smuObj -and (-not [string]::IsNullOrWhiteSpace($SmuCtlPath)) -and (Test-Path -Path $SmuCtlPath)) {
        try {
            $rawOut = (& $SmuCtlPath info 2>&1 | Out-String).Trim()
            if (-not [string]::IsNullOrWhiteSpace($rawOut)) {
                $parsed = $rawOut | ConvertFrom-Json -ErrorAction Stop
                if ([bool](Get-Prop $parsed 'ok' $false)) {
                    $smuObj = $parsed
                }
            }
        } catch {}
    }

    if ($null -ne $smuObj) {
        $cObj = Get-Prop $smuObj 'cpu' $null
        $tObj = Get-Prop $smuObj 'topology' $null
        $sName = Convert-NormalizedCpuName ([string](Get-Prop $cObj 'name' ''))
        $sCpuid = Convert-NormalizedCpuid ([string](Get-Prop $cObj 'cpuid' ''))
        $sCores = [int](Get-Prop $tObj 'physicalCores' 0)
        $sThreads = [int](Get-Prop $tObj 'logicalThreads' 0)
        if (-not [string]::IsNullOrWhiteSpace($sName)) { $cpuName = $sName }
        if (-not [string]::IsNullOrWhiteSpace($sCpuid)) { $cpuid = $sCpuid }
        if ($sCores -gt 0) { $physCores = $sCores }
        if ($sThreads -gt 0) { $logicalThreads = $sThreads }
        $source = 'smuctl'
    }

    $result = [PSCustomObject]@{
        CpuName        = $cpuName
        Cpuid          = $cpuid
        PhysicalCores  = $physCores
        LogicalThreads = $logicalThreads
        IsX3d          = ($cpuName -imatch 'X3D')
        Source         = $source
    }

    if (-not $hasMock -and [string]::IsNullOrWhiteSpace($SmuCtlPath) -and (-not [string]::IsNullOrWhiteSpace($cpuName))) {
        $script:LiveProcessorIdentityCache = $result
        $script:LiveProcessorIdentityCacheUtc = [DateTime]::UtcNow
    }
    return $result
}

function Test-StateMatchesHardware {
    param(
        $State,
        $LiveIdentity = $null
    )
    if ($null -eq $State) {
        return [PSCustomObject]@{
            Matches          = $false
            IsCpuMismatch    = $false
            IsGameModeSubset = $false
            SavedCpuName     = ''
            SavedCpuid       = ''
            SavedCores       = 0
            LiveCpuName      = ''
            LiveCpuid        = ''
            LiveCores        = 0
            Reason           = 'No saved state present.'
        }
    }

    $hw = Get-Prop $State 'hardware' $null
    $savedCpuName = Convert-NormalizedCpuName ([string](Get-Prop $hw 'cpuName' ''))
    $savedCpuid = Convert-NormalizedCpuid ([string](Get-Prop $hw 'cpuid' ''))
    $savedCores = [int](Get-Prop $hw 'physicalCores' 0)

    # For simulated states with no explicit LiveIdentity override, skip live host WMI check
    # so simulated E2E tests remain 100% deterministic on any host CPU.
    if ([bool](Get-Prop $State 'simulated' $false) -and $null -eq $LiveIdentity) {
        return [PSCustomObject]@{
            Matches          = $true
            IsCpuMismatch    = $false
            IsGameModeSubset = $false
            SavedCpuName     = $savedCpuName
            SavedCpuid       = $savedCpuid
            SavedCores       = $savedCores
            LiveCpuName      = $savedCpuName
            LiveCpuid        = $savedCpuid
            LiveCores        = $savedCores
            Reason           = 'Simulated state matches simulated hardware.'
        }
    }

    $live = if ($null -ne $LiveIdentity) { $LiveIdentity } else { Get-LiveProcessorIdentity }
    $liveCpuName = Convert-NormalizedCpuName ([string](Get-Prop $live 'CpuName' (Get-Prop $live 'cpuName' '')))
    $liveCpuid = Convert-NormalizedCpuid ([string](Get-Prop $live 'Cpuid' (Get-Prop $live 'cpuid' '')))
    $liveCores = [int](Get-Prop $live 'PhysicalCores' (Get-Prop $live 'physicalCores' 0))

    $mismatches = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($savedCpuName) -and -not [string]::IsNullOrWhiteSpace($liveCpuName) -and $savedCpuName -ine $liveCpuName) {
        $mismatches.Add("CPU changed (saved '$savedCpuName' vs live '$liveCpuName')")
    }
    if (-not [string]::IsNullOrWhiteSpace($savedCpuid) -and -not [string]::IsNullOrWhiteSpace($liveCpuid) -and $savedCpuid -ine $liveCpuid) {
        $mismatches.Add("CPUID changed (saved '$savedCpuid' vs live '$liveCpuid')")
    }
    if ($savedCores -gt 0 -and $liveCores -gt 0 -and $liveCores -gt $savedCores) {
        $mismatches.Add("Active core count increased (saved $savedCores cores vs live $liveCores cores)")
    }

    if ($mismatches.Count -gt 0) {
        return [PSCustomObject]@{
            Matches          = $false
            IsCpuMismatch    = $true
            IsGameModeSubset = $false
            SavedCpuName     = $savedCpuName
            SavedCpuid       = $savedCpuid
            SavedCores       = $savedCores
            LiveCpuName      = $liveCpuName
            LiveCpuid        = $liveCpuid
            LiveCores        = $liveCores
            Reason           = ($mismatches -join '; ')
        }
    }

    $isGameModeSubset = ($savedCores -gt 0 -and $liveCores -gt 0 -and $liveCores -lt $savedCores)
    $okReason = if ($isGameModeSubset) {
        "BIOS Game Mode / Downcore subset ($liveCores of $savedCores cores active on $liveCpuName)."
    } else {
        'Live CPU identity matches saved state.'
    }

    return [PSCustomObject]@{
        Matches          = $true
        IsCpuMismatch    = $false
        IsGameModeSubset = $isGameModeSubset
        SavedCpuName     = $savedCpuName
        SavedCpuid       = $savedCpuid
        SavedCores       = $savedCores
        LiveCpuName      = $liveCpuName
        LiveCpuid        = $liveCpuid
        LiveCores        = $liveCores
        Reason           = $okReason
    }
}

function Resolve-EffectiveCoreCo {
    param(
        [Parameter(Mandatory)][int]$DiscoveredFinalCo,
        [int]$UserSafetyAddCo = 0,
        [int]$UserAdjustCo = 0
    )
    $delta = $UserSafetyAddCo + $UserAdjustCo
    if ($DiscoveredFinalCo -le 0 -and $delta -ge 0) {
        return [int][Math]::Min(0, [Math]::Max(-50, $DiscoveredFinalCo + $delta))
    }
    return [int][Math]::Min(30, [Math]::Max(-50, $DiscoveredFinalCo + $delta))
}

function Set-SafetyMarginDial {
    param(
        [Parameter(Mandatory)]$Config,
        [ValidateRange(0, 15)][int]$UserSafetyAddCo = 0,
        [string]$CoreAdjustMap = '',
        [switch]$ResetPerCoreAdjustments,
        $StateOverride = $null,
        [switch]$NoSave
    )

    $state = $StateOverride
    if ($null -eq $state) {
        $stPath = $Config.Paths.StateFile
        if ([string]::IsNullOrWhiteSpace($stPath) -or (-not (Test-Path -Path $stPath))) {
            throw "No saved tuning state found at '$stPath'."
        }
        $state = Read-JsonShared -Path $stPath -AsHashtable
        if ($null -eq $state) {
            throw "Failed to parse state file '$stPath'."
        }
    }

    $stStatus = [string](Get-Prop $state 'status' '')
    if ($stStatus -ne 'COMPLETED') {
        throw "Refusing to apply Safety Margin Dial to non-COMPLETED state (status='$stStatus'). Finish a tuning run or activate a verified saved profile first."
    }

    $parsedAdjust = @{}
    if (-not [string]::IsNullOrWhiteSpace($CoreAdjustMap)) {
        foreach ($tok in ($CoreAdjustMap -split ',')) {
            $t = $tok.Trim()
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            if ($t -notmatch '^(\d+):(-?\d+)$') {
                throw "Invalid CoreAdjustMap entry '$t'. Expected format 'coreIndex:delta' (e.g. '3:2')."
            }
            $cIdx = [int]$Matches[1]
            $cAdj = [int]$Matches[2]
            if ($cAdj -lt -10 -or $cAdj -gt 15) {
                throw "Per-core userAdjustCo for Core $cIdx must be between -10 and 15 (got $cAdj)."
            }
            $parsedAdjust[$cIdx] = $cAdj
        }
    }

    $hw = Get-Prop $state 'hardware' $null
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $state 'cores' $null
    if ($null -eq $coresMap -or $physCores -le 0) {
        throw "Saved state has no physical core map to apply Safety Margin Dial."
    }

    $buf = [int](Get-Prop $state 'safetyBufferCo' (Get-Prop $Config.Safety 'safetyBufferCo' 1))
    $coMax = [int](Get-Prop $hw 'coMax' (Get-Prop $Config.Safety 'coMax' 5))
    $state['userSafetyAddCo'] = $UserSafetyAddCo

    $coPairs = [System.Collections.Generic.List[string]]::new()
    $coreSummaries = [System.Collections.Generic.List[object]]::new()

    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { continue }

        # Backfill discoveredFinalCo from legacy finalRecommendedCo (or combined/deep — NEVER unverified roughLimit!)
        $disc = Get-Prop $cs 'discoveredFinalCo' $null
        if ($null -eq $disc) {
            $legacyFin = Get-Prop $cs 'finalRecommendedCo' $null
            if ($null -ne $legacyFin) {
                $disc = [int]$legacyFin
            }
            else {
                $comb = Get-Prop $cs 'combinedLimit' $null
                $deep = Get-Prop $cs 'deepIsolatedLimit' $null
                $disc = if ($null -ne $comb) { [Math]::Min($coMax, [int]$comb + $buf) }
                        elseif ($null -ne $deep) { [Math]::Min($coMax, [int]$deep + $buf) }
                        else { 0 }
            }
            $cs['discoveredFinalCo'] = [int]$disc
        }
        $discInt = [int]$cs['discoveredFinalCo']

        $curAdj = if ($ResetPerCoreAdjustments) { 0 } else { [int](Get-Prop $cs 'userAdjustCo' 0) }
        if ($parsedAdjust.ContainsKey($i)) {
            $curAdj = [int]$parsedAdjust[$i]
        }
        $curAdj = [Math]::Max(-10, [Math]::Min(15, $curAdj))
        $cs['userAdjustCo'] = $curAdj

        $effCo = Resolve-EffectiveCoreCo -DiscoveredFinalCo $discInt -UserSafetyAddCo $UserSafetyAddCo -UserAdjustCo $curAdj
        $cs['finalRecommendedCo'] = $effCo
        $coPairs.Add("${i}:${effCo}")
        $coreSummaries.Add([ordered]@{
            logicalCore        = $i
            discoveredFinalCo  = $discInt
            userAdjustCo       = $curAdj
            finalRecommendedCo = $effCo
        })
    }

    $state['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
    if (-not $NoSave) {
        Save-JsonAtomic -Path $Config.Paths.StateFile -Data $state
    }

    return [PSCustomObject]@{
        Ok              = $true
        UserSafetyAddCo = $UserSafetyAddCo
        CoMap           = ($coPairs -join ',')
        Cores           = $coreSummaries.ToArray()
        State           = $state
    }
}

function Test-StartupApprovedEnabled {
    param(
        [string]$ValueName = 'Undervolty',
        [string]$UserSid = '',
        [byte[]]$BytesOverride = $null,
        [switch]$UseBytesOverride
    )
    $bytes = $null
    if ($UseBytesOverride) {
        $bytes = $BytesOverride
    }
    else {
        $regPath = if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
            "Registry::HKEY_USERS\$UserSid\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
        } else {
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
        }
        try {
            if (Test-Path -Path $regPath) {
                $props = Get-ItemProperty -Path $regPath -Name $ValueName -ErrorAction SilentlyContinue
                if ($null -ne $props) {
                    $propEntry = $props.PSObject.Properties[$ValueName]
                    $val = if ($null -ne $propEntry) { $propEntry.Value } else { $null }
                    if ($val -is [System.Array] -and $val.Length -gt 0) { $bytes = $val }
                }
            }
        } catch {}
    }

    if ($null -eq $bytes -or $bytes.Length -eq 0) {
        return $true
    }
    return (([int]$bytes[0] -band 1) -eq 0)
}

function Set-StartupApprovedEnabled {
    param(
        [string]$ValueName = 'Undervolty',
        [string]$UserSid = ''
    )
    $regPath = if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
        "Registry::HKEY_USERS\$UserSid\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
    } else {
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
    }
    try {
        if (-not (Test-Path -Path $regPath)) { return $false }
        $props = Get-ItemProperty -Path $regPath -Name $ValueName -ErrorAction SilentlyContinue
        if ($null -eq $props) { return $false }
        $propEntry = $props.PSObject.Properties[$ValueName]
        $bytes = if ($null -ne $propEntry) { $propEntry.Value } else { $null }
        if ($bytes -is [System.Array] -and $bytes.Length -gt 0 -and (([int]$bytes[0] -band 1) -eq 1)) {
            $enabledBytes = [byte[]](2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            Set-ItemProperty -Path $regPath -Name $ValueName -Value $enabledBytes -Type Binary -ErrorAction Stop
            return $true
        }
    } catch {}
    return $false
}

function Set-PostCrashAlertAcknowledged {
    param(
        [Parameter(Mandatory)][string]$StateDirPath
    )
    $alertPath = Join-Path $StateDirPath 'post_crash_alert.json'
    if (-not (Test-Path -Path $alertPath)) { return $false }
    try {
        $existing = Read-JsonShared -Path $alertPath -AsHashtable
        if ($null -eq $existing) { $existing = [ordered]@{} }
        $existing['active'] = $false
        $existing['acknowledged'] = $true
        $existing['resolvedUtc'] = [DateTime]::UtcNow.ToString('O')
        Save-JsonAtomic -Path $alertPath -Data $existing
        return $true
    }
    catch {
        return $false
    }
}

function Sync-BootAutoApplyProgramDataMirror {
    param(
        [Parameter(Mandatory)][string]$MetaPath,
        [Parameter(Mandatory)]$Data
    )
    try {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
        if (-not $isAdmin) { return $false }
        # Never touch host ProgramData during isolated temp-directory tests
        $tmpRoot = [System.IO.Path]::GetTempPath().TrimEnd('\', '/')
        if (-not [string]::IsNullOrWhiteSpace($tmpRoot) -and $MetaPath.StartsWith($tmpRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
        $progData = $env:ProgramData
        if ([string]::IsNullOrWhiteSpace($progData)) { return $false }
        $mirrorPath = Join-Path $progData 'Undervolty\boot_profile.json'
        Save-JsonAtomic -Path $mirrorPath -Data $Data
        return $true
    }
    catch {
        return $false
    }
}

function Get-BootAutoApplyStatus {
    param(
        [Parameter(Mandatory)]$Config,
        $MockTask = $null,
        [switch]$UseMockTask,
        [Nullable[bool]]$MockIsAdmin = $null,
        [byte[]]$MockStartupApprovedBytes = $null,
        [switch]$UseMockStartupApproved,
        $LiveIdentity = $null
    )
    $stateDir = $Config.Paths.StateDir
    $reportsDir = $Config.Paths.ReportsDir
    $metaPath = Join-Path $stateDir 'boot_auto_apply.json'
    $guardPath = Join-Path $stateDir 'boot_apply_guard.json'
    $alertPath = Join-Path $stateDir 'post_crash_alert.json'
    $applyPath = Join-Path $reportsDir 'Apply-FinalOverclock.ps1'
    $wrapperPath = Join-Path $reportsDir 'Invoke-BootProfileSafe.ps1'

    $isAdmin = if ($null -ne $MockIsAdmin) {
        [bool]$MockIsAdmin
    } else {
        ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
    }

    $task = $null
    if ($UseMockTask) {
        $task = $MockTask
    }
    else {
        try {
            $task = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
            if ($null -eq $task) {
                $task = Get-ScheduledTask -TaskName 'UndervoltFinder-ApplyBootProfile' -ErrorAction SilentlyContinue
            }
        } catch {}
    }

    $meta = Read-JsonShared -Path $metaPath
    $guard = Read-JsonShared -Path $guardPath
    $crashAlert = Read-JsonShared -Path $alertPath

    $taskFound = ($null -ne $task)
    $taskState = if ($taskFound) { [string](Get-Prop $task 'State' 'Unknown') } else { 'NotVisible' }
    $taskExplicitlyDisabled = ($taskFound -and ($taskState -ieq 'Disabled'))
    $taskEnabled = ($taskFound -and (-not $taskExplicitlyDisabled))

    $metaInstalled = ($null -ne $meta -and [bool](Get-Prop $meta 'installed' $false))
    $metaStatus = if ($null -ne $meta) { [string](Get-Prop $meta 'status' '') } else { '' }
    $ownerSid = if ($null -ne $meta) { [string](Get-Prop $meta 'ownerUserSid' '') } else { '' }
    $trayReg = ($null -ne $meta -and [bool](Get-Prop $meta 'trayStartupRegistered' $false))
    $userSafetyAdd = if ($null -ne $meta) { [int](Get-Prop $meta 'userSafetyAddCo' 0) } else { 0 }

    $guardStatus = if ($null -ne $guard) { [string](Get-Prop $guard 'status' 'ARMED') } else { 'CLEAR' }
    $guardReason = if ($null -ne $guard) { [string](Get-Prop $guard 'reason' '') } else { '' }
    $postCrashActive = ($null -ne $crashAlert -and [bool](Get-Prop $crashAlert 'active' $false) -and (-not [bool](Get-Prop $crashAlert 'acknowledged' $false)))

    $installed = $false
    $taskVisibility = 'None'
    if ($taskFound) {
        $installed = $true
        $taskVisibility = 'Visible'
    }
    elseif (-not $isAdmin) {
        # SYSTEM scheduled tasks are invisible from Medium-IL queries; trust boot_auto_apply.json metadata cleanly
        if ($metaInstalled -and ($metaStatus -notin @('DISABLED', 'DISABLED_CPU_CHANGED', 'UNINSTALLED'))) {
            $installed = $true
            $taskVisibility = 'HiddenNonElevated'
        }
        elseif ($metaStatus -eq 'DISABLED_CPU_CHANGED') {
            $installed = $false
            $taskVisibility = 'HiddenNonElevated'
        }
    }
    else {
        # Elevated query did NOT find the task -> genuinely not installed
        $installed = $false
        $taskVisibility = 'NotInstalled'
    }

    # Check Task Manager StartupApproved\Run toggle
    $startupApprovedEnabled = if ($UseMockStartupApproved) {
        Test-StartupApprovedEnabled -BytesOverride $MockStartupApprovedBytes -UseBytesOverride
    }
    else {
        if ($isAdmin -and (-not [string]::IsNullOrWhiteSpace($ownerSid))) {
            Test-StartupApprovedEnabled -ValueName 'Undervolty' -UserSid $ownerSid
        } else {
            Test-StartupApprovedEnabled -ValueName 'Undervolty'
        }
    }

    # Check if bound CPU in boot_auto_apply.json mismatches live hardware
    $boundCpuMismatch = $false
    $boundMismatchReason = ''
    if ($null -ne $meta -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $meta 'cpuName' '')))) {
        $pseudoState = @{
            simulated = $false
            hardware  = @{
                cpuName       = [string](Get-Prop $meta 'cpuName' '')
                cpuid         = [string](Get-Prop $meta 'cpuid' '')
                physicalCores = [int](Get-Prop $meta 'physicalCores' 0)
            }
        }
        $hwCmp = Test-StateMatchesHardware -State $pseudoState -LiveIdentity $LiveIdentity
        if ($hwCmp.IsCpuMismatch) {
            $boundCpuMismatch = $true
            $boundMismatchReason = $hwCmp.Reason
        }
    }

    $effectiveState = 'NOT_INSTALLED'
    $isActive = $false
    $severity = 'muted'
    $statusLabel = 'Not Installed'
    $detail = 'Boot Auto-Apply is not installed.'

    $metaLastGuard = if ($null -ne $meta) { [string](Get-Prop $meta 'lastGuardStatus' '') } else { '' }
    $metaDetail = if ($null -ne $meta) { [string](Get-Prop $meta 'detail' '') } else { '' }
    if ($guardStatus -eq 'POST_CRASH_HOLD' -or $postCrashActive) {
        $effectiveState = 'POST_CRASH_HOLD'
        $isActive = $false
        $severity = 'err'
        $statusLabel = 'POST-CRASH HOLD (CO=0)'
        $detail = if ($postCrashActive -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $crashAlert 'reason' '')))) {
            [string](Get-Prop $crashAlert 'reason' '')
        } elseif (-not [string]::IsNullOrWhiteSpace($guardReason)) {
            $guardReason
        } else {
            'An unexpected OS crash or WHEA error occurred after applying CO; holding safely at stock CO=0.'
        }
    }
    elseif ($guardStatus -eq 'TRIPPED') {
        $effectiveState = 'TRIPPED'
        $isActive = $false
        $severity = 'err'
        $statusLabel = 'BOOTLOOP GUARD TRIPPED (CO=0)'
        $detail = if ($guardReason) { $guardReason } else { 'System rebooted during the 3-minute stability guard; keeping stock CO=0.' }
    }
    elseif ($guardStatus -eq 'CPU_CHANGED' -or $metaStatus -eq 'DISABLED_CPU_CHANGED' -or $boundCpuMismatch) {
        $effectiveState = 'CPU_CHANGED'
        $isActive = $false
        $severity = 'warn'
        $statusLabel = 'AUTO-DISABLED (CPU CHANGED)'
        $detail = if ($boundMismatchReason) { $boundMismatchReason }
                  elseif ($guardReason) { $guardReason }
                  else { [string](Get-Prop $meta 'detail' 'CPU change detected; boot auto-apply disabled safely.') }
    }
    elseif ($taskExplicitlyDisabled) {
        $effectiveState = 'DISABLED'
        $isActive = $false
        $severity = 'warn'
        $statusLabel = 'DISABLED IN TASK SCHEDULER'
        $detail = 'Scheduled task Undervolty-ApplyBootProfile exists but is currently Disabled.'
    }
    elseif (-not $installed) {
        $effectiveState = 'NOT_INSTALLED'
        $isActive = $false
        $severity = 'muted'
        $statusLabel = 'Not Installed'
        $detail = 'Boot Auto-Apply is not installed.'
    }
    elseif ($metaLastGuard -eq 'BCLK_DRIFT_HOLD') {
        $effectiveState = 'BCLK_DRIFT_HOLD'
        $isActive = $false
        $severity = 'warn'
        $statusLabel = 'HELD AT CO=0 (BCLK DRIFT)'
        $detail = if (-not [string]::IsNullOrWhiteSpace($metaDetail)) { $metaDetail } else { 'Live BIOS BCLK/eCLK differs from the tuned boot profile by >= 0.5 MHz; keeping safe stock CO=0.' }
    }
    elseif (-not $startupApprovedEnabled) {
        $effectiveState = 'PAUSED_TASK_MANAGER'
        $isActive = $false
        $severity = 'warn'
        $statusLabel = 'PAUSED IN TASK MANAGER'
        $detail = 'Paused via Windows Task Manager Startup Apps toggle — keeping stock CO=0 until re-enabled.'
    }
    elseif ($guardStatus -eq 'ARMED') {
        $effectiveState = 'ARMED_VERIFYING'
        $isActive = $true
        $severity = 'warn'
        $statusLabel = 'ACTIVE (VERIFYING 3m GUARD)'
        $detail = 'Curve Optimizer applied at boot; completing 3-minute anti-bootloop stability verification.'
    }
    else {
        $effectiveState = 'ACTIVE'
        $isActive = $true
        $severity = 'ok'
        $statusLabel = 'ACTIVE ON EVERY BOOT'
        $lastVer = [string](Get-Prop $meta 'lastVerifiedStableUtc' '')
        $detail = if ($lastVer) { "Verified stable after 3m boot guard ($lastVer)." } else { 'Armed to apply verified Curve Optimizer silently on Windows startup.' }
    }

    return [ordered]@{
        installed              = [bool]$installed
        isActive               = [bool]$isActive
        effectiveState         = $effectiveState
        severity               = $severity
        statusLabel            = $statusLabel
        detail                 = $detail
        taskFound              = [bool]$taskFound
        taskState              = $taskState
        taskEnabled            = [bool]$taskEnabled
        taskVisibility         = $taskVisibility
        guardStatus            = $guardStatus
        guardReason            = $guardReason
        guard                  = $guard
        postCrashAlertActive   = [bool]$postCrashActive
        postCrashAlert         = $crashAlert
        startupApprovedEnabled = [bool]$startupApprovedEnabled
        trayStartupRegistered  = [bool]$trayReg
        boundCpuMismatch       = [bool]$boundCpuMismatch
        userSafetyAddCo        = $userSafetyAdd
        applyScriptExists      = (Test-Path -Path $applyPath)
        wrapperExists          = (Test-Path -Path $wrapperPath)
        meta                   = $meta
    }
}

function Ensure-PawnIoDriverRunning {
    param(
        [string]$VendorRoot = '',
        [switch]$Quiet
    )
    $pawnSvc = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pawnSvc) {
        if ($pawnSvc.State -ne 'Running') {
            if (-not $Quiet) {
                Write-Host "[1/8] PawnIO driver is installed (State=$($pawnSvc.State)) — starting service..." -ForegroundColor Yellow
            }
            try { Start-Service -Name 'PawnIO' -ErrorAction Stop } catch { & sc.exe start PawnIO 2>&1 | Out-Null }
            $pawnSvc = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if ($pawnSvc -and $pawnSvc.State -eq 'Running') {
            if (-not $Quiet) {
                Write-Host "[1/8] PawnIO driver installed and running (State=Running)." -ForegroundColor Green
            }
            return $true
        }
        if (-not $Quiet) {
            Write-Warning "PawnIO driver is installed but State=$(if ($pawnSvc) { $pawnSvc.State } else { 'Unknown' }). A reboot may be required before SMU access succeeds."
        }
        return $false
    }

    if (-not $Quiet) {
        Write-Host "[1/8] Installing PawnIO signed driver..." -ForegroundColor Yellow
    }
    $installed = $false
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        try {
            if ($Quiet) {
                & winget install --id namazso.PawnIO -e --silent --accept-source-agreements --accept-package-agreements 2>&1 | Out-Null
            } else {
                & winget install --id namazso.PawnIO -e --accept-source-agreements --accept-package-agreements
            }
            if ($LASTEXITCODE -eq 0) { $installed = $true }
        } catch {}
    }

    if (-not $installed) {
        $baseVendor = if (-not [string]::IsNullOrWhiteSpace($VendorRoot)) {
            $VendorRoot
        } else {
            Join-Path ([System.IO.Path]::GetTempPath()) 'Undervolty-PawnIO'
        }
        $tmpDir = Join-Path $baseVendor 'PawnIO'
        New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
        $setupExe = Join-Path $tmpDir 'PawnIO_setup.exe'
        $setupPart = "$setupExe.part"
        $pawnUrl = 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe'
        if (-not $Quiet) {
            Write-Host "Downloading PawnIO_setup.exe from GitHub..." -ForegroundColor Yellow
        }
        Remove-Item -Path $setupPart -Force -ErrorAction SilentlyContinue
        $dlOk = $false
        try {
            Invoke-WebRequest -Uri $pawnUrl -OutFile $setupPart -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
            if ((Test-Path -Path $setupPart) -and (Get-Item -Path $setupPart).Length -ge 50000) {
                $dlOk = $true
            }
        } catch {
            $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
            if (Test-Path -Path $curlExe) {
                try {
                    & $curlExe -fsSL --max-time 60 -o $setupPart $pawnUrl 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0 -and (Test-Path -Path $setupPart) -and (Get-Item -Path $setupPart).Length -ge 50000) {
                        $dlOk = $true
                    }
                } catch {}
            }
        }
        if (-not $dlOk) {
            Remove-Item -Path $setupPart -Force -ErrorAction SilentlyContinue
            throw "Downloaded PawnIO_setup.exe was incomplete or blocked by antivirus. Download PawnIO manually from https://github.com/namazso/PawnIO.Setup/releases and re-run setup."
        }
        Move-Item -Path $setupPart -Destination $setupExe -Force
        $pawnProc = Start-Process -FilePath $setupExe -ArgumentList '-install', '-silent' -Wait -PassThru
        if ($null -ne $pawnProc -and $pawnProc.ExitCode -ne 0 -and (-not $Quiet)) {
            Write-Warning "PawnIO_setup.exe exited with code $($pawnProc.ExitCode)."
        }
    }

    $pawnVerify = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $pawnVerify) {
        throw "PawnIO driver was not registered after installation (antivirus or SmartScreen may have blocked PawnIO_setup.exe). Install PawnIO manually and re-run setup."
    }
    if ($pawnVerify.State -ne 'Running') {
        try { Start-Service -Name 'PawnIO' -ErrorAction SilentlyContinue } catch { & sc.exe start PawnIO 2>&1 | Out-Null }
        $pawnVerify = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $Quiet) {
        Write-Host "[OK] PawnIO driver verified (State=$(if ($pawnVerify) { $pawnVerify.State } else { 'Unknown' }))." -ForegroundColor Green
    }
    return ($null -ne $pawnVerify -and $pawnVerify.State -eq 'Running')
}

function Save-LiveSmuCacheSnapshot {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$SmuInfoObject,
        [string]$Source = 'smu_info'
    )
    if ($null -eq $Config -or $null -eq $SmuInfoObject) { return '' }
    $stateDir = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'StateDir' '')
    if ([string]::IsNullOrWhiteSpace($stateDir)) { return '' }
    if (-not (Test-Path -Path $stateDir)) {
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    }

    $bootUtc = ''
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $os -and $null -ne $os.LastBootUpTime) {
            $bootUtc = $os.LastBootUpTime.ToUniversalTime().ToString('O')
        }
    } catch {}
    if ([string]::IsNullOrWhiteSpace($bootUtc)) {
        try {
            $bootUtc = [DateTime]::UtcNow.AddMilliseconds(-[double][Environment]::TickCount64).ToString('O')
        } catch {
            $bootUtc = [DateTime]::UtcNow.ToString('O')
        }
    }

    $payload = [ordered]@{
        schemaVersion   = 1
        source          = if ([string]::IsNullOrWhiteSpace($Source)) { 'smu_info' } else { $Source }
        bootTimeUtc     = $bootUtc
        probedUtc       = [DateTime]::UtcNow.ToString('O')
        cpu             = Get-Prop $SmuInfoObject 'cpu' $null
        topology        = Get-Prop $SmuInfoObject 'topology' $null
        pbo             = Get-Prop $SmuInfoObject 'pbo' $null
        memoryAndFabric = Get-Prop $SmuInfoObject 'memoryAndFabric' $null
        clocksAndPower  = Get-Prop $SmuInfoObject 'clocksAndPower' $null
        curveShaper     = Get-Prop $SmuInfoObject 'curveShaper' $null
    }

    $cachePath = Join-Path $stateDir 'live_smu_cache.json'
    Save-JsonAtomic -Path $cachePath -Data $payload
    return $cachePath
}

function Get-Am5StockFusedCeilingMhzInternal {
    param([string]$CpuName = '')
    if (Get-Command Get-Am5StockFusedFmaxCeilingMhz -ErrorAction SilentlyContinue) {
        return [int](Get-Am5StockFusedFmaxCeilingMhz -CpuName $CpuName)
    }
    if ([string]::IsNullOrWhiteSpace($CpuName)) { return 0 }
    if ($CpuName -imatch '\b([5789]\d{3}(?:X3D|X|F|G|GT)?)\b') {
        $tag = $Matches[1].ToUpperInvariant()
        switch ($tag) {
            '9950X3D' { return 5750 }
            '9950X'   { return 5750 }
            '9900X'   { return 5650 }
            '9900X3D' { return 5550 }
            '9700X'   { return 5550 }
            '7700X'   { return 5550 }
            '9600X'   { return 5450 }
            '7600X'   { return 5450 }
            '9800X3D' { return 5250 }
            '9600'    { return 5250 }
            '9500F'   { return 5050 }
            '7500F'   { return 5050 }
            '8700F'   { return 5050 }
            '8600G'   { return 5050 }
            '8500G'   { return 5050 }
            '7950X'   { return 5850 }
            '7900X'   { return 5700 }
            '7900'    { return 5500 }
            '7700'    { return 5350 }
            '7600'    { return 5150 }
            '8700G'   { return 5150 }
            '8300G'   { return 4950 }
            '8400F'   { return 4750 }
        }
    }
    return 0
}

function Resolve-RecommendedSafetyBufferCo {
    param(
        [Parameter(Mandatory)][int]$BaseBufferCo,
        [string]$CpuName = '',
        [int]$Ccds = 1,
        [int]$PhysicalCores = 0,
        [int]$FmaxMhz = 0,
        [bool]$IsX3d = $false,
        [string]$ArchGeneration = '',
        $State = $null,
        $HwInfo = $null
    )
    if ($null -ne $State) {
        $hw = Get-Prop $State 'hardware' $null
        $pbo = Get-Prop $State 'pboEnvelope' $null
        if ([string]::IsNullOrWhiteSpace($CpuName)) { $CpuName = [string](Get-Prop $hw 'cpuName' '') }
        if ($Ccds -le 1) { $Ccds = [int](Get-Prop $hw 'ccds' $Ccds) }
        if ($PhysicalCores -le 0) { $PhysicalCores = [int](Get-Prop $hw 'physicalCores' 0) }
        if ($FmaxMhz -le 0) {
            $fmState = 0
            if ($null -ne $pbo -and [bool](Get-Prop $pbo 'fmaxSteppedDown' $false) -and [int](Get-Prop $pbo 'fmaxMhz' 0) -gt 0) {
                $fmState = [int](Get-Prop $pbo 'fmaxMhz' 0)
            }
            if ($fmState -le 0) { $fmState = [int](Get-Prop $hw 'initialFmaxMhz' 0) }
            if ($fmState -le 0) { $fmState = [int](Get-Prop $pbo 'fmaxMhz' 0) }
            $FmaxMhz = $fmState
        }
        if (-not $PSBoundParameters.ContainsKey('IsX3d') -and $null -ne (Get-Prop $hw 'isX3d' $null)) {
            $IsX3d = [bool](Get-Prop $hw 'isX3d' $false)
        }
        if ([string]::IsNullOrWhiteSpace($ArchGeneration)) { $ArchGeneration = [string](Get-Prop $hw 'archGeneration' '') }
    }
    elseif ($null -ne $HwInfo) {
        $cpu = Get-Prop $HwInfo 'cpu' $null
        $topo = Get-Prop $HwInfo 'topology' $null
        $pbo = Get-Prop $HwInfo 'pbo' $null
        if ([string]::IsNullOrWhiteSpace($CpuName)) { $CpuName = [string](Get-Prop $cpu 'name' '') }
        if ($Ccds -le 1) { $Ccds = [int](Get-Prop $topo 'ccds' $Ccds) }
        if ($PhysicalCores -le 0) { $PhysicalCores = [int](Get-Prop $topo 'physicalCores' 0) }
        if ($FmaxMhz -le 0) { $FmaxMhz = [int](Get-Prop $pbo 'fmaxMhz' 0) }
        if (-not $PSBoundParameters.ContainsKey('IsX3d') -and $null -ne (Get-Prop $cpu 'isX3d' $null)) {
            $IsX3d = [bool](Get-Prop $cpu 'isX3d' $false)
        }
        if ([string]::IsNullOrWhiteSpace($ArchGeneration)) { $ArchGeneration = [string](Get-Prop $cpu 'archGeneration' '') }
    }

    $isZen5 = ($ArchGeneration -ieq 'Zen5') -or ($CpuName -imatch '\b9\d{3}')
    $is7000X3d = ($IsX3d -or ($CpuName -imatch 'X3D')) -and ((-not $isZen5) -or ($CpuName -imatch '\b7\d{3}X3D'))
    $supportsBoostOverride = -not $is7000X3d
    $isDualCcd = ($Ccds -ge 2) -or ($PhysicalCores -gt 8) -or ($CpuName -imatch '\b(7900|7950|9900|9950)')

    $stockCeiling = Get-Am5StockFusedCeilingMhzInternal -CpuName $CpuName
    $boostDeltaMhz = if ($supportsBoostOverride -and $stockCeiling -gt 0 -and $FmaxMhz -gt 0) { $FmaxMhz - $stockCeiling } else { 0 }
    # +200 MHz PBO Boost Override (captures +150..+200 MHz high-boost tiers cleanly without bumping stock/mild +50 MHz)
    $isPbo200Boost = ($supportsBoostOverride -and $stockCeiling -gt 0 -and $boostDeltaMhz -ge 150)

    $bonus = if ($isDualCcd -and $isPbo200Boost) { 1 } else { 0 }
    $effectiveBuf = [Math]::Max(0, $BaseBufferCo) + $bonus
    $reason = if ($bonus -gt 0) {
        "Dual-CCD +${boostDeltaMhz} MHz PBO boost (${FmaxMhz} MHz vs stock ${stockCeiling} MHz) -> +${bonus} extra CO safety margin (${BaseBufferCo} -> ${effectiveBuf})"
    } else {
        "Standard profile safety margin (+${effectiveBuf})"
    }

    return [PSCustomObject]@{
        BufferCo            = [int]$effectiveBuf
        BaseBufferCo        = [int]$BaseBufferCo
        BonusCo             = [int]$bonus
        IsDualCcd           = [bool]$isDualCcd
        IsPbo200Boost       = [bool]$isPbo200Boost
        BoostDeltaMhz       = [int]$boostDeltaMhz
        StockFmaxCeilingMhz = [int]$stockCeiling
        FmaxMhz             = [int]$FmaxMhz
        Reason              = $reason
    }
}

function Get-ActivePowerSchemeGuid {
    param([AllowNull()][string]$MockOutput = $null)
    $out = if ($null -ne $MockOutput) {
        $MockOutput
    } else {
        try { (& powercfg /getactivescheme 2>&1 | Out-String) } catch { '' }
    }
    if ($out -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        return $Matches[1].ToLowerInvariant()
    }
    return ''
}

function Get-PowerCfgAcSettingIndex {
    param(
        [string]$SchemeGuid = 'SCHEME_CURRENT',
        [string]$Subgroup = 'SUB_PROCESSOR',
        [Parameter(Mandatory)][string]$Setting,
        [AllowNull()][string]$MockOutput = $null
    )
    $out = if ($null -ne $MockOutput) {
        $MockOutput
    } else {
        try { (& powercfg /qh $SchemeGuid $Subgroup $Setting 2>&1 | Out-String) } catch { '' }
    }
    if ([string]::IsNullOrWhiteSpace($out)) { return $null }

    $hexVal = $null
    if ($out -match 'Current AC Power Setting Index\s*[:：]\s*0x([0-9a-fA-F]+)') {
        $hexVal = $Matches[1]
    }
    else {
        # Locale-independent fallback: Current AC & DC indices are 4-space indented (Min/Max/Increment are 6-space indented)
        $acDcMatches = [regex]::Matches($out, '(?m)^    \S[^\r\n]*[:：]\s*0x([0-9a-fA-F]{8})\s*$')
        if ($acDcMatches.Count -ge 1) {
            $hexVal = $acDcMatches[0].Groups[1].Value
        }
    }
    if ($null -eq $hexVal) { return $null }
    try {
        return [int][Convert]::ToUInt32($hexVal, 16)
    } catch {
        return $null
    }
}

$script:CoreParkingMinCoresGuid  = '0cc5b647-c1df-4637-891a-dec35c318583' # CPMINCORES (Class 0)
$script:CoreParkingMinCores1Guid = '0cc5b647-c1df-4637-891a-dec35c318584' # CPMINCORES1 (Class 1 / CCD1 on Dual-CCD X3D)

function Suspend-TuningInterferenceGuard {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$OriginalFmaxMhz = 0,
        [switch]$DryRun,
        [Nullable[bool]]$MockVcacheExisted = $null,
        [Nullable[bool]]$MockVcacheRunning = $null,
        [string]$MockSchemeGuid = '',
        [Nullable[int]]$MockCpMinCoresAc = $null,
        [Nullable[int]]$MockCpMinCores1Ac = $null
    )
    $stateDir = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'StateDir' '')
    if ([string]::IsNullOrWhiteSpace($stateDir)) {
        return [PSCustomObject]@{ Active = $false; PausedVcacheService = $false; UnparkedCoreClasses = 0; GuardPath = '' }
    }
    $guardPath = Join-Path $stateDir 'tuning_service_guard.json'
    $existing = Read-JsonShared -Path $guardPath -AsHashtable

    # Preserve original pre-tuning snapshot across crash-reboots; only capture on first entry!
    $guardData = if ($null -ne $existing -and [bool](Get-Prop $existing 'active' $false)) {
        $existing
    } else {
        $vcExisted = $false
        $vcRunning = $false
        if ($null -ne $MockVcacheExisted -or $null -ne $MockVcacheRunning) {
            $vcExisted = if ($null -ne $MockVcacheExisted) { [bool]$MockVcacheExisted } else { [bool]$MockVcacheRunning }
            $vcRunning = if ($null -ne $MockVcacheRunning) { [bool]$MockVcacheRunning } else { $false }
        }
        elseif (-not $DryRun) {
            try {
                $svc = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                if ($null -ne $svc) {
                    $vcExisted = $true
                    $vcRunning = ([string]$svc.Status -eq 'Running')
                }
            } catch {}
        }

        $schemeGuid = if (-not [string]::IsNullOrWhiteSpace($MockSchemeGuid)) {
            $MockSchemeGuid.Trim()
        } elseif (-not $DryRun) {
            Get-ActivePowerSchemeGuid
        } else {
            ''
        }
        $targetScheme = if (-not [string]::IsNullOrWhiteSpace($schemeGuid)) { $schemeGuid } else { 'SCHEME_CURRENT' }

        $origCp0 = if ($null -ne $MockCpMinCoresAc) {
            [int]$MockCpMinCoresAc
        } elseif (-not $DryRun) {
            Get-PowerCfgAcSettingIndex -SchemeGuid $targetScheme -Subgroup 'SUB_PROCESSOR' -Setting $script:CoreParkingMinCoresGuid
        } else {
            $null
        }
        $origCp1 = if ($null -ne $MockCpMinCores1Ac) {
            [int]$MockCpMinCores1Ac
        } elseif (-not $DryRun) {
            Get-PowerCfgAcSettingIndex -SchemeGuid $targetScheme -Subgroup 'SUB_PROCESSOR' -Setting $script:CoreParkingMinCores1Guid
        } else {
            $null
        }

        $cfgSafetyG = Get-Prop $Config 'Safety' $null
        $cfgClampMhzG = [int](Get-Prop $cfgSafetyG 'fmaxHandoffClampMhz' 3800)
        $clampUpperG = if ($OriginalFmaxMhz -gt 0) { [Math]::Max(3900, $cfgClampMhzG + 100) } else { $null }

        [ordered]@{
            schemaVersion         = 1
            active                = $true
            capturedUtc           = [DateTime]::UtcNow.ToString('O')
            vcacheExisted         = [bool]$vcExisted
            vcacheWasRunning      = [bool]$vcRunning
            powerSchemeGuid       = $schemeGuid
            origCpMinCoresAc      = $origCp0
            origCpMinCores1Ac     = $origCp1
            originalFmaxMhz       = if ($OriginalFmaxMhz -gt 0) { [int]$OriginalFmaxMhz } else { $null }
            fmaxClampUpperBoundMhz = $clampUpperG
        }
    }

    if ($OriginalFmaxMhz -gt 0 -and $null -eq (Get-Prop $guardData 'originalFmaxMhz' $null)) {
        $guardData['originalFmaxMhz'] = [int]$OriginalFmaxMhz
    }
    if ($OriginalFmaxMhz -gt 0 -and $null -eq (Get-Prop $guardData 'fmaxClampUpperBoundMhz' $null)) {
        $cfgClampMhzG2 = [int](Get-Prop (Get-Prop $Config 'Safety' $null) 'fmaxHandoffClampMhz' 3800)
        $guardData['fmaxClampUpperBoundMhz'] = [Math]::Max(3900, $cfgClampMhzG2 + 100)
    }
    $guardData['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
    Save-JsonAtomic -Path $guardPath -Data $guardData

    $pausedSvc = $false
    $unparkedCount = 0
    if ($DryRun) {
        $pausedSvc = [bool](Get-Prop $guardData 'vcacheWasRunning' $false)
        if ($null -ne (Get-Prop $guardData 'origCpMinCoresAc' $null) -and [int]$guardData['origCpMinCoresAc'] -lt 100) { $unparkedCount++ }
        if ($null -ne (Get-Prop $guardData 'origCpMinCores1Ac' $null) -and [int]$guardData['origCpMinCores1Ac'] -lt 100) { $unparkedCount++ }
    }
    else {
        # 1. Temporarily stop amd3dvcacheSvc without changing StartType (so an abandoned reboot auto-recovers!)
        if ([bool](Get-Prop $guardData 'vcacheExisted' $false)) {
            try {
                $svcNow = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                if ($null -ne $svcNow -and [string]$svcNow.Status -eq 'Running') {
                    Stop-Service -Name 'amd3dvcacheSvc' -Force -ErrorAction Stop
                    $pausedSvc = $true
                }
            } catch {}
        }

        # 2. Prevent Windows Core Parking from parking CCD0/CCD1 (Class 0 & Class 1) mid-probe
        $targetScheme = [string](Get-Prop $guardData 'powerSchemeGuid' '')
        if ([string]::IsNullOrWhiteSpace($targetScheme)) { $targetScheme = 'SCHEME_CURRENT' }
        $changedPower = $false
        foreach ($pair in @(
            @{ Prop = 'origCpMinCoresAc';  Guid = $script:CoreParkingMinCoresGuid },
            @{ Prop = 'origCpMinCores1Ac'; Guid = $script:CoreParkingMinCores1Guid }
        )) {
            $origVal = Get-Prop $guardData $pair.Prop $null
            if ($null -ne $origVal -and [int]$origVal -lt 100) {
                try {
                    & powercfg /setacvalueindex $targetScheme SUB_PROCESSOR $pair.Guid 100 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $unparkedCount++
                        $changedPower = $true
                    }
                } catch {}
            }
        }
        if ($changedPower) {
            try { & powercfg /setactive $targetScheme 2>&1 | Out-Null } catch {}
        }
    }

    return [PSCustomObject]@{
        Active              = $true
        PausedVcacheService = [bool]$pausedSvc
        UnparkedCoreClasses = [int]$unparkedCount
        OrigCpMinCoresAc    = Get-Prop $guardData 'origCpMinCoresAc' $null
        OrigCpMinCores1Ac   = Get-Prop $guardData 'origCpMinCores1Ac' $null
        VcacheWasRunning    = [bool](Get-Prop $guardData 'vcacheWasRunning' $false)
        PowerSchemeGuid     = [string](Get-Prop $guardData 'powerSchemeGuid' '')
        GuardPath           = $guardPath
    }
}

function Restore-TuningInterferenceGuard {
    param(
        [Parameter(Mandatory)]$Config,
        [switch]$DryRun
    )
    $stateDir = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'StateDir' '')
    if ([string]::IsNullOrWhiteSpace($stateDir)) {
        return [PSCustomObject]@{ HadGuard = $false; Restored = $false; ServiceRestarted = $false; ParkingRestored = $false; FmaxRestored = $false }
    }
    $guardPath = Join-Path $stateDir 'tuning_service_guard.json'
    if (-not (Test-Path -Path $guardPath)) {
        return [PSCustomObject]@{ HadGuard = $false; Restored = $false; ServiceRestarted = $false; ParkingRestored = $false; FmaxRestored = $false }
    }

    $guardData = Read-JsonShared -Path $guardPath -AsHashtable
    if ($null -eq $guardData) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{ HadGuard = $true; Restored = $false; ServiceRestarted = $false; ParkingRestored = $false; FmaxRestored = $false }
    }

    $svcRestarted = $false
    $parkingRestored = $false
    $fmaxRestored = $false
    $anyRestoreFailure = $false

    $vcacheExisted = [bool](Get-Prop $guardData 'vcacheExisted' $false)
    $vcacheWasRunning = [bool](Get-Prop $guardData 'vcacheWasRunning' $false)
    $targetScheme = [string](Get-Prop $guardData 'powerSchemeGuid' '')
    if ([string]::IsNullOrWhiteSpace($targetScheme)) { $targetScheme = 'SCHEME_CURRENT' }
    $origCp0 = Get-Prop $guardData 'origCpMinCoresAc' $null
    $origCp1 = Get-Prop $guardData 'origCpMinCores1Ac' $null
    $origFmax = Get-Prop $guardData 'originalFmaxMhz' $null
    $cfgSafety = Get-Prop $Config 'Safety' $null
    $cfgClampMhz = [int](Get-Prop $cfgSafety 'fmaxHandoffClampMhz' 3800)
    $guardClampUpper = [int](Get-Prop $guardData 'fmaxClampUpperBoundMhz' 0)
    $clampedUpperBoundMhz = [Math]::Max(3900, [Math]::Max($cfgClampMhz + 100, $guardClampUpper))

    if ($DryRun) {
        $svcRestarted = ($vcacheExisted -and $vcacheWasRunning)
        $parkingRestored = ($null -ne $origCp0) -or ($null -ne $origCp1)
    }
    else {
        # 1. Restore Windows Core Parking (Class 0 & Class 1) to exact pre-tuning AC values
        $restoredAnyPower = $false
        if ($null -ne $origCp0) {
            try {
                $global:LASTEXITCODE = 0
                & powercfg /setacvalueindex $targetScheme SUB_PROCESSOR $script:CoreParkingMinCoresGuid ([int]$origCp0) 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    $restoredAnyPower = $true
                } else {
                    if ([int]$origCp0 -lt 100) { $anyRestoreFailure = $true }
                }
            } catch {
                if ([int]$origCp0 -lt 100) { $anyRestoreFailure = $true }
            }
        }
        if ($null -ne $origCp1) {
            try {
                $global:LASTEXITCODE = 0
                & powercfg /setacvalueindex $targetScheme SUB_PROCESSOR $script:CoreParkingMinCores1Guid ([int]$origCp1) 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    $restoredAnyPower = $true
                } else {
                    if ([int]$origCp1 -lt 100) { $anyRestoreFailure = $true }
                }
            } catch {
                if ([int]$origCp1 -lt 100) { $anyRestoreFailure = $true }
            }
        }
        if ($restoredAnyPower) {
            try {
                $activeNow = Get-ActivePowerSchemeGuid
                if ($targetScheme -eq 'SCHEME_CURRENT' -or [string]::IsNullOrWhiteSpace($activeNow) -or ($activeNow -ieq $targetScheme)) {
                    $global:LASTEXITCODE = 0
                    & powercfg /setactive $targetScheme 2>&1 | Out-Null
                }
            } catch {}
            $parkingRestored = $true
        }

        # 2. Restart/resume amd3dvcacheSvc if it was running prior to tuning (handles StartPending/Paused/StopPending cleanly)
        if ($vcacheExisted -and $vcacheWasRunning) {
            try {
                $svcNow = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                if ($null -ne $svcNow) {
                    $stStr = [string]$svcNow.Status
                    if ($stStr -eq 'StartPending' -or $stStr -eq 'ContinuePending') {
                        $svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(10))
                        $svcRestarted = $true
                    }
                    elseif ($stStr -eq 'PausePending') {
                        $svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Paused, [TimeSpan]::FromSeconds(5))
                        Resume-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                        $svcRestarted = $true
                    }
                    elseif ($stStr -eq 'Paused') {
                        Resume-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                        $svcRestarted = $true
                    }
                    elseif ($stStr -eq 'StopPending') {
                        $svcNow.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(5))
                        Start-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                        $svcRestarted = $true
                    }
                    elseif ($stStr -ne 'Running') {
                        Start-Service -Name 'amd3dvcacheSvc' -ErrorAction Stop
                        $svcRestarted = $true
                    }
                }
            } catch {
                $anyRestoreFailure = $true
            }
        }

        # 3. Safety net: if SMU FMax was left clamped (<= clampMhz + 100 MHz) after an abrupt kill, restore originalFmaxMhz
        if ($null -ne $origFmax -and [int]$origFmax -ge 4000 -and [int]$origFmax -le 8000) {
            try {
                $smuExe = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'SmuCtlExe' '')
                if (-not [string]::IsNullOrWhiteSpace($smuExe) -and (Test-Path -Path $smuExe)) {
                    $infoRaw = (& $smuExe info 2>$null | Out-String).Trim()
                    if ($LASTEXITCODE -eq 0 -and (-not [string]::IsNullOrWhiteSpace($infoRaw))) {
                        $infoObj = $infoRaw | ConvertFrom-Json -ErrorAction Stop
                        $curFmax = [int](Get-Prop (Get-Prop $infoObj 'pbo' $null) 'fmaxMhz' 0)
                        if ($curFmax -gt 0 -and $curFmax -le $clampedUpperBoundMhz -and $curFmax -lt [int]$origFmax) {
                            & $smuExe set-pbo --fmax "$([int]$origFmax)" 2>$null | Out-Null
                            if ($LASTEXITCODE -eq 0) {
                                $fmaxRestored = $true
                            } else {
                                $anyRestoreFailure = $true
                            }
                        }
                    }
                }
            } catch {}
        }
    }

    # Preserve tuning_service_guard.json on failed/unprivileged restore so an elevated retry or Restore-SystemSettings.ps1 can still recover!
    if (-not $anyRestoreFailure) {
        Remove-Item -Path $guardPath -Force -ErrorAction SilentlyContinue
    }
    return [PSCustomObject]@{
        HadGuard          = $true
        Restored          = (-not $anyRestoreFailure)
        ServiceRestarted  = [bool]$svcRestarted
        ParkingRestored   = [bool]$parkingRestored
        FmaxRestored      = [bool]$fmaxRestored
        OrigCpMinCoresAc  = $origCp0
        OrigCpMinCores1Ac = $origCp1
    }
}

function Invoke-SelfHealStaleTuningGuardIfIdle {
    param(
        [Parameter(Mandatory)]$Config,
        [switch]$DryRun
    )
    $stateDir = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'StateDir' '')
    if ([string]::IsNullOrWhiteSpace($stateDir)) { return $null }
    $guardPath = Join-Path $stateDir 'tuning_service_guard.json'
    if (-not (Test-Path -Path $guardPath)) { return $null }

    # 1. Never restore while state.json is actively RUNNING
    $stateFile = [string](Get-Prop (Get-Prop $Config 'Paths' $null) 'StateFile' (Join-Path $stateDir 'state.json'))
    if (Test-Path -Path $stateFile) {
        $stObj = Read-JsonShared -Path $stateFile
        if ($null -ne $stObj -and ([string](Get-Prop $stObj 'status' '')) -eq 'RUNNING') {
            return $null
        }
    }

    # 2. Never restore while another live PowerShell tuning PID owns active_run.json
    $hbPath = Join-Path $stateDir 'active_run.json'
    if (Test-Path -Path $hbPath) {
        $hbObj = Read-JsonShared -Path $hbPath
        if ($null -ne $hbObj) {
            $hbPid = [int](Get-Prop $hbObj 'pid' 0)
            if ($hbPid -gt 0 -and $hbPid -ne $PID) {
                $hbProc = Get-Process -Id $hbPid -ErrorAction SilentlyContinue
                if ($null -ne $hbProc -and $hbProc.ProcessName -imatch '^pwsh|^powershell') {
                    $hbDt = ConvertFrom-UtcTimestamp -Value (Get-Prop $hbObj 'updatedUtc' $null)
                    $pidReused = $false
                    if ($hbDt -gt [DateTime]::MinValue) {
                        try {
                            if ($hbProc.StartTime.ToUniversalTime() -gt $hbDt.AddSeconds(5)) {
                                $pidReused = $true
                            }
                        } catch {}
                    }
                    if (-not $pidReused) {
                        return $null
                    }
                }
            }
        }
    }

    return (Restore-TuningInterferenceGuard -Config $Config -DryRun:$DryRun)
}

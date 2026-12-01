#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-RepoRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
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

function Get-UndervoltConfig {
    param(
        [string]$ConfigPath = (Join-Path (Get-RepoRoot) 'config\config.json'),
        [ValidateSet('Quick', 'Overnight', 'FullWeek')]
        [string]$ProfileName = 'FullWeek'
    )
    if (-not (Test-Path $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }
    $raw = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $prof = $raw.profiles.$ProfileName
    if ($null -eq $prof) {
        throw "Profile '$ProfileName' not found in $ConfigPath"
    }

    $root = Get-RepoRoot
    $resolveTool = {
        param([string]$relOrAbs)
        if ([string]::IsNullOrWhiteSpace($relOrAbs)) { return $null }
        if ([System.IO.Path]::IsPathRooted($relOrAbs)) { return $relOrAbs }
        return (Join-Path $root $relOrAbs)
    }

    $smuCtl = & $resolveTool $raw.tools.smuCtlPath
    $ycDir = & $resolveTool $raw.tools.yCruncherDir
    if (-not (Test-Path (Join-Path $ycDir 'y-cruncher.exe')) -and $raw.tools.fallbackYCruncherDir) {
        $ycDir = $raw.tools.fallbackYCruncherDir
    }
    $p95Dir = & $resolveTool $raw.tools.prime95Dir
    if (-not (Test-Path (Join-Path $p95Dir 'prime95.exe')) -and $raw.tools.fallbackPrime95Dir) {
        $p95Dir = $raw.tools.fallbackPrime95Dir
    }

    return [PSCustomObject]@{
        RepoRoot    = $root
        ConfigPath  = $ConfigPath
        ProfileName = $ProfileName
        Raw         = $raw
        Safety      = $raw.safety
        PboSweep    = $raw.pboSweep
        Profile     = $prof
        Paths       = [PSCustomObject]@{
            SmuCtlExe    = $smuCtl
            YCruncherDir = $ycDir
            YCruncherExe = Join-Path $ycDir 'y-cruncher.exe'
            YCruncherBin = Join-Path $ycDir 'Binaries'
            Prime95Dir   = $p95Dir
            Prime95Exe   = Join-Path $p95Dir 'prime95.exe'
            CinebenchExe = $raw.tools.cinebenchExe
            StateDir     = Join-Path $root 'state'
            StateFile    = Join-Path $root 'state\state.json'
            LogsDir      = Join-Path $root 'logs'
            EventsLog    = Join-Path $root 'logs\events.jsonl'
            TelemetryCsv = Join-Path $root 'logs\telemetry.csv'
            WorkDir      = Join-Path $root 'work'
            ReportsDir   = Join-Path $root 'reports'
        }
    }
}

function Initialize-WorkingDirectories {
    param([Parameter(Mandatory)]$Config)
    foreach ($dir in @($Config.Paths.StateDir, $Config.Paths.LogsDir, $Config.Paths.WorkDir, $Config.Paths.ReportsDir)) {
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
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
    $tmp = "$Path.tmp.$PID"
    $json = $Data | ConvertTo-Json -Depth 14
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $fs = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $bytes = $utf8NoBom.GetBytes($json)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true) # Flush OS buffers to disk so sudden hard crash never leaves truncated JSON
    }
    finally {
        $fs.Dispose()
    }
    Move-Item -Path $tmp -Destination $Path -Force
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
    if (-not (Test-Path $csvPath)) {
        Set-Content -Path $csvPath -Value 'TimestampUtc,Phase,TestName,TargetCore,CoMap,TctlC,ReportedMhz,EffectiveMhz,StretchRatio,VcoreV' -Encoding utf8NoBOM
    }
    $row = '{0},{1},{2},{3},"{4}",{5:F2},{6:F1},{7:F1},{8:F4},{9:F4}' -f `
        ([DateTime]::UtcNow.ToString('O')), $Phase, $TestName, $TargetCore, $CoMapStr, `
        $TctlC, $ReportedMhz, $EffectiveMhz, $StretchRatio, $VcoreV
    Add-Content -Path $csvPath -Value $row -Encoding utf8NoBOM
}

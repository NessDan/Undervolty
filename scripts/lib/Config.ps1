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

function Find-CoreCyclerFallbackToolDir {
    param(
        [Parameter(Mandatory)][string[]]$RelativeSubDirs,
        [Parameter(Mandatory)][string]$ExpectedExeName
    )
    if ([string]::IsNullOrWhiteSpace($env:USERPROFILE)) { return $null }
    $downloadsDir = Join-Path $env:USERPROFILE 'Downloads'
    if (-not (Test-Path $downloadsDir)) { return $null }
    try {
        $ccDirs = @(Get-ChildItem -Path $downloadsDir -Directory -Filter 'CoreCycler*' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        foreach ($cc in $ccDirs) {
            foreach ($sub in $RelativeSubDirs) {
                $candidate = Join-Path $cc.FullName $sub
                if (Test-Path (Join-Path $candidate $ExpectedExeName)) {
                    return $candidate
                }
            }
        }
    }
    catch {
        # Best-effort scan; never fail config loading
    }
    return $null
}

function Get-UndervoltConfig {
    param(
        [string]$ConfigPath = (Join-Path (Get-RepoRoot) 'config\config.json'),
        [ValidateSet('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')]
        [string]$ProfileName = 'Standard'
    )
    if (-not (Test-Path $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }
    $raw = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $prof = Get-Prop $raw.profiles $ProfileName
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

    $smuCtl = & $resolveTool ([string](Get-Prop $raw.tools 'smuCtlPath' 'bin\SmuCtl\SmuCtl.exe'))

    # Resolve y-cruncher: vendor\y-cruncher -> configured fallback -> dynamic Downloads\CoreCycler* scan
    $ycDir = & $resolveTool ([string](Get-Prop $raw.tools 'yCruncherDir' 'vendor\y-cruncher'))
    if (-not (Test-Path (Join-Path $ycDir 'y-cruncher.exe'))) {
        $fbYc = [string](Get-Prop $raw.tools 'fallbackYCruncherDir' '')
        if (-not [string]::IsNullOrWhiteSpace($fbYc) -and (Test-Path (Join-Path $fbYc 'y-cruncher.exe'))) {
            $ycDir = $fbYc
        }
        else {
            $autoYc = Find-CoreCyclerFallbackToolDir -RelativeSubDirs @('test_programs\y-cruncher', 'y-cruncher') -ExpectedExeName 'y-cruncher.exe'
            if ($autoYc) { $ycDir = $autoYc }
        }
    }

    # Resolve Prime95: vendor\prime95 -> configured fallback -> dynamic Downloads\CoreCycler* scan
    $p95Dir = & $resolveTool ([string](Get-Prop $raw.tools 'prime95Dir' 'vendor\prime95'))
    if (-not (Test-Path (Join-Path $p95Dir 'prime95.exe'))) {
        $fbP95 = [string](Get-Prop $raw.tools 'fallbackPrime95Dir' '')
        if (-not [string]::IsNullOrWhiteSpace($fbP95) -and (Test-Path (Join-Path $fbP95 'prime95.exe'))) {
            $p95Dir = $fbP95
        }
        else {
            $autoP95 = Find-CoreCyclerFallbackToolDir -RelativeSubDirs @('test_programs\p95', 'test_programs\prime95', 'p95', 'prime95') -ExpectedExeName 'prime95.exe'
            if ($autoP95) { $p95Dir = $autoP95 }
        }
    }

    $effectiveSafetyBufferCo = [int](Get-Prop $prof 'safetyBufferCo' ([int](Get-Prop $raw.safety 'safetyBufferCo' 1)))
    $includeCinebench = [bool](Get-Prop $prof 'includeCinebench' $false)

    return [PSCustomObject]@{
        RepoRoot                = $root
        ConfigPath              = $ConfigPath
        ProfileName             = $ProfileName
        EffectiveSafetyBufferCo = $effectiveSafetyBufferCo
        IncludeCinebench        = $includeCinebench
        Raw                     = $raw
        Safety                  = $raw.safety
        PboSweep                = $raw.pboSweep
        Profile                 = $prof
        Paths                   = [PSCustomObject]@{
            SmuCtlExe    = $smuCtl
            YCruncherDir = $ycDir
            YCruncherExe = Join-Path $ycDir 'y-cruncher.exe'
            YCruncherBin = Join-Path $ycDir 'Binaries'
            Prime95Dir   = $p95Dir
            Prime95Exe   = Join-Path $p95Dir 'prime95.exe'
            CinebenchExe = [string](Get-Prop $raw.tools 'cinebenchExe' '')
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
    # Retry atomic NTFS overwrite to survive transient reader handles (e.g., Web UI 2.5s poll)
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            [System.IO.File]::Move($tmp, $Path, $true)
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

function Resolve-PwshExecutable {
    $stdPath = 'C:\Program Files\PowerShell\7\pwsh.exe'
    if (Test-Path -Path $stdPath) { return $stdPath }
    $cmd = Get-Command -Name 'pwsh' -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
        return $cmd.Source
    }
    return 'pwsh.exe'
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

function Set-ActiveRunHeartbeat {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ProfileName = '',
        [string]$Stage = 'Running'
    )
    try {
        $hbPath = Join-Path $Config.Paths.StateDir 'active_run.json'
        $data = [ordered]@{
            pid         = $PID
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
                if ($hbPid -gt 0) {
                    $proc = Get-Process -Id $hbPid -ErrorAction SilentlyContinue
                    if ($null -ne $proc -and $proc.ProcessName -imatch '^pwsh|^powershell') {
                        return [PSCustomObject]@{
                            IsActive    = $true
                            Pids        = @($hbPid)
                            ProfileName = [string](Get-Prop $hb 'profileName' '')
                            Stage       = [string](Get-Prop $hb 'stage' 'Running')
                            Source      = 'heartbeat'
                        }
                    }
                }
            }
        } catch {}
    }

    # Layer 2: Win32_Process CommandLine scan (works when same elevation or Admin/SYSTEM)
    try {
        $wmiProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $cmd = [string](Get-Prop $_ 'CommandLine' '')
                $cmd -like '*Start-OverclockFinder.ps1*' -and ([int]$_.ProcessId -ne $PID)
            })
        if ($wmiProcs.Count -gt 0) {
            return [PSCustomObject]@{
                IsActive    = $true
                Pids        = @($wmiProcs | ForEach-Object { [int]$_.ProcessId })
                ProfileName = ''
                Stage       = ''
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
                            ProfileName = [string](Get-Prop $stObj 'profileName' '')
                            Stage       = [string](Get-Prop $stObj 'currentPhase' 'Running')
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
        ProfileName = ''
        Stage       = ''
        Source      = 'none'
    }
}

<#
.SYNOPSIS
    Windows PowerShell 5.1 compatible first-run PowerShell 7 (pwsh.exe) bootstrapper for Undervolty.
.DESCRIPTION
    Out-of-the-box Windows 10/11 ships only with Windows PowerShell 5.1 (powershell.exe), not PowerShell 7 (pwsh.exe).
    When Undervolty.exe needs to run an elevated PowerShell 7 script on a fresh PC where pwsh.exe is not installed yet,
    it launches this script elevated under built-in Windows PowerShell 5.1. This script:
      1. Checks for an installed Win32 PowerShell 7 executable.
      2. If missing, downloads and silently installs the official Microsoft-signed PowerShell 7 MSI
         (with Authenticode verification and winget fallback) in this same single UAC prompt.
      3. Best-effort starts the background LAN Web Dashboard on port 8484 if not already listening.
      4. Chains directly into the requested pwsh.exe command verbatim, preserving quotes, paths, and exit code.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$FullPwshArgsB64 = '',
    [string]$TargetEncodedCommand = '',
    [switch]$KeepOpen,
    [switch]$Quiet,
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2 is enabled in Windows PowerShell 5.1 (.NET Framework 4.x default can omit TLS 1.2)
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

function Write-BootstrapLog {
    param([string]$Message)
    try {
        $baseDir = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            Join-Path $env:LOCALAPPDATA 'Undervolty\logs'
        } else {
            Join-Path ([System.IO.Path]::GetTempPath()) 'Undervolty'
        }
        if (-not (Test-Path -LiteralPath $baseDir)) {
            New-Item -ItemType Directory -Force -Path $baseDir | Out-Null
        }
        $logFile = Join-Path $baseDir 'bootstrap_pwsh7.log'
        $line = "[{0}] {1}" -f ([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ssZ')), $Message
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($logFile, $line + [Environment]::NewLine, $utf8NoBom)
    } catch {}
}

function Write-StatusLine {
    param(
        [string]$Message,
        [ConsoleColor]$Color = [ConsoleColor]::Cyan
    )
    Write-BootstrapLog -Message $Message
    if (-not $Quiet) {
        try { Write-Host $Message -ForegroundColor $Color } catch {}
    }
}

function Test-ValidPwshFile {
    param([string]$CandidatePath)
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) { return $false }
    if ($CandidatePath -imatch '\\WindowsApps\\') { return $false }
    try {
        if (-not [System.IO.File]::Exists($CandidatePath)) { return $false }
        $fi = New-Object System.IO.FileInfo($CandidatePath)
        return ($fi.Length -gt 0)
    } catch {
        return $false
    }
}

function Find-InstalledWin32Pwsh {
    $candidates = New-Object 'System.Collections.Generic.List[string]'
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
            $subKeys = @(Get-ChildItem -LiteralPath $regRoot -ErrorAction SilentlyContinue)
            foreach ($sk in $subKeys) {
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
        if (Test-ValidPwshFile -CandidatePath $c) {
            return $c
        }
    }

    try {
        $cmd = Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            if (Test-ValidPwshFile -CandidatePath $cmd.Source) {
                return $cmd.Source
            }
        }
    } catch {}

    return ''
}

function Decode-Utf16Base64 {
    param([string]$Base64Text)
    if ([string]::IsNullOrWhiteSpace($Base64Text)) { return '' }
    $bytes = [System.Convert]::FromBase64String($Base64Text.Trim())
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}

function Test-LocalPortListening {
    param([int]$Port = 8484, [int]$TimeoutMs = 150)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tcp.BeginConnect('127.0.0.1', $Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $tcp.EndConnect($ar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        try { $tcp.Close() } catch {}
    }
}

function Install-PowerShell7Msi {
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
            } finally {
                $resp.Dispose()
            }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($msiUrl)) {
        $msiUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.5.0/PowerShell-7.5.0-win-x64.msi'
    }

    $tempMsi = Join-Path ([System.IO.Path]::GetTempPath()) ("Undervolty-PowerShell7-win-x64-$PID.msi")
    try {
        if (Test-Path -LiteralPath $tempMsi) {
            Remove-Item -LiteralPath $tempMsi -Force -ErrorAction SilentlyContinue
        }

        Write-StatusLine -Message "[Undervolty First-Run] Downloading official Microsoft PowerShell 7 MSI..." -Color ([ConsoleColor]::Yellow)
        $dlOk = $false
        try {
            Invoke-WebRequest -Uri $msiUrl -OutFile $tempMsi -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
            if ((Test-Path -LiteralPath $tempMsi) -and (Get-Item -LiteralPath $tempMsi).Length -gt 50000000) {
                $dlOk = $true
            }
        } catch {
            $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
            if (Test-Path -LiteralPath $curlExe) {
                & $curlExe -fsSL --max-time 120 -o $tempMsi $msiUrl 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tempMsi) -and (Get-Item -LiteralPath $tempMsi).Length -gt 50000000) {
                    $dlOk = $true
                }
            }
        }

        if ($dlOk) {
            $sig = Get-AuthenticodeSignature -FilePath $tempMsi -ErrorAction SilentlyContinue
            if ($null -ne $sig -and $sig.Status -eq 'Valid') {
                Write-StatusLine -Message "[Undervolty First-Run] Signature verified — installing PowerShell 7 silently..." -Color ([ConsoleColor]::Yellow)
                $mProc = Start-Process -FilePath 'msiexec.exe' `
                    -ArgumentList @('/i', "`"$tempMsi`"", '/qn', '/norestart', 'ADD_EXPLORER_CONTEXT_MENU_OPENPOWERSHELL=0', 'ENABLE_PSREMOTING=0', 'REGISTER_MANIFEST=1') `
                    -Wait -PassThru -ErrorAction Stop
                if ($mProc.ExitCode -eq 0 -or $mProc.ExitCode -eq 3010) {
                    $found = Find-InstalledWin32Pwsh
                    if (-not [string]::IsNullOrWhiteSpace($found)) {
                        return $found
                    }
                }
                Write-BootstrapLog -Message "msiexec exited with code $($mProc.ExitCode)"
            } else {
                Write-BootstrapLog -Message "Downloaded PowerShell 7 MSI failed Authenticode verification."
            }
        }
    } catch {
        Write-BootstrapLog -Message ("MSI download/install error: " + $_.Exception.Message)
    } finally {
        if (Test-Path -LiteralPath $tempMsi) {
            Remove-Item -LiteralPath $tempMsi -Force -ErrorAction SilentlyContinue
        }
    }

    # Secondary fallback: winget
    try {
        $wingetCmd = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
        if ($null -ne $wingetCmd) {
            Write-StatusLine -Message "[Undervolty First-Run] Trying winget fallback for Microsoft.PowerShell..." -Color ([ConsoleColor]::Yellow)
            & winget install --id Microsoft.PowerShell --source winget -e --force --silent --accept-source-agreements --accept-package-agreements 2>&1 | Out-Null
            $foundW = Find-InstalledWin32Pwsh
            if (-not [string]::IsNullOrWhiteSpace($foundW)) {
                return $foundW
            }
        }
    } catch {
        Write-BootstrapLog -Message ("winget fallback error: " + $_.Exception.Message)
    }

    return ''
}

if ($SelfTest) {
    $sampleArgs = '-NoProfile -ExecutionPolicy Bypass -File "C:\Users\Test User\Undervolty\scripts\Start-OverclockFinder.ps1" -Profile Standard -SkipBootGrace'
    $sampleB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($sampleArgs))
    $decoded = Decode-Utf16Base64 -Base64Text $sampleB64
    if ($decoded -cne $sampleArgs) {
        Write-Error "Base64 UTF-16LE roundtrip mismatch."
        exit 2
    }
    $null = Find-InstalledWin32Pwsh
    Write-Output 'BOOTSTRAP_SELFTEST_OK'
    exit 0
}

$workDir = if (-not [string]::IsNullOrWhiteSpace($RepoRoot) -and (Test-Path -LiteralPath $RepoRoot)) {
    $RepoRoot
} else {
    Split-Path -Parent $PSScriptRoot
}

$pwshExe = Find-InstalledWin32Pwsh
if ([string]::IsNullOrWhiteSpace($pwshExe)) {
    Write-StatusLine -Message "[Undervolty First-Run] Fresh Windows 11 detected — installing official Microsoft PowerShell 7 (one-time setup, ~20s)..." -Color ([ConsoleColor]::Cyan)
    $pwshExe = Install-PowerShell7Msi
    if ([string]::IsNullOrWhiteSpace($pwshExe)) {
        Write-StatusLine -Message "[ERROR] Undervolty could not automatically install PowerShell 7 (check internet connection)." -Color ([ConsoleColor]::Red)
        Write-StatusLine -Message "        Install it manually via: winget install --id Microsoft.PowerShell -e" -Color ([ConsoleColor]::Yellow)
        Write-StatusLine -Message "        Or download MSI: https://github.com/PowerShell/PowerShell/releases/latest" -Color ([ConsoleColor]::Yellow)
        if ($KeepOpen -and (-not $Quiet)) {
            try { $null = Read-Host 'Press Enter to close' } catch {}
        }
        exit 91
    }
    Write-StatusLine -Message "[OK] PowerShell 7 installed cleanly ($pwshExe) — continuing automatically..." -Color ([ConsoleColor]::Green)
}

# Best-effort start background Web Dashboard so phone QR codes and charts come online right away
try {
    $webScript = Join-Path $workDir 'scripts\Start-WebDashboard.ps1'
    if ((Test-Path -LiteralPath $webScript) -and (-not (Test-LocalPortListening -Port 8484 -TimeoutMs 120))) {
        $bgArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$webScript`" -Port 8484 -NoBrowser"
        Start-Process -FilePath $pwshExe -ArgumentList $bgArgs -WorkingDirectory $workDir -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
    }
} catch {}

$forwardArgs = ''
if (-not [string]::IsNullOrWhiteSpace($TargetEncodedCommand)) {
    $forwardArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + $TargetEncodedCommand.Trim()
} elseif (-not [string]::IsNullOrWhiteSpace($FullPwshArgsB64)) {
    $forwardArgs = Decode-Utf16Base64 -Base64Text $FullPwshArgsB64
} else {
    exit 0
}

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $pwshExe
$psi.Arguments = $forwardArgs
$psi.WorkingDirectory = $workDir
$psi.UseShellExecute = $false

$proc = [System.Diagnostics.Process]::Start($psi)
if ($null -eq $proc) {
    Write-BootstrapLog -Message "Failed to start $pwshExe"
    exit 92
}
$proc.WaitForExit()
exit $proc.ExitCode

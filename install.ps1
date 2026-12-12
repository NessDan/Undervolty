<#
.SYNOPSIS
    One-line web installer for Undervolty (AMD Ryzen AM5 Per-Core Curve Optimizer & Startup Guard).
.EXAMPLE
    irm https://raw.githubusercontent.com/NessDan/Undervolty/main/install.ps1 | iex
#>
$ErrorActionPreference = 'Stop'
$prevProgressPreference = $ProgressPreference
$ProgressPreference = 'SilentlyContinue'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}
catch {
    # Ignore if ServicePointManager is restricted or TLS 1.2+ is already managed by the OS
}

$releaseBase = 'https://github.com/NessDan/Undervolty/releases/latest/download'
$msiUrl   = "$releaseBase/Undervolty-Setup.msi"
$sumsUrl  = "$releaseBase/SHA256SUMS.txt"

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-webinstall-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$msiPath  = Join-Path $tmpDir 'Undervolty-Setup.msi'
$sumsPath = Join-Path $tmpDir 'SHA256SUMS.txt'

try {
    Write-Host "=== Undervolty Windows Installer (MSI) ===" -ForegroundColor Cyan
    Write-Host "Downloading latest Undervolty-Setup.msi from GitHub Releases..." -ForegroundColor Yellow
    Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing

    try {
        Invoke-WebRequest -Uri $sumsUrl -OutFile $sumsPath -UseBasicParsing
        $expectedLine = Get-Content -Path $sumsPath | Where-Object { $_ -match '\s+Undervolty-Setup\.msi\s*$' } | Select-Object -First 1
        if ($expectedLine -and ($expectedLine -match '^([0-9a-fA-F]{64})\s+')) {
            $expectedHash = $Matches[1].ToLowerInvariant()
            $actualHash = (Get-FileHash -Path $msiPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) {
                throw "SHA-256 verification failed for Undervolty-Setup.msi! Expected $expectedHash, got $actualHash."
            }
            Write-Host "[OK] SHA-256 verified ($($actualHash.Substring(0, 12))...)." -ForegroundColor Green
        }
    }
    catch {
        if ($_.Exception.Message -match 'SHA-256 verification failed') { throw }
        Write-Warning "Could not fetch SHA256SUMS.txt ($($_.Exception.Message)); continuing with downloaded MSI."
    }

    # Best-effort stop any running Undervolty tray process so silent MSI upgrades never prompt for reboot
    $runningUndervolty = @(Get-Process -Name 'Undervolty' -ErrorAction SilentlyContinue)
    if ($runningUndervolty.Count -gt 0) {
        Write-Host "Stopping running Undervolty tray process before installation..." -ForegroundColor Yellow
        Stop-Process -Name 'Undervolty' -ErrorAction SilentlyContinue
        $stopDeadline = [DateTime]::UtcNow.AddSeconds(3)
        while ([DateTime]::UtcNow -lt $stopDeadline) {
            if (@(Get-Process -Name 'Undervolty' -ErrorAction SilentlyContinue).Count -eq 0) { break }
            Start-Sleep -Milliseconds 150
        }
    }

    $msiArgs = @('/i', "`"$msiPath`"")
    if ($env:UNDERVOLTY_SILENT -eq '1') {
        $msiArgs += '/qn'
        $msiArgs += '/norestart'
    }
    Write-Host "Launching Windows Installer (msiexec.exe)..." -ForegroundColor Green
    $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru
    if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 1602 -and $proc.ExitCode -ne 3010) {
        throw "Windows Installer exited with code $($proc.ExitCode)."
    }

    $installedExe = Join-Path $env:LOCALAPPDATA 'Programs\Undervolty\bin\Undervolty\Undervolty.exe'
    if ($proc.ExitCode -eq 0 -and (Test-Path -Path $installedExe)) {
        Write-Host "[OK] Undervolty installed cleanly! Opening Control Center..." -ForegroundColor Green
        if ($env:UNDERVOLTY_SILENT -ne '1') {
            Start-Process -FilePath $installedExe -ArgumentList '--open' -WorkingDirectory (Join-Path $env:LOCALAPPDATA 'Programs\Undervolty') | Out-Null
        }
    }
}
finally {
    $ProgressPreference = $prevProgressPreference
    Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

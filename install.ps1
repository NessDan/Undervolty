<#
.SYNOPSIS
    One-line web installer for Undervolty (AMD Ryzen AM5 Per-Core Curve Optimizer & Startup Guard).
.EXAMPLE
    irm https://raw.githubusercontent.com/NessDan/Undervolty/main/install.ps1 | iex
#>
$ErrorActionPreference = 'Stop'

$releaseBase = 'https://github.com/NessDan/Undervolty/releases/latest/download'
$setupUrl = "$releaseBase/Undervolty-Setup.exe"
$sumsUrl  = "$releaseBase/SHA256SUMS.txt"

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-webinstall-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$setupPath = Join-Path $tmpDir 'Undervolty-Setup.exe'
$sumsPath  = Join-Path $tmpDir 'SHA256SUMS.txt'

try {
    Write-Host "=== Undervolty Windows Installer ===" -ForegroundColor Cyan
    Write-Host "Downloading latest Undervolty-Setup.exe from GitHub Releases..." -ForegroundColor Yellow
    Invoke-WebRequest -Uri $setupUrl -OutFile $setupPath -UseBasicParsing

    try {
        Invoke-WebRequest -Uri $sumsUrl -OutFile $sumsPath -UseBasicParsing
        $expectedLine = Get-Content -Path $sumsPath | Where-Object { $_ -match '\s+Undervolty-Setup\.exe\s*$' } | Select-Object -First 1
        if ($expectedLine -and ($expectedLine -match '^([0-9a-fA-F]{64})\s+')) {
            $expectedHash = $Matches[1].ToLowerInvariant()
            $actualHash = (Get-FileHash -Path $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) {
                throw "SHA-256 verification failed for Undervolty-Setup.exe! Expected $expectedHash, got $actualHash."
            }
            Write-Host "[OK] SHA-256 verified ($($actualHash.Substring(0, 12))...)." -ForegroundColor Green
        }
    }
    catch {
        if ($_.Exception.Message -match 'SHA-256 verification failed') { throw }
        Write-Warning "Could not fetch SHA256SUMS.txt ($($_.Exception.Message)); continuing with downloaded installer."
    }

    $argList = @()
    if ($env:UNDERVOLTY_SILENT -eq '1') {
        $argList += '--silent'
    }
    Write-Host "Launching Undervolty-Setup.exe..." -ForegroundColor Green
    if ($argList.Count -gt 0) {
        Start-Process -FilePath $setupPath -ArgumentList $argList -Wait
    }
    else {
        Start-Process -FilePath $setupPath -Wait
    }
}
finally {
    Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

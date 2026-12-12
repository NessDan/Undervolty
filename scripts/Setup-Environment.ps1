#Requires -Version 7.0
<#
.SYNOPSIS
    One-time elevated environment setup for Undervolty on AMD Ryzen AM5 (Zen 4 / Zen 5).
.DESCRIPTION
    1. Installs PawnIO signed kernel driver (via winget or official GitHub release).
    2. Downloads ZenStates-Core source and builds bin\SmuCtl\SmuCtl.exe (.NET 10 Release).
    3. Stages y-cruncher & Prime95 into vendor\ (auto-downloading standalone 7-Zip 7zr.exe if needed!).
    4. Creates a Windows System Restore Point before any overclocking.
    5. Saves current power/update settings and configures unattended crash-reboot & S3 sleep protection.
    6. Registers the Zero-AutoLogon NT AUTHORITY\SYSTEM AtStartup Scheduled Task 'Undervolty-Resume'.
    7. Runs SmuCtl.exe selftest --safe-write to verify hardware SMU control & readback.
    8. Runs Pre-Flight AM5 System Doctor (Test-SystemDoctor.ps1) and displays next steps.
#>
[CmdletBinding()]
param(
    [ValidateSet('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')]
    [string]$Profile = 'Standard',
    [switch]$SkipRestorePoint,
    [switch]$SkipStartupTask,
    [switch]$SkipPawnIO,
    [switch]$ForceRebuild,
    [switch]$AutoElevate,
    [switch]$AutoBootstrap
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    if ($AutoElevate) {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Profile', $Profile)
        if ($SkipRestorePoint) { $argList += '-SkipRestorePoint' }
        if ($SkipStartupTask) { $argList += '-SkipStartupTask' }
        if ($SkipPawnIO) { $argList += '-SkipPawnIO' }
        if ($ForceRebuild) { $argList += '-ForceRebuild' }
        Write-Host "Requesting Administrator elevation (UAC)..." -ForegroundColor Yellow
        Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argList -Verb RunAs -Wait
        exit 0
    }
    throw "Setup-Environment.ps1 requires Administrator privileges. Re-run in an elevated terminal or pass -AutoElevate."
}

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
$cfg = Get-UndervoltConfig -ProfileName $Profile
Initialize-WorkingDirectories -Config $cfg
$root = $cfg.RepoRoot
$vendorRoot = $cfg.Paths.VendorDir

function Resolve-SevenZipExecutable {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$VendorRoot = ''
    )
    if ([string]::IsNullOrWhiteSpace($VendorRoot)) {
        $VendorRoot = Join-Path $RepoRoot 'vendor'
    }

    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe',
        (Join-Path $VendorRoot '7zip\7zr.exe'),
        (Join-Path $RepoRoot 'vendor\7zip\7zr.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -Path $c) { return $c }
    }

    foreach ($cmdName in @('7z', '7zr')) {
        $cmd = Get-Command -Name $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            return $cmd.Source
        }
    }

    # Auto-download standalone official 7zr.exe into vendor\7zip\7zr.exe (atomic .part download + size check)
    $localDir = Join-Path $VendorRoot '7zip'
    $localExe = Join-Path $localDir '7zr.exe'
    $localPart = "$localExe.part"
    New-Item -ItemType Directory -Force -Path $localDir | Out-Null
    try {
        Write-Host "7-Zip not found — auto-downloading official standalone 7zr.exe..." -ForegroundColor Yellow
        Remove-Item -Path $localPart -Force -ErrorAction SilentlyContinue
        Invoke-WebRequest -Uri 'https://www.7-zip.org/a/7zr.exe' -OutFile $localPart -UseBasicParsing
        if ((Test-Path -Path $localPart) -and (Get-Item -Path $localPart).Length -ge 50000) {
            Move-Item -Path $localPart -Destination $localExe -Force
            Write-Host "[OK] Downloaded standalone 7zr.exe to $localExe" -ForegroundColor Green
            return $localExe
        }
        Remove-Item -Path $localPart -Force -ErrorAction SilentlyContinue
        Write-Warning "Downloaded 7zr.exe was smaller than expected (possible proxy/antivirus block); trying winget 7zip.7zip..."
    }
    catch {
        Remove-Item -Path $localPart -Force -ErrorAction SilentlyContinue
        Write-Warning "Direct download of 7zr.exe failed ($($_.Exception.Message)); trying winget 7zip.7zip..."
    }

    # Fallback: install 7-Zip via winget if available
    $winget = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
    if ($null -ne $winget) {
        & winget install --id 7zip.7zip -e --accept-source-agreements --accept-package-agreements
        if (Test-Path 'C:\Program Files\7-Zip\7z.exe') { return 'C:\Program Files\7-Zip\7z.exe' }
        if (Test-Path 'C:\Program Files (x86)\7-Zip\7z.exe') { return 'C:\Program Files (x86)\7-Zip\7z.exe' }
    }

    throw "Unable to locate or download 7-Zip (7z.exe / 7zr.exe). Install 7-Zip via 'winget install --id 7zip.7zip -e' and re-run setup."
}

function Find-LocalCoreCyclerProgramDir {
    param(
        [Parameter(Mandatory)][string]$SubFolder,
        [Parameter(Mandatory)][string]$ExeName,
        [string]$ConfiguredFallback = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredFallback) -and (Test-Path (Join-Path $ConfiguredFallback $ExeName))) {
        return $ConfiguredFallback
    }
    $dlDir = Join-Path $env:USERPROFILE 'Downloads'
    if (Test-Path $dlDir) {
        $ccFolders = @(Get-ChildItem -Path $dlDir -Directory -Filter 'CoreCycler*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        foreach ($folder in $ccFolders) {
            $candidate = Join-Path $folder.FullName "test_programs\$SubFolder"
            if (Test-Path (Join-Path $candidate $ExeName)) {
                return $candidate
            }
        }
    }
    return ''
}

function Install-ZenStatesCoreSource {
    param(
        [Parameter(Mandatory)][string]$DestinationDir,
        [Parameter(Mandatory)][string]$CommitSha,
        [string]$LocalZipOverride = ''
    )
    if ($CommitSha -notmatch '^[0-9a-fA-F]{40}$') {
        throw "ZenStates-Core CommitSha must be a full 40-character hexadecimal SHA-1 (got '$CommitSha'); GitHub rejects abbreviated short SHAs."
    }
    $shaLower = $CommitSha.ToLowerInvariant()
    $shortSha = $shaLower.Substring(0, 7)

    if (Test-Path -Path $DestinationDir) {
        Remove-Item -Path $DestinationDir -Recurse -Force
    }

    # Primary method: Zero-git HTTPS GitHub commit ZIP archive (works on every Windows 10/11 PC without Git installed!)
    $stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-zs-$PID-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
    try {
        $zipFile = if (-not [string]::IsNullOrWhiteSpace($LocalZipOverride)) {
            $LocalZipOverride
        } else {
            $dlZip = Join-Path $stageRoot "ZenStates-Core-$shortSha.zip"
            $zipUrl = "https://github.com/irusanov/ZenStates-Core/archive/$shaLower.zip"
            Write-Host "[2/8] Downloading ZenStates-Core source ($shortSha, native net8.0-windows pure PawnIO)..." -ForegroundColor Yellow
            $dlOk = $false
            try {
                Invoke-WebRequest -Uri $zipUrl -OutFile $dlZip -UseBasicParsing
                if ((Test-Path -Path $dlZip) -and (Get-Item -Path $dlZip).Length -gt 50000) { $dlOk = $true }
            } catch {
                $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
                if (Test-Path -Path $curlExe) {
                    & $curlExe -fsSL -o $dlZip $zipUrl
                    if ($LASTEXITCODE -eq 0 -and (Test-Path -Path $dlZip) -and (Get-Item -Path $dlZip).Length -gt 50000) { $dlOk = $true }
                }
            }
            if ($dlOk) { $dlZip } else { '' }
        }

        if (-not [string]::IsNullOrWhiteSpace($zipFile) -and (Test-Path -Path $zipFile)) {
            $extDir = Join-Path $stageRoot 'extracted'
            Expand-Archive -Path $zipFile -DestinationPath $extDir -Force
            $foundCsproj = Get-ChildItem -Path $extDir -Filter 'ZenStates-Core.csproj' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $foundCsproj) {
                $parentDir = Split-Path -Parent $DestinationDir
                if (-not (Test-Path -Path $parentDir)) { New-Item -ItemType Directory -Force -Path $parentDir | Out-Null }
                Move-Item -Path $foundCsproj.Directory.FullName -Destination $DestinationDir -Force
                if (Test-Path -Path (Join-Path $DestinationDir 'ZenStates-Core.csproj')) {
                    return
                }
            }
        }
    }
    finally {
        Remove-Item -Path $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Fallback method: git fetch using the FULL 40-character commit SHA (GitHub upload-pack accepts full 40-hex SHAs)
    $gitCmd = Get-Command -Name 'git' -ErrorAction SilentlyContinue
    if ($null -ne $gitCmd) {
        Write-Host "[2/8] Fetching ZenStates-Core via git ($shortSha)..." -ForegroundColor Yellow
        if (Test-Path -Path $DestinationDir) { Remove-Item -Path $DestinationDir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $DestinationDir | Out-Null
        & git -C $DestinationDir init | Out-Null
        & git -C $DestinationDir remote add origin https://github.com/irusanov/ZenStates-Core.git
        & git -C $DestinationDir fetch --depth 1 origin $shaLower
        if ($LASTEXITCODE -eq 0) {
            & git -C $DestinationDir checkout FETCH_HEAD | Out-Null
            if (Test-Path -Path (Join-Path $DestinationDir 'ZenStates-Core.csproj')) {
                return
            }
        }
    }

    throw "Failed to download ZenStates-Core source ($shaLower) via GitHub HTTPS ZIP or git. Check your internet connection and re-run setup."
}

function Install-PrebuiltSmuCtlRelease {
    param(
        [Parameter(Mandatory)][string]$DestinationDir,
        [string]$ReleaseUrl = 'https://github.com/NessDan/Undervolty/releases/latest/download/SmuCtl-win-x64.zip',
        [string]$LocalZipOverride = ''
    )
    $stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) "undervolty-smuctl-rel-$PID-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
    try {
        $zipFile = ''
        $minBytes = 100000
        if (-not [string]::IsNullOrWhiteSpace($LocalZipOverride)) {
            $zipFile = $LocalZipOverride
            $minBytes = 16
        }
        else {
            $dlZip = Join-Path $stageRoot 'SmuCtl-win-x64.zip'
            Write-Host "[2/8] Checking prebuilt GitHub Release SmuCtl-win-x64.zip (skips .NET SDK download when available)..." -ForegroundColor Yellow
            $dlOk = $false
            try {
                Invoke-WebRequest -Uri $ReleaseUrl -OutFile $dlZip -UseBasicParsing -TimeoutSec 25 -ErrorAction Stop
                if ((Test-Path -Path $dlZip) -and (Get-Item -Path $dlZip).Length -gt $minBytes) { $dlOk = $true }
            }
            catch {
                $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
                if (Test-Path -Path $curlExe) {
                    try {
                        & $curlExe -fsSL --max-time 25 -o $dlZip $ReleaseUrl 2>$null
                        if ($LASTEXITCODE -eq 0 -and (Test-Path -Path $dlZip) -and (Get-Item -Path $dlZip).Length -gt $minBytes) { $dlOk = $true }
                    } catch {}
                }
            }
            if ($dlOk) { $zipFile = $dlZip }
        }

        if (-not [string]::IsNullOrWhiteSpace($zipFile) -and (Test-Path -Path $zipFile)) {
            $extDir = Join-Path $stageRoot 'extracted'
            Expand-Archive -Path $zipFile -DestinationPath $extDir -Force
            $foundExe = Get-ChildItem -Path $extDir -Filter 'SmuCtl.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $foundExe) {
                New-Item -ItemType Directory -Force -Path $DestinationDir | Out-Null
                Copy-Item -Path (Join-Path $foundExe.Directory.FullName '*') -Destination $DestinationDir -Recurse -Force
                $destExe = Join-Path $DestinationDir 'SmuCtl.exe'
                if ((Test-Path -Path $destExe) -and (Get-Item -Path $destExe).Length -ge $minBytes) {
                    return $true
                }
            }
        }
    }
    catch {}
    finally {
        Remove-Item -Path $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $false
}

function Resolve-DotnetSdkTfm {
    $dotnetDir = Join-Path $env:ProgramFiles 'dotnet'
    $dotnetExe = Join-Path $dotnetDir 'dotnet.exe'
    $dotnetCmd = Get-Command -Name 'dotnet' -ErrorAction SilentlyContinue
    if ($null -eq $dotnetCmd -and (Test-Path -Path $dotnetExe)) {
        $env:Path = "$dotnetDir;$env:Path"
        $dotnetCmd = Get-Command -Name 'dotnet' -ErrorAction SilentlyContinue
    }
    if ($null -eq $dotnetCmd) { return '' }

    try {
        $sdkOut = (& dotnet --list-sdks 2>&1 | Out-String)
        if ($sdkOut -match '(?m)^10\.') { return 'net10.0-windows' }
        if ($sdkOut -match '(?m)^9\.')  { return 'net9.0-windows' }
        if ($sdkOut -match '(?m)^8\.')  { return 'net8.0-windows' }
    } catch {}
    return ''
}

Write-Host "=== Undervolty AM5 Environment Setup (Profile: $Profile) ===" -ForegroundColor Cyan

# 1. Install PawnIO signed kernel driver
if (-not $SkipPawnIO) {
    $pawnSvc = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pawnSvc) {
        if ($pawnSvc.State -ne 'Running') {
            Write-Host "[1/8] PawnIO driver is installed (State=$($pawnSvc.State)) — starting service..." -ForegroundColor Yellow
            try { Start-Service -Name 'PawnIO' -ErrorAction Stop } catch { & sc.exe start PawnIO 2>&1 | Out-Null }
            $pawnSvc = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if ($pawnSvc -and $pawnSvc.State -eq 'Running') {
            Write-Host "[1/8] PawnIO driver installed and running (State=Running)." -ForegroundColor Green
        } else {
            Write-Warning "PawnIO driver is installed but State=$(if ($pawnSvc) { $pawnSvc.State } else { 'Unknown' }). A reboot may be required before SMU access succeeds."
        }
    }
    else {
        Write-Host "[1/8] Installing PawnIO signed driver..." -ForegroundColor Yellow
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        $installed = $false
        if ($winget) {
            & winget install --id namazso.PawnIO -e --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -eq 0) { $installed = $true }
        }
        if (-not $installed) {
            $tmpDir = Join-Path $vendorRoot 'PawnIO'
            New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
            $setupExe = Join-Path $tmpDir 'PawnIO_setup.exe'
            $setupPart = "$setupExe.part"
            Write-Host "Downloading PawnIO_setup.exe from GitHub..." -ForegroundColor Yellow
            Remove-Item -Path $setupPart -Force -ErrorAction SilentlyContinue
            Invoke-WebRequest -Uri 'https://github.com/namazso/PawnIO.Setup/releases/latest/download/PawnIO_setup.exe' -OutFile $setupPart -UseBasicParsing
            if (-not (Test-Path -Path $setupPart) -or (Get-Item -Path $setupPart).Length -lt 50000) {
                Remove-Item -Path $setupPart -Force -ErrorAction SilentlyContinue
                throw "Downloaded PawnIO_setup.exe was incomplete or blocked by antivirus. Download PawnIO manually from https://github.com/namazso/PawnIO.Setup/releases and re-run setup."
            }
            Move-Item -Path $setupPart -Destination $setupExe -Force
            $pawnProc = Start-Process -FilePath $setupExe -ArgumentList '-install', '-silent' -Wait -PassThru
            if ($null -ne $pawnProc -and $pawnProc.ExitCode -ne 0) {
                Write-Warning "PawnIO_setup.exe exited with code $($pawnProc.ExitCode)."
            }
        }
        $pawnVerify = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $pawnVerify) {
            throw "PawnIO driver was not registered after installation (antivirus or SmartScreen may have blocked PawnIO_setup.exe). Install PawnIO manually and re-run setup."
        }
        if ($pawnVerify.State -ne 'Running') {
            try { Start-Service -Name 'PawnIO' -ErrorAction SilentlyContinue } catch {}
        }
        Write-Host "[OK] PawnIO driver verified (State=$($pawnVerify.State))." -ForegroundColor Green
    }
}

# 2. Build SmuCtl.exe from source (or reuse up-to-date prebuilt binary cleanly)
$zsSrcDir = Join-Path $vendorRoot 'ZenStates-Core-src'
if (-not (Test-Path (Join-Path $zsSrcDir 'ZenStates-Core.csproj')) -and (Test-Path (Join-Path $root 'vendor\ZenStates-Core-src\ZenStates-Core.csproj'))) {
    $zsSrcDir = Join-Path $root 'vendor\ZenStates-Core-src'
}
$zsPinCommit = '869b7e82572337e5a673e92230edc92bddf0e44b'
$prebuiltSmuCtl = Test-Path -Path $cfg.Paths.SmuCtlExe
$targetTfm = Resolve-DotnetSdkTfm

$prebuiltUpToDate = $false
if ($prebuiltSmuCtl -and (-not $ForceRebuild)) {
    try {
        $exeUtc = (Get-Item -Path $cfg.Paths.SmuCtlExe).LastWriteTimeUtc
        $srcFiles = @(
            (Join-Path $root 'src\SmuCtl\Program.cs'),
            (Join-Path $root 'src\SmuCtl\SmuCtl.csproj')
        )
        $newestSrcUtc = [DateTime]::MinValue
        foreach ($sf in $srcFiles) {
            if (Test-Path -Path $sf) {
                $st = (Get-Item -Path $sf).LastWriteTimeUtc
                if ($st -gt $newestSrcUtc) { $newestSrcUtc = $st }
            }
        }
        if ($exeUtc -ge $newestSrcUtc) { $prebuiltUpToDate = $true }
    } catch {}
}

if ($prebuiltSmuCtl -and (-not $ForceRebuild) -and ($prebuiltUpToDate -or [string]::IsNullOrWhiteSpace($targetTfm))) {
    Write-Host "[2/8] Using existing SmuCtl.exe at $($cfg.Paths.SmuCtlExe) (up-to-date; pass -ForceRebuild to rebuild from source)." -ForegroundColor Green
}
else {
    $smuCsproj = Join-Path $root 'src\SmuCtl\SmuCtl.csproj'
    $downloadedPrebuilt = $false
    if ((-not $ForceRebuild) -and ([string]::IsNullOrWhiteSpace($targetTfm) -or (-not (Test-Path -Path $smuCsproj)))) {
        $downloadedPrebuilt = Install-PrebuiltSmuCtlRelease -DestinationDir (Join-Path $root 'bin\SmuCtl')
        if ($downloadedPrebuilt) {
            Write-Host "[OK] Installed prebuilt SmuCtl.exe from GitHub Release (zero .NET SDK install required!)." -ForegroundColor Green
        }
    }

    if (-not $downloadedPrebuilt) {
        if (-not (Test-Path -Path $smuCsproj)) {
            throw "SmuCtl.exe is missing (Windows Defender or antivirus may have quarantined '$($cfg.Paths.SmuCtlExe)') and prebuilt release download failed. Add an exclusion for '$root' and reinstall Undervolty or restore SmuCtl.exe from quarantine."
        }
        if ([string]::IsNullOrWhiteSpace($targetTfm)) {
            $winget = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
            if ($null -ne $winget) {
                Write-Host "[2/8] .NET SDK not found — auto-installing Microsoft .NET 10 SDK via winget..." -ForegroundColor Yellow
                & winget install --id Microsoft.DotNet.SDK.10 -e --accept-source-agreements --accept-package-agreements
                $targetTfm = Resolve-DotnetSdkTfm
            }
        }
        if ([string]::IsNullOrWhiteSpace($targetTfm)) {
            throw ".NET 8/9/10 SDK is required to build SmuCtl.exe from source (not found in PATH / 'dotnet --list-sdks'). Install it with: winget install --id Microsoft.DotNet.SDK.10 -e"
        }
        if (-not (Test-Path (Join-Path $zsSrcDir 'ZenStates-Core.csproj'))) {
            Install-ZenStatesCoreSource -DestinationDir $zsSrcDir -CommitSha $zsPinCommit
        }
        Copy-Item (Join-Path $root 'src\SmuCtl\nuget.config') (Join-Path $zsSrcDir 'nuget.config') -Force
        Write-Host "[2/8] Building SmuCtl.exe ($targetTfm Release + native net8.0-windows ZenStates-Core)..." -ForegroundColor Yellow
        $zsProjPath = Join-Path $zsSrcDir 'ZenStates-Core.csproj'
        & dotnet build $smuCsproj -c Release "-p:SmuCtlTfm=$targetTfm" "-p:ZenStatesCoreProj=$zsProjPath" -o (Join-Path $root 'bin\SmuCtl') --nologo
        if ($LASTEXITCODE -ne 0) { throw "Failed to build SmuCtl.csproj" }
        Write-Host "[OK] Built $($cfg.Paths.SmuCtlExe)" -ForegroundColor Green
    }
}

# 2b. Build zero-install native Windows Desktop & System Tray App (bin\Undervolty\Undervolty.exe) if Build-UndervoltyApp.ps1 exists
$buildAppScript = Join-Path $root 'scripts\Build-UndervoltyApp.ps1'
if (Test-Path -Path $buildAppScript) {
    $appExePath = Join-Path $root 'bin\Undervolty\Undervolty.exe'
    $needAppBuild = $ForceRebuild -or (-not (Test-Path -Path $appExePath))
    if (-not $needAppBuild) {
        try {
            $appExeUtc = (Get-Item -Path $appExePath).LastWriteTimeUtc
            $appSrcDir = Join-Path $root 'src\UndervoltyApp'
            if (Test-Path -Path $appSrcDir) {
                $newestAppSrc = Get-ChildItem -Path $appSrcDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
                if ($null -ne $newestAppSrc -and $newestAppSrc.LastWriteTimeUtc -gt $appExeUtc) { $needAppBuild = $true }
            }
        } catch {}
    }
    if ($needAppBuild) {
        try {
            Write-Host "[2b/8] Building native Undervolty Desktop & System Tray App (bin\Undervolty\Undervolty.exe)..." -ForegroundColor Yellow
            & $buildAppScript
            if (Test-Path -Path $appExePath) {
                Write-Host "[OK] Built $appExePath" -ForegroundColor Green
            }
        }
        catch {
            Write-Warning "Optional Undervolty Desktop App build failed ($($_.Exception.Message)); CLI and Web Control Center remain fully functional."
        }
    }
    else {
        Write-Host "[2b/8] Native Undervolty.exe already up-to-date ($appExePath)." -ForegroundColor Green
    }
}

# 3. Stage y-cruncher & Prime95 into vendor\ (with automatic 7-Zip / 7zr.exe handling)
$vendorYc = Join-Path $vendorRoot 'y-cruncher'
$vendorP95 = Join-Path $vendorRoot 'prime95'
$needYc = -not (Test-Path (Join-Path $vendorYc 'y-cruncher.exe')) -and -not (Test-Path (Join-Path $root 'vendor\y-cruncher\y-cruncher.exe'))
$needP95 = -not (Test-Path (Join-Path $vendorP95 'prime95.exe')) -and -not (Test-Path (Join-Path $root 'vendor\prime95\prime95.exe'))

if ($needYc) {
    $fallbackYc = Find-LocalCoreCyclerProgramDir -SubFolder 'y-cruncher' -ExeName 'y-cruncher.exe' `
        -ConfiguredFallback ([string](Get-Prop $cfg.Raw.tools 'fallbackYCruncherDir' ''))
    if ($fallbackYc) {
        Write-Host "[3/8] Staging y-cruncher from local CoreCycler installation ($fallbackYc)..." -ForegroundColor Yellow
        New-Item -ItemType Directory -Force -Path $vendorYc | Out-Null
        Copy-Item -Path (Join-Path $fallbackYc '*') -Destination $vendorYc -Recurse -Force
        $needYc = $false
    }
}
if ($needP95) {
    $fallbackP95 = Find-LocalCoreCyclerProgramDir -SubFolder 'p95' -ExeName 'prime95.exe' `
        -ConfiguredFallback ([string](Get-Prop $cfg.Raw.tools 'fallbackPrime95Dir' ''))
    if ($fallbackP95) {
        Write-Host "[3/8] Staging Prime95 from local CoreCycler installation ($fallbackP95)..." -ForegroundColor Yellow
        New-Item -ItemType Directory -Force -Path $vendorP95 | Out-Null
        Copy-Item -Path (Join-Path $fallbackP95 '*') -Destination $vendorP95 -Recurse -Force
        $needP95 = $false
    }
}
if ($needYc -or $needP95) {
    Write-Host "[3/8] Downloading CoreCycler v0.11.0.3 (includes y-cruncher & Prime95)..." -ForegroundColor Yellow
    $ccDir = Join-Path $vendorRoot 'CoreCycler'
    New-Item -ItemType Directory -Force -Path $ccDir | Out-Null
    $ccArchive = Join-Path $ccDir 'CoreCycler-v0.11.0.3.7z'
    $ccPart = "$ccArchive.part"
    if (-not (Test-Path $ccArchive) -or (Get-Item -Path $ccArchive).Length -lt 1000000) {
        Remove-Item -Path $ccArchive, $ccPart -Force -ErrorAction SilentlyContinue
        Invoke-WebRequest -Uri 'https://github.com/sp00n/CoreCycler/releases/download/v0.11.0.3/CoreCycler-v0.11.0.3.7z' -OutFile $ccPart -UseBasicParsing
        if (-not (Test-Path -Path $ccPart) -or (Get-Item -Path $ccPart).Length -lt 1000000) {
            Remove-Item -Path $ccPart -Force -ErrorAction SilentlyContinue
            throw "CoreCycler archive download was incomplete or blocked. Check your internet connection / Windows Defender exclusions for '$vendorRoot' and re-run setup."
        }
        Move-Item -Path $ccPart -Destination $ccArchive -Force
    }
    $sevenZ = Resolve-SevenZipExecutable -RepoRoot $root -VendorRoot $vendorRoot
    $extractRoot = Join-Path $ccDir 'extracted'
    Write-Host "Extracting CoreCycler archive with '$sevenZ'..." -ForegroundColor Yellow
    & $sevenZ x $ccArchive "-o$extractRoot" -y | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -Path $ccArchive -Force -ErrorAction SilentlyContinue
        throw "7-Zip extraction of $ccArchive failed (exit $LASTEXITCODE); removed corrupt archive. Re-run setup or add a Windows Defender exclusion for '$vendorRoot'."
    }
    if ($needYc) {
        $ycHit = Get-ChildItem -Path $extractRoot -Filter 'y-cruncher.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $ycHit) {
            throw "Could not locate y-cruncher.exe inside extracted archive '$extractRoot' (Windows Defender or antivirus may have quarantined it). Add a folder exclusion for '$vendorRoot' and re-run setup."
        }
        New-Item -ItemType Directory -Force -Path $vendorYc | Out-Null
        Copy-Item -Path (Join-Path $ycHit.Directory.FullName '*') -Destination $vendorYc -Recurse -Force
        if (-not (Test-Path -Path (Join-Path $vendorYc 'y-cruncher.exe'))) {
            throw "y-cruncher.exe disappeared after staging into '$vendorYc' (likely quarantined by Windows Defender). Add an exclusion for '$vendorRoot' and re-run setup."
        }
    }
    if ($needP95) {
        $p95Hit = Get-ChildItem -Path $extractRoot -Filter 'prime95.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $p95Hit) {
            throw "Could not locate prime95.exe inside extracted archive '$extractRoot' (Windows Defender or antivirus may have quarantined it). Add a folder exclusion for '$vendorRoot' and re-run setup."
        }
        New-Item -ItemType Directory -Force -Path $vendorP95 | Out-Null
        Copy-Item -Path (Join-Path $p95Hit.Directory.FullName '*') -Destination $vendorP95 -Recurse -Force
        if (-not (Test-Path -Path (Join-Path $vendorP95 'prime95.exe'))) {
            throw "prime95.exe disappeared after staging into '$vendorP95' (likely quarantined by Windows Defender). Add an exclusion for '$vendorRoot' and re-run setup."
        }
    }
}
Write-Host "[OK] Stress binaries staged under vendor\." -ForegroundColor Green

# 4. System Restore Point (invokes Windows PowerShell 5.1 since Checkpoint-Computer is a desktop cmdlet)
if (-not $SkipRestorePoint) {
    Write-Host "[4/8] Creating Windows System Restore Point 'Undervolty-PreOC'..." -ForegroundColor Yellow
    try {
        $rpCmd = "Enable-ComputerRestore -Drive '$env:SystemDrive\' -ErrorAction SilentlyContinue; Checkpoint-Computer -Description 'Undervolty-PreOC' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop"
        $rpOut = & powershell.exe -NoProfile -NonInteractive -Command $rpCmd 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[OK] Restore point created." -ForegroundColor Green
        }
        else {
            Write-Warning "Could not create Restore Point (Windows limits to 1 per 24h by default): $($rpOut.Trim())"
        }
    }
    catch {
        Write-Warning "Could not create Restore Point: $($_.Exception.Message)"
    }
}

# 5. Save original Windows power & crash recovery settings, configure unattended mode
Write-Host "[5/8] Configuring unattended power, S3 sleep protection, BSOD auto-reboot, and 8-day Windows Update pause..." -ForegroundColor Yellow
$origPath = Join-Path $cfg.Paths.StateDir 'original_system_settings.json'
$activeSchemeLine = (& powercfg /getactivescheme) | Out-String
$activeGuid = if ($activeSchemeLine -match '([0-9a-fA-F\-]{36})') { $Matches[1] } else { '381b4222-f694-41f0-9685-ff5bb260df2e' }
$osRec = Get-CimInstance -ClassName Win32_OSRecoveryConfiguration -ErrorAction SilentlyContinue | Select-Object -First 1

if (-not (Test-Path $origPath)) {
    $origSettings = [ordered]@{
        savedUtc         = [DateTime]::UtcNow.ToString('O')
        powerSchemeGuid  = $activeGuid
        autoReboot       = if ($null -ne $osRec) { [bool](Get-Prop $osRec 'AutoReboot' $true) } else { $true }
        debugInfoType    = if ($null -ne $osRec) { [int](Get-Prop $osRec 'DebugInfoType' 3) } else { 3 }
    }
    Save-JsonAtomic -Path $origPath -Data $origSettings
}

# Disable standby & hibernate on AC power so unattended runs never sleep and AM5 S3 wake lockups are avoided
& powercfg /change standby-timeout-ac 0
& powercfg /change hibernate-timeout-ac 0
& powercfg /change disk-timeout-ac 0

# Ensure Windows automatically reboots on BSOD & writes small minidump for crash forensics
if ($null -ne $osRec) {
    Set-CimInstance -InputObject $osRec -Property @{ AutoReboot = $true; DebugInfoType = 3 } -ErrorAction SilentlyContinue
}

# Pause Windows Update automatic reboots for 8 days (cleanly reversible via Restore-SystemSettings.ps1)
$uxKey = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
if (Test-Path $uxKey) {
    $pauseEnd = [DateTime]::UtcNow.AddDays(8).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $pauseStart = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    Set-ItemProperty -Path $uxKey -Name 'PauseUpdatesExpiryTime' -Value $pauseEnd -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseFeatureUpdatesStartTime' -Value $pauseStart -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseFeatureUpdatesEndTime' -Value $pauseEnd -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseQualityUpdatesStartTime' -Value $pauseStart -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $uxKey -Name 'PauseQualityUpdatesEndTime' -Value $pauseEnd -ErrorAction SilentlyContinue
}
Write-Host "[OK] Unattended power & crash-reboot settings configured (original backed up to $origPath)." -ForegroundColor Green

# 5b. Enable Safe Local-Subnet LAN Monitoring on Port 8484 (HTTP.sys urlacl + Private/Domain Firewall Rule)
try {
    $urlAclCheck = (& netsh http show urlacl url=http://+:8484/ 2>&1 | Out-String)
    if ($urlAclCheck -notmatch 'http://\+:8484/') {
        & netsh http add urlacl url=http://+:8484/ sddl="D:(A;;GX;;;BU)(A;;GA;;;BA)(A;;GA;;;SY)" 2>&1 | Out-Null
    }
    $fwExisting = Get-NetFirewallRule -Name 'Undervolty-LAN-Dashboard' -ErrorAction SilentlyContinue
    if ($null -eq $fwExisting) {
        New-NetFirewallRule -Name 'Undervolty-LAN-Dashboard' `
            -DisplayName 'Undervolty LAN Web Dashboard (TCP 8484)' `
            -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8484 `
            -Profile Private,Domain -RemoteAddress LocalSubnet -ErrorAction SilentlyContinue | Out-Null
    }
    $lanIpSetup = Get-LocalLanIPv4
    if ($lanIpSetup) {
        Write-Host "[OK] LAN Dashboard monitoring enabled on Private/LocalSubnet -> http://${lanIpSetup}:8484" -ForegroundColor Green
    } else {
        Write-Host "[OK] LAN Dashboard HTTP.sys reservation & LocalSubnet firewall rule configured (port 8484)." -ForegroundColor Green
    }
}
catch {
    Write-Warning "Could not configure optional LAN dashboard firewall/urlacl rule: $($_.Exception.Message)"
}

# 6. Register Zero-AutoLogon SYSTEM AtStartup (+AtLogOn fallback) & Desktop UI Logon Notifier
if (-not $SkipStartupTask) {
    Write-Host "[6/8] Registering Zero-AutoLogon SYSTEM recovery task 'Undervolty-Resume' + Desktop UI notifier..." -ForegroundColor Yellow
    $legacyResume = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
    if ($null -ne $legacyResume) {
        Unregister-ScheduledTask -TaskName 'UndervoltFinder-Resume' -Confirm:$false -ErrorAction SilentlyContinue
    }
    $pwshPath = Resolve-PwshExecutable
    if (Test-IsStoreMsixPwshPath -Path $pwshPath) {
        $wingetCmd = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
        if ($null -ne $wingetCmd) {
            Write-Host "[6/8] Detected Microsoft Store MSIX PowerShell ($pwshPath) — installing machine-wide Win32 PowerShell 7 so SYSTEM crash-resume works behind lock screen..." -ForegroundColor Yellow
            try {
                & winget install --id Microsoft.PowerShell --source winget -e --accept-source-agreements --accept-package-agreements | Out-Null
            } catch {}
            $pwshPath = Resolve-PwshExecutable
        }
    }
    $quotedPwsh = if ($pwshPath -match '\s' -and $pwshPath -notmatch '^"') { "`"$pwshPath`"" } else { $pwshPath }
    $orchScript = Join-Path $root 'scripts\Start-OverclockFinder.ps1'
    $taskAction = New-ScheduledTaskAction -Execute $quotedPwsh `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$orchScript`" -Profile $Profile -ResumeOnly" `
        -WorkingDirectory $root
    $tBoot = New-ScheduledTaskTrigger -AtStartup
    $tBoot.Delay = 'PT15S'
    $tLogon = New-ScheduledTaskTrigger -AtLogOn
    $tLogon.Delay = 'PT5S'
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 0 -MultipleInstances IgnoreNew

    if (Test-IsStoreMsixPwshPath -Path $pwshPath) {
        # Fallback when only Store MSIX pwsh is present (offline): SYSTEM cannot execute per-user WindowsApps aliases; register AtLogOn Highest for current Admin user!
        $currentUserId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUserId -LogonType Interactive -RunLevel Highest
        Register-ScheduledTask -TaskName 'Undervolty-Resume' -Action $taskAction `
            -Trigger @($tLogon) -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
        Write-Host "[OK] Registered 'Undervolty-Resume' for '$currentUserId' (AtLogOn +5s elevated fallback for Store PowerShell)." -ForegroundColor Yellow
    }
    else {
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName 'Undervolty-Resume' -Action $taskAction `
            -Trigger @($tBoot, $tLogon) -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
        Write-Host "[OK] Registered 'Undervolty-Resume' as NT AUTHORITY\SYSTEM (AtStartup +15s / AtLogOn fallback, StartWhenAvailable)." -ForegroundColor Green
    }

    # Interactive user-session logon task so logging back in after a crash reboot automatically opens the Live Web Dashboard!
    $uiScript = Join-Path $root 'scripts\Open-DashboardOnLogon.ps1'
    if (Test-Path -Path $uiScript) {
        try {
            $uiAction = New-ScheduledTaskAction -Execute $quotedPwsh `
                -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$uiScript`"" `
                -WorkingDirectory $root
            $uiTrigger = New-ScheduledTaskTrigger -AtLogOn
            $uiTrigger.Delay = 'PT4S'
            $uiPrincipal = New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited
            $uiSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -RestartCount 0 -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName 'Undervolty-UI' -Action $uiAction `
                -Trigger $uiTrigger -Principal $uiPrincipal -Settings $uiSettings -Force | Out-Null
            Write-Host "[OK] Registered 'Undervolty-UI' desktop logon dashboard opener (shows live progress automatically after reboots)." -ForegroundColor Green
        }
        catch {
            Write-Warning "Could not register optional Undervolty-UI logon notifier: $($_.Exception.Message)"
        }
    }
    Write-Host "     No Windows AutoLogon needed — your PC stays safely locked behind your normal PIN/Microsoft Account!" -ForegroundColor Cyan
}

if ($AutoBootstrap) {
    Write-Host "[OK] Automatic Undervolty environment bootstrap complete — proceeding directly to tuning!" -ForegroundColor Green
    exit 0
}

# 7. Hardware self-test (PawnIO + SMU mailbox + Core 0 safe CO read/write/restore roundtrip!)
Write-Host "[7/8] Running hardware self-test (SmuCtl.exe selftest --safe-write)..." -ForegroundColor Yellow
$stOut = & $cfg.Paths.SmuCtlExe selftest --safe-write 2>&1 | Out-String
Write-Host $stOut
if ($LASTEXITCODE -ne 0) {
    Write-Warning "SmuCtl selftest returned exit code $LASTEXITCODE. If PawnIO was just installed, try rebooting once and re-running selftest."
    exit $LASTEXITCODE
}

# 8. Run Pre-Flight AM5 System Doctor
Write-Host "[8/8] Running Pre-Flight AM5 System Doctor..." -ForegroundColor Yellow
$doctorScript = Join-Path $PSScriptRoot 'Test-SystemDoctor.ps1'
if (Test-Path $doctorScript) {
    try {
        & $doctorScript
    }
    catch {
        Write-Warning "System Doctor reported an issue: $($_.Exception.Message)"
    }
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "  SETUP COMPLETE & AM5 HARDWARE VERIFIED!" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "Zero-AutoLogon Recovery is ACTIVE: if a hard crash occurs, Windows" -ForegroundColor Cyan
Write-Host "reboots cleanly behind your lock screen and resumes as SYSTEM." -ForegroundColor Cyan
Write-Host ""
Write-Host "Next steps:" -ForegroundColor Cyan
Write-Host "  1. Launch the Live Web Control Center (recommended):" -ForegroundColor White
Write-Host "       pwsh .\scripts\Start-WebDashboard.ps1    (or Menu Option 2 -> http://127.0.0.1:8484)" -ForegroundColor Yellow
Write-Host "  2. Or launch a CLI tuning profile directly (elevated):" -ForegroundColor White
Write-Host "       Express   (~30m)   : pwsh .\scripts\Start-OverclockFinder.ps1 -Profile Express -Fresh -SkipBootGrace" -ForegroundColor Yellow
Write-Host "       Standard  (~2.5h)  : pwsh .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -SkipBootGrace" -ForegroundColor Yellow
Write-Host "       Overnight (~8-10h) : pwsh .\scripts\Start-OverclockFinder.ps1 -Profile Overnight -Fresh -SkipBootGrace" -ForegroundColor Yellow
Write-Host "       FullWeek  (~5-6d)  : pwsh .\scripts\Start-OverclockFinder.ps1 -Profile FullWeek -Fresh -SkipBootGrace" -ForegroundColor Yellow
Write-Host "  3. When finished, enter winning offsets in BIOS (see reports\FINAL_REPORT.md)" -ForegroundColor White
Write-Host "     or use Install-BootOverclock.ps1 -Install on locked A620/OEM boards." -ForegroundColor White
Write-Host "  4. Clean up all temporary settings in one command:" -ForegroundColor White
Write-Host "       pwsh .\scripts\Restore-SystemSettings.ps1" -ForegroundColor Yellow

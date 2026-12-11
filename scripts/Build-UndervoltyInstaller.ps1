<#
.SYNOPSIS
    Builds the single-file Undervolty-Setup.exe Windows Installer, complete Undervolty-Portable-win-x64.zip,
    standalone SmuCtl-win-x64.zip, and SHA256SUMS.txt.
.DESCRIPTION
    1. Compiles bin\Undervolty\Undervolty.exe (zero-install net48 native desktop & tray app).
    2. Stages SmuCtl.exe (reusing bin\SmuCtl or publishing a self-contained single-file trimmed SmuCtl
       when -SelfContainedSmuCtl is specified for zero-.NET GitHub Releases).
    3. Packages the complete ready-to-run bundle into dist\Undervolty-Portable-win-x64.zip and dist\SmuCtl-win-x64.zip.
    4. Compiles src\UndervoltySetup\*.cs via Windows built-in csc.exe (net48, C# 5, /warnaserror+) with
       the portable payload embedded as a managed resource -> dist\Undervolty-Setup.exe.
    5. Writes dist\SHA256SUMS.txt and verifies dist\Undervolty-Setup.exe --selftest (isolated, --no-registry).
.EXAMPLE
    pwsh -File .\scripts\Build-UndervoltyInstaller.ps1 -Version 2.4.0
    pwsh -File .\scripts\Build-UndervoltyInstaller.ps1 -Version 2.4.0 -SelfContainedSmuCtl
#>
[CmdletBinding()]
param(
    [string]$Version = '2.4.0',
    [string]$OutputDir = '',
    [switch]$SelfContainedSmuCtl,
    [switch]$SkipSelfTest,
    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'dist'
}
elseif (-not [System.IO.Path]::IsPathRooted($OutputDir)) {
    $OutputDir = Join-Path $repoRoot $OutputDir
}

$setupSrcDir = Join-Path $repoRoot 'src\UndervoltySetup'
$setupManifest = Join-Path $setupSrcDir 'app.manifest'
$cscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -Path $cscPath)) {
    throw "Built-in .NET Framework 4.x x64 compiler not found at: $cscPath"
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

# 1. Build zero-install Undervolty.exe + Undervolty.ico
$buildAppScript = Join-Path $repoRoot 'scripts\Build-UndervoltyApp.ps1'
if (-not $Quiet) {
    Write-Host "[1/5] Building native Undervolty.exe..." -ForegroundColor Cyan
}
& $buildAppScript -Force -Quiet:$Quiet
if ($LASTEXITCODE -ne 0) {
    throw "Build-UndervoltyApp.ps1 failed with exit code $LASTEXITCODE"
}

$appExe = Join-Path $repoRoot 'bin\Undervolty\Undervolty.exe'
$appIco = Join-Path $repoRoot 'bin\Undervolty\Undervolty.ico'
if (-not (Test-Path -Path $appExe)) {
    throw "Expected Undervolty.exe not found at $appExe"
}

# 2. Stage SmuCtl binaries (self-contained single-file trimmed for release, or existing bin\SmuCtl)
$stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-pkg-$PID-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$payloadDir = Join-Path $stageRoot 'payload'
$smuStageDir = Join-Path $stageRoot 'smuctl'
New-Item -ItemType Directory -Force -Path $payloadDir, $smuStageDir | Out-Null

try {
    if ($SelfContainedSmuCtl) {
        if (-not $Quiet) {
            Write-Host "[2/5] Publishing self-contained compressed single-file SmuCtl.exe (win-x64, zero .NET runtime required)..." -ForegroundColor Cyan
        }
        $zsSrcDir = Join-Path $repoRoot 'vendor\ZenStates-Core-src'
        $smuNugetCfg = Join-Path $repoRoot 'src\SmuCtl\nuget.config'
        if ((Test-Path -Path $zsSrcDir) -and (Test-Path -Path $smuNugetCfg)) {
            Copy-Item -Path $smuNugetCfg -Destination (Join-Path $zsSrcDir 'nuget.config') -Force
        }
        $smuCsproj = Join-Path $repoRoot 'src\SmuCtl\SmuCtl.csproj'
        & dotnet publish $smuCsproj `
            -c Release `
            -r win-x64 `
            --self-contained true `
            -p:PublishSingleFile=true `
            -p:EnableCompressionInSingleFile=true `
            -p:IncludeNativeLibrariesForSelfExtract=true `
            -p:PublishAot=false `
            -p:PublishTrimmed=false `
            -p:DebugType=none `
            -p:DebugSymbols=false `
            -o $smuStageDir `
            --nologo
        if ($LASTEXITCODE -ne 0) {
            throw "dotnet publish SmuCtl.csproj failed with exit code $LASTEXITCODE"
        }
        & (Join-Path $smuStageDir 'SmuCtl.exe') --help | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Published SmuCtl.exe --help verification failed."
        }
        $benchOut = (& (Join-Path $smuStageDir 'SmuCtl.exe') bench --duration-ms 150 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0 -or $benchOut -notmatch '"ok"\s*:\s*true') {
            throw "Published SmuCtl.exe bench JSON verification failed: $benchOut"
        }
    }
    else {
        $existingSmuDir = Join-Path $repoRoot 'bin\SmuCtl'
        if (-not (Test-Path (Join-Path $existingSmuDir 'SmuCtl.exe'))) {
            if (-not $Quiet) {
                Write-Host "[2/5] Building bin\SmuCtl\SmuCtl.exe (Release)..." -ForegroundColor Cyan
            }
            & dotnet build (Join-Path $repoRoot 'src\SmuCtl\SmuCtl.csproj') -c Release -o $existingSmuDir --nologo
            if ($LASTEXITCODE -ne 0) { throw "dotnet build SmuCtl.csproj failed." }
        }
        elseif (-not $Quiet) {
            Write-Host "[2/5] Staging existing bin\SmuCtl binaries..." -ForegroundColor Cyan
        }
        Get-ChildItem -Path $existingSmuDir -File | Where-Object { $_.Extension -ne '.pdb' } | ForEach-Object {
            Copy-Item -Path $_.FullName -Destination $smuStageDir -Force
        }
    }

    # 3. Assemble clean portable payload directory
    if (-not $Quiet) {
        Write-Host "[3/5] Packaging Undervolty-Portable-win-x64.zip & SmuCtl-win-x64.zip..." -ForegroundColor Cyan
    }
    $payUndervoltyDir = Join-Path $payloadDir 'bin\Undervolty'
    $paySmuDir = Join-Path $payloadDir 'bin\SmuCtl'
    New-Item -ItemType Directory -Force -Path $payUndervoltyDir, $paySmuDir | Out-Null

    Copy-Item -Path $appExe -Destination $payUndervoltyDir -Force
    if (Test-Path -Path $appIco) {
        Copy-Item -Path $appIco -Destination $payUndervoltyDir -Force
    }
    Get-ChildItem -Path $smuStageDir -File | Where-Object { $_.Extension -ne '.pdb' } | ForEach-Object {
        Copy-Item -Path $_.FullName -Destination $paySmuDir -Force
    }

    foreach ($subDir in @('scripts', 'config', 'docs')) {
        $srcSub = Join-Path $repoRoot $subDir
        if (Test-Path -Path $srcSub) {
            Copy-Item -Path $srcSub -Destination (Join-Path $payloadDir $subDir) -Recurse -Force
        }
    }
    foreach ($rootFile in @('Undervolty.bat', 'Run-Undervolty.bat', 'README.md', 'LICENSE')) {
        $srcFile = Join-Path $repoRoot $rootFile
        if (Test-Path -Path $srcFile) {
            Copy-Item -Path $srcFile -Destination (Join-Path $payloadDir $rootFile) -Force
        }
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $portableZip = Join-Path $OutputDir 'Undervolty-Portable-win-x64.zip'
    $smuZip = Join-Path $OutputDir 'SmuCtl-win-x64.zip'
    foreach ($z in @($portableZip, $smuZip)) {
        if (Test-Path -Path $z) { Remove-Item -Path $z -Force }
    }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($payloadDir, $portableZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    [System.IO.Compression.ZipFile]::CreateFromDirectory($smuStageDir, $smuZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)

    # 4. Compile single-file Undervolty-Setup.exe with embedded payload.zip
    if (-not $Quiet) {
        Write-Host "[4/5] Compiling single-file Undervolty-Setup.exe (v$Version, embedded payload)..." -ForegroundColor Cyan
    }
    $setupExe = Join-Path $OutputDir 'Undervolty-Setup.exe'
    if (Test-Path -Path $setupExe) { Remove-Item -Path $setupExe -Force }

    $setupCsFiles = @(Get-ChildItem -Path $setupSrcDir -Filter '*.cs' -File | Sort-Object Name | ForEach-Object { $_.FullName })
    $cscArgs = @(
        '/nologo',
        '/target:winexe',
        '/platform:x64',
        '/optimize+',
        '/warnaserror+',
        "/win32manifest:$setupManifest",
        "/resource:$portableZip,Undervolty.Setup.payload.zip",
        '/r:System.dll',
        '/r:System.Core.dll',
        '/r:System.Drawing.dll',
        '/r:System.IO.Compression.dll',
        '/r:System.IO.Compression.FileSystem.dll',
        '/r:System.Management.dll',
        '/r:System.Web.Extensions.dll',
        '/r:System.Windows.Forms.dll'
    )
    if (Test-Path -Path $appIco) {
        $cscArgs += "/win32icon:$appIco"
    }
    $cscArgs += "/out:$setupExe"

    $cscOut = (& $cscPath @cscArgs @setupCsFiles 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        if ($cscOut) { Write-Host $cscOut -ForegroundColor Red }
        throw "Undervolty-Setup.exe csc.exe compilation failed with exit code $LASTEXITCODE"
    }
    if (-not (Test-Path -Path $setupExe)) {
        throw "Undervolty-Setup.exe was not produced at $setupExe"
    }

    # 5. Generate SHA256SUMS.txt & run isolated --selftest
    $artifacts = @($setupExe, $portableZip, $smuZip)
    $sumLines = foreach ($a in $artifacts) {
        $hash = (Get-FileHash -Path $a -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $(Split-Path -Leaf $a)"
    }
    $sumsPath = Join-Path $OutputDir 'SHA256SUMS.txt'
    Set-Content -Path $sumsPath -Value ($sumLines -join "`n") -Encoding utf8NoBOM

    if (-not $SkipSelfTest) {
        if (-not $Quiet) {
            Write-Host "[5/5] Running Undervolty-Setup.exe --selftest (isolated, --no-registry)..." -ForegroundColor Cyan
        }
        $stOutFile = Join-Path $stageRoot 'setup_selftest.json'
        $p = Start-Process -FilePath $setupExe -ArgumentList '--selftest' -Wait -PassThru -NoNewWindow -RedirectStandardOutput $stOutFile
        $stRaw = if (Test-Path $stOutFile) { (Get-Content -Path $stOutFile -Raw).Trim() } else { '' }
        if ($p.ExitCode -ne 0) {
            throw "Undervolty-Setup.exe --selftest failed (exit $($p.ExitCode)): $stRaw"
        }
        $parsed = $stRaw | ConvertFrom-Json
        if (-not $parsed.ok) {
            throw "Undervolty-Setup.exe --selftest reported ok=false: $stRaw"
        }
        if (-not $Quiet) {
            Write-Host "[OK] Installer SelfTest passed ($($parsed.testsPassed)/$($parsed.testsPassed) checks)." -ForegroundColor Green
        }
    }
}
finally {
    if (Test-Path -Path $stageRoot) {
        Remove-Item -Path $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$sw.Stop()
if (-not $Quiet) {
    $setupMb = [Math]::Round((Get-Item -Path (Join-Path $OutputDir 'Undervolty-Setup.exe')).Length / 1MB, 2)
    $portMb = [Math]::Round((Get-Item -Path (Join-Path $OutputDir 'Undervolty-Portable-win-x64.zip')).Length / 1MB, 2)
    Write-Host ""
    Write-Host ("[OK] Built Undervolty Installer Release Suite in {0}s:" -f [Math]::Round($sw.Elapsed.TotalSeconds, 1)) -ForegroundColor Green
    Write-Host "     Undervolty-Setup.exe            : $setupMb MB" -ForegroundColor Cyan
    Write-Host "     Undervolty-Portable-win-x64.zip : $portMb MB" -ForegroundColor Cyan
    Write-Host "     Output Directory                : $OutputDir" -ForegroundColor Gray
}
exit 0

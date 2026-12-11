<#
.SYNOPSIS
    Builds the zero-install native Windows System Tray & Dark Desktop Control Center (Undervolty.exe).
.DESCRIPTION
    Compiles src\UndervoltyApp\*.cs targeting .NET Framework 4.8 (net48, x64, WinExe) using either:
      - Default: Windows built-in C# 5 compiler (C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe)
        with ZERO external downloads and <1s compile time.
      - -UseDotnet: dotnet build src\UndervoltyApp\UndervoltyApp.csproj -c Release.
.EXAMPLE
    .\scripts\Build-UndervoltyApp.ps1
    .\scripts\Build-UndervoltyApp.ps1 -Force
    .\scripts\Build-UndervoltyApp.ps1 -UseDotnet
#>
[CmdletBinding()]
param(
    [switch]$UseDotnet,
    [switch]$Force,
    [string]$OutputDir = '',
    [switch]$Quiet,
    [switch]$NoRestartTray
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$srcDir = Join-Path $repoRoot 'src\UndervoltyApp'
$csprojPath = Join-Path $srcDir 'UndervoltyApp.csproj'
$manifestPath = Join-Path $srcDir 'app.manifest'
$srcIcoPath = Join-Path $srcDir 'Undervolty.ico'

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'bin\Undervolty'
}

if (-not (Test-Path -Path $srcDir)) {
    throw "UndervoltyApp source directory not found: $srcDir"
}

$exePath = Join-Path $OutputDir 'Undervolty.exe'
$outIcoPath = Join-Path $OutputDir 'Undervolty.ico'

$csFiles = @(Get-ChildItem -Path $srcDir -Filter '*.cs' -File | Sort-Object Name)
if ($csFiles.Count -eq 0) {
    throw "No C# source files found under $srcDir"
}

if (-not $Force -and (Test-Path -Path $exePath) -and (Test-Path -Path $outIcoPath)) {
    $exeTime = (Get-Item -Path $exePath).LastWriteTimeUtc
    $newestSrc = ($csFiles | Measure-Object -Property LastWriteTimeUtc -Maximum).Maximum
    if (Test-Path -Path $manifestPath) {
        $manTime = (Get-Item -Path $manifestPath).LastWriteTimeUtc
        if ($manTime -gt $newestSrc) { $newestSrc = $manTime }
    }
    if ($exeTime -ge $newestSrc) {
        if (-not $Quiet) {
            $sizeKb = [Math]::Round((Get-Item -Path $exePath).Length / 1024.0, 1)
            Write-Host "[OK] Undervolty.exe is up to date ($sizeKb KB): $exePath" -ForegroundColor Green
        }
        exit 0
    }
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

# If a running Undervolty.exe is locking the target output path, stop it cleanly before compiling and restart --tray after
$relaunchTrayAfterBuild = $false
try {
    $normTarget = [System.IO.Path]::GetFullPath($exePath)
    $runningProcs = @(Get-Process -Name 'Undervolty' -ErrorAction SilentlyContinue)
    foreach ($rp in $runningProcs) {
        try {
            $rpPath = $rp.MainModule.FileName
            if (-not [string]::IsNullOrWhiteSpace($rpPath) -and ([System.IO.Path]::GetFullPath($rpPath) -ieq $normTarget)) {
                $relaunchTrayAfterBuild = $true
                Stop-Process -Id $rp.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {}
    }
    if ($relaunchTrayAfterBuild) {
        Start-Sleep -Milliseconds 350
    }
} catch {}

$sw = [System.Diagnostics.Stopwatch]::StartNew()

if ($UseDotnet) {
    $dotnet = Get-Command -Name 'dotnet' -ErrorAction SilentlyContinue
    if ($null -eq $dotnet) {
        throw "dotnet SDK was not found in PATH. Run without -UseDotnet to compile with built-in csc.exe."
    }
    if (-not $Quiet) {
        Write-Host "Building Undervolty.exe via dotnet build (-c Release)..." -ForegroundColor Cyan
    }
    & $dotnet.Source build $csprojPath -c Release -o $OutputDir --nologo
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet build failed with exit code $LASTEXITCODE"
    }
    if (Test-Path -Path $srcIcoPath) {
        Copy-Item -Path $srcIcoPath -Destination $outIcoPath -Force
    }
    elseif (Test-Path -Path $exePath) {
        Start-Process -FilePath $exePath -ArgumentList "--generate-ico `"$outIcoPath`"" -Wait -NoNewWindow
    }
}
else {
    $cscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -Path $cscPath)) {
        throw "Built-in .NET Framework 4.x x64 compiler not found at: $cscPath"
    }

    $baseArgs = @(
        '/nologo',
        '/target:winexe',
        '/platform:x64',
        '/optimize+',
        '/warnaserror+',
        "/win32manifest:$manifestPath",
        '/r:System.dll',
        '/r:System.Core.dll',
        '/r:System.Drawing.dll',
        '/r:System.Windows.Forms.dll',
        '/r:System.Management.dll',
        '/r:System.Web.Extensions.dll'
    )
    $srcPaths = @($csFiles | ForEach-Object { $_.FullName })

    # Ensure multi-size Undervolty.ico exists before final /win32icon embed
    if (Test-Path -Path $srcIcoPath) {
        Copy-Item -Path $srcIcoPath -Destination $outIcoPath -Force
    }
    else {
        $bootstrapExe = Join-Path $OutputDir 'Undervolty.bootstrap.exe'
        try {
            & $cscPath @baseArgs "/out:$bootstrapExe" @srcPaths
            if ($LASTEXITCODE -ne 0) {
                throw "Bootstrap csc.exe compilation failed with exit code $LASTEXITCODE"
            }
            Start-Process -FilePath $bootstrapExe -ArgumentList "--generate-ico `"$outIcoPath`"" -Wait -NoNewWindow
            if (Test-Path -Path $outIcoPath) {
                Copy-Item -Path $outIcoPath -Destination $srcIcoPath -Force
            }
        }
        finally {
            if (Test-Path -Path $bootstrapExe) {
                Remove-Item -Path $bootstrapExe -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $finalArgs = @($baseArgs)
    if (Test-Path -Path $outIcoPath) {
        $finalArgs += "/win32icon:$outIcoPath"
    }
    $finalArgs += "/out:$exePath"

    $cscOut = (& $cscPath @finalArgs @srcPaths 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        if ($cscOut) { Write-Host $cscOut -ForegroundColor Red }
        throw "csc.exe compilation failed with exit code $LASTEXITCODE"
    }
}

$sw.Stop()
if (-not (Test-Path -Path $exePath)) {
    throw "Build completed but expected binary was not produced: $exePath"
}

if (-not $Quiet) {
    $exeLen = (Get-Item -Path $exePath).Length
    $sizeKb = [Math]::Round($exeLen / 1024.0, 1)
    Write-Host ("[OK] Built Undervolty.exe ({0} KB) in {1} ms -> {2}" -f $sizeKb, $sw.ElapsedMilliseconds, $exePath) -ForegroundColor Green
}
if ($relaunchTrayAfterBuild -and (-not $NoRestartTray)) {
    try {
        Start-Process -FilePath $exePath -ArgumentList '--tray' -WorkingDirectory $repoRoot | Out-Null
    } catch {}
}
exit 0

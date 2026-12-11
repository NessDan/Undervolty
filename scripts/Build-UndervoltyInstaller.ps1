<#
.SYNOPSIS
    Builds the native Windows Installer (Undervolty-Setup.msi via WiX v5), complete Undervolty-Portable-win-x64.zip,
    standalone SmuCtl-win-x64.zip, msi-metadata.json, and SHA256SUMS.txt.
.DESCRIPTION
    1. Compiles bin\Undervolty\Undervolty.exe (zero-install net48 native desktop & tray app).
    2. Stages SmuCtl.exe (reusing bin\SmuCtl or publishing a self-contained single-file compressed SmuCtl
       when -SelfContainedSmuCtl is specified for zero-.NET GitHub Releases).
    3. Packages the complete ready-to-run portable bundle into dist\Undervolty-Portable-win-x64.zip
       and dist\SmuCtl-win-x64.zip.
    4. Generates a 100% ICE38/ICE64-compliant per-user WiX v5 source file (dist\Undervolty.wxs) targeting
       %LOCALAPPDATA%\Programs\Undervolty with persistent profiles in %LOCALAPPDATA%\Undervolty
       (via install_manifest.json dataDir = "..\..\Undervolty", zero CustomActions, zero UAC to install).
    5. When WiX v5 (`wix.exe`) is available (or -RequireMsi is passed), compiles dist\Undervolty-Setup.msi,
       reads its exact ProductCode & UpgradeCode via WindowsInstaller.Installer COM, and writes dist\msi-metadata.json.
    6. Writes dist\SHA256SUMS.txt for all produced release artifacts.
.EXAMPLE
    pwsh -File .\scripts\Build-UndervoltyInstaller.ps1 -Version 2.4.1
    pwsh -File .\scripts\Build-UndervoltyInstaller.ps1 -Version 2.4.1 -SelfContainedSmuCtl -RequireMsi
#>
[CmdletBinding()]
param(
    [string]$Version = '2.4.1',
    [string]$OutputDir = '',
    [switch]$SelfContainedSmuCtl,
    [switch]$RequireMsi,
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

$upgradeCodeGuid = '8D4A9E72-5C31-4F8B-9A62-1E7D3C5B8F40'
$msiVersion = if ($Version -match '^(\d+\.\d+\.\d+)\.(\d+)$') { $Version } elseif ($Version -match '^(\d+\.\d+\.\d+)$') { "$Version.0" } else { '2.4.1.0' }

function New-DeterministicGuid {
    param([Parameter(Mandatory)][string]$Seed)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("Undervolty-WiX-Component|$Seed"))
        $b = New-Object byte[] 16
        [Array]::Copy($hash, 0, $b, 0, 16)
        $b[6] = [byte](($b[6] -band 0x0F) -bor 0x50)
        $b[8] = [byte](($b[8] -band 0x3F) -bor 0x80)
        return ([Guid]::new($b)).ToString('D').ToUpperInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Escape-XmlAttr {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Security.SecurityElement]::Escape($Text)
}

function Read-MsiProperty {
    param(
        [Parameter(Mandatory)][string]$MsiPath,
        [Parameter(Mandatory)][string]$PropertyName
    )
    $installer = $null
    $db = $null
    $view = $null
    $rec = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($MsiPath, 0))
        $query = "SELECT ``Value`` FROM ``Property`` WHERE ``Property`` = '$PropertyName'"
        $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @($query))
        $null = $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
        $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
        if ($null -ne $rec) {
            return [string]($rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, @(1)))
        }
        return ''
    }
    finally {
        foreach ($comObj in @($rec, $view, $db, $installer)) {
            if ($null -ne $comObj) {
                try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($comObj) } catch {}
            }
        }
    }
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

# Remove any legacy custom-dropper Setup.exe artifact if present
$legacyExe = Join-Path $OutputDir 'Undervolty-Setup.exe'
if (Test-Path -Path $legacyExe) {
    Remove-Item -Path $legacyExe -Force -ErrorAction SilentlyContinue
}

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
$licenseRtf = Join-Path $repoRoot 'packaging\License.rtf'
if (-not (Test-Path -Path $appExe)) { throw "Expected Undervolty.exe not found at $appExe" }
if (-not (Test-Path -Path $appIco)) { throw "Expected Undervolty.ico not found at $appIco" }
if (-not (Test-Path -Path $licenseRtf)) { throw "Expected License.rtf not found at $licenseRtf" }

# 2. Stage SmuCtl binaries (self-contained compressed single-file for release, or existing bin\SmuCtl)
$stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-pkg-$PID-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$payloadDir = Join-Path $stageRoot 'portable'
$msiPayloadDir = Join-Path $stageRoot 'msi_payload'
$smuStageDir = Join-Path $stageRoot 'smuctl'
New-Item -ItemType Directory -Force -Path $payloadDir, $msiPayloadDir, $smuStageDir | Out-Null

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

    # 3. Assemble clean portable payload directory & zip archives
    if (-not $Quiet) {
        Write-Host "[3/5] Packaging Undervolty-Portable-win-x64.zip & SmuCtl-win-x64.zip..." -ForegroundColor Cyan
    }
    $payUndervoltyDir = Join-Path $payloadDir 'bin\Undervolty'
    $paySmuDir = Join-Path $payloadDir 'bin\SmuCtl'
    New-Item -ItemType Directory -Force -Path $payUndervoltyDir, $paySmuDir | Out-Null

    Copy-Item -Path $appExe -Destination $payUndervoltyDir -Force
    Copy-Item -Path $appIco -Destination $payUndervoltyDir -Force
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

    # 4. Assemble MSI payload (portable bundle + install_manifest.json pinning persistent ..\..\Undervolty DataDir)
    Copy-Item -Path (Join-Path $payloadDir '*') -Destination $msiPayloadDir -Recurse -Force
    $msiManifestJson = ([ordered]@{
        installMode = 'msi-peruser'
        version     = $Version
        dataDir     = '..\..\Undervolty'
    } | ConvertTo-Json -Depth 4)
    Set-Content -Path (Join-Path $msiPayloadDir 'install_manifest.json') -Value $msiManifestJson -Encoding utf8NoBOM

    if (-not $Quiet) {
        Write-Host "[4/5] Generating ICE38/ICE64-compliant WiX v5 source (Undervolty.wxs)..." -ForegroundColor Cyan
    }

    # Recursively build WiX <Directory> tree + explicit HKCU-keyed <Component> entries for every file & folder
    $dirIdMap = @{}
    $dirIdMap[''] = 'INSTALLFOLDER'
    $allCreatedDirIds = [System.Collections.Generic.List[string]]::new()
    $allCreatedDirIds.Add('LocalProgramsDir')
    $allCreatedDirIds.Add('INSTALLFOLDER')
    $dirCounter = 0

    $script:BuildDirXml = {
        param([string]$CurrentFullDir, [string]$RelPrefix, [int]$Indent)
        $sbLocal = [System.Text.StringBuilder]::new()
        $pad = ' ' * $Indent
        $subs = @(Get-ChildItem -Path $CurrentFullDir -Directory | Sort-Object Name)
        foreach ($sd in $subs) {
            $script:dirCounter++
            $rel = if ([string]::IsNullOrEmpty($RelPrefix)) { $sd.Name } else { "$RelPrefix\$($sd.Name)" }
            $dId = "Dir_$($script:dirCounter)"
            $dirIdMap[$rel] = $dId
            $allCreatedDirIds.Add($dId)
            $escName = Escape-XmlAttr $sd.Name
            $childXml = & $script:BuildDirXml $sd.FullName $rel ($Indent + 2)
            if ([string]::IsNullOrEmpty($childXml)) {
                [void]$sbLocal.AppendLine("$pad<Directory Id=`"$dId`" Name=`"$escName`" />")
            }
            else {
                [void]$sbLocal.AppendLine("$pad<Directory Id=`"$dId`" Name=`"$escName`">")
                [void]$sbLocal.Append($childXml)
                [void]$sbLocal.AppendLine("$pad</Directory>")
            }
        }
        return $sbLocal.ToString()
    }

    $nestedDirsXml = & $script:BuildDirXml $msiPayloadDir '' 10

    $compSb = [System.Text.StringBuilder]::new()
    $allFiles = @(Get-ChildItem -Path $msiPayloadDir -File -Recurse | Sort-Object FullName)
    $fileIdx = 0
    foreach ($f in $allFiles) {
        $fileIdx++
        $relDir = $f.Directory.FullName.Substring($msiPayloadDir.Length).TrimStart('\')
        $targetDirId = $dirIdMap[$relDir]
        $relFilePath = if ([string]::IsNullOrEmpty($relDir)) { $f.Name } else { "$relDir\$($f.Name)" }
        $cmpId = "Cmp_File_$fileIdx"
        $filId = "Fil_$fileIdx"
        $cmpGuid = New-DeterministicGuid -Seed "File|$relFilePath"
        $escSrc = Escape-XmlAttr $f.FullName

        [void]$compSb.AppendLine("      <Component Id=`"$cmpId`" Directory=`"$targetDirId`" Guid=`"$cmpGuid`">")
        [void]$compSb.AppendLine("        <RegistryValue Root=`"HKCU`" Key=`"Software\Undervolty\Components`" Name=`"$cmpId`" Type=`"integer`" Value=`"1`" KeyPath=`"yes`" />")
        [void]$compSb.AppendLine("        <File Id=`"$filId`" Source=`"$escSrc`" />")
        [void]$compSb.AppendLine("      </Component>")
    }

    # Explicit directory removal component (satisfies ICE64 for all per-user directories)
    $dirCleanGuid = New-DeterministicGuid -Seed 'DirCleanup'
    $rmFolderSb = [System.Text.StringBuilder]::new()
    $rmIdx = 0
    foreach ($dId in $allCreatedDirIds) {
        $rmIdx++
        [void]$rmFolderSb.AppendLine("        <RemoveFolder Id=`"RmDir_$rmIdx`" Directory=`"$dId`" On=`"uninstall`" />")
    }

    $metaGuid = New-DeterministicGuid -Seed 'AppMetadataReg'
    $startMenuGuid = New-DeterministicGuid -Seed 'StartMenuShortcut'
    $desktopGuid = New-DeterministicGuid -Seed 'DesktopShortcut'

    $escIco = Escape-XmlAttr $appIco
    $escLicRtf = Escape-XmlAttr $licenseRtf
    $escVer = Escape-XmlAttr $msiVersion
    $escShortVer = Escape-XmlAttr $Version

    $wxsContent = @"
<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs"
     xmlns:ui="http://wixtoolset.org/schemas/v4/wxs/ui">
  <Package Name="Undervolty"
           Manufacturer="Daniel Kaspo"
           Version="$escVer"
           UpgradeCode="$upgradeCodeGuid"
           Scope="perUser"
           InstallerVersion="500">

    <MajorUpgrade DowngradeErrorMessage="A newer version of [ProductName] is already installed." />
    <MediaTemplate EmbedCab="yes" CompressionLevel="high" />

    <Icon Id="UndervoltyIcon.exe" SourceFile="$escIco" />
    <Property Id="ARPPRODUCTICON" Value="UndervoltyIcon.exe" />
    <Property Id="ARPURLINFOABOUT" Value="https://github.com/NessDan/Undervolty" />
    <Property Id="ARPHELPLINK" Value="https://github.com/NessDan/Undervolty/issues" />
    <Property Id="ARPNOMODIFY" Value="1" />

    <ui:WixUI Id="WixUI_Minimal" />
    <WixVariable Id="WixUILicenseRtf" Value="$escLicRtf" />

    <Feature Id="MainFeature" Title="Undervolty" Level="1">
      <ComponentGroupRef Id="AppPayloadComponents" />
      <ComponentGroupRef Id="AppIntegrationComponents" />
    </Feature>
  </Package>

  <Fragment>
    <StandardDirectory Id="LocalAppDataFolder">
      <Directory Id="LocalProgramsDir" Name="Programs">
        <Directory Id="INSTALLFOLDER" Name="Undervolty">
$nestedDirsXml        </Directory>
      </Directory>
    </StandardDirectory>

    <StandardDirectory Id="ProgramMenuFolder">
      <Directory Id="AppProgramMenuDir" Name="Undervolty" />
    </StandardDirectory>

    <StandardDirectory Id="DesktopFolder" />
  </Fragment>

  <Fragment>
    <ComponentGroup Id="AppPayloadComponents">
$($compSb.ToString())    </ComponentGroup>

    <ComponentGroup Id="AppIntegrationComponents">
      <Component Id="Cmp_DirCleanup" Directory="INSTALLFOLDER" Guid="$dirCleanGuid">
        <RegistryValue Root="HKCU" Key="Software\Undervolty\Components" Name="DirCleanup" Type="integer" Value="1" KeyPath="yes" />
$($rmFolderSb.ToString())      </Component>

      <Component Id="Cmp_AppLocator" Directory="INSTALLFOLDER" Guid="$metaGuid">
        <RegistryValue Root="HKCU" Key="Software\Undervolty" Name="RepoRoot" Type="string" Value="[INSTALLFOLDER]" KeyPath="yes" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty" Name="DataRoot" Type="string" Value="[LocalAppDataFolder]Undervolty" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty" Name="ExePath" Type="string" Value="[INSTALLFOLDER]bin\Undervolty\Undervolty.exe" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty" Name="InstallMode" Type="string" Value="msi-peruser" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty" Name="Version" Type="string" Value="$escShortVer" />
      </Component>

      <Component Id="Cmp_StartMenuShortcut" Directory="AppProgramMenuDir" Guid="$startMenuGuid">
        <Shortcut Id="StartMenuShortcut"
                  Name="Undervolty"
                  Description="Undervolty AMD AM5 Curve Optimizer Control Center"
                  Target="[INSTALLFOLDER]bin\Undervolty\Undervolty.exe"
                  WorkingDirectory="INSTALLFOLDER"
                  Icon="UndervoltyIcon.exe" />
        <RemoveFolder Id="RmAppProgramMenuDir" Directory="AppProgramMenuDir" On="uninstall" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty\Components" Name="StartMenuShortcut" Type="integer" Value="1" KeyPath="yes" />
      </Component>

      <Component Id="Cmp_DesktopShortcut" Directory="DesktopFolder" Guid="$desktopGuid">
        <Shortcut Id="DesktopShortcut"
                  Name="Undervolty"
                  Description="Undervolty AMD AM5 Curve Optimizer Control Center"
                  Target="[INSTALLFOLDER]bin\Undervolty\Undervolty.exe"
                  WorkingDirectory="INSTALLFOLDER"
                  Icon="UndervoltyIcon.exe" />
        <RegistryValue Root="HKCU" Key="Software\Undervolty\Components" Name="DesktopShortcut" Type="integer" Value="1" KeyPath="yes" />
      </Component>
    </ComponentGroup>
  </Fragment>
</Wix>
"@

    $wxsPath = Join-Path $OutputDir 'Undervolty.wxs'
    Set-Content -Path $wxsPath -Value $wxsContent -Encoding utf8NoBOM
    # Validate generated WiX XML is well-formed
    $null = [xml](Get-Content -Path $wxsPath -Raw)

    # 5. Compile dist\Undervolty-Setup.msi via WiX v5 (WixToolset.Sdk/5.0.2) when -RequireMsi is set or wix.exe is installed
    $msiPath = Join-Path $OutputDir 'Undervolty-Setup.msi'
    if (Test-Path -Path $msiPath) { Remove-Item -Path $msiPath -Force }
    $artifacts = [System.Collections.Generic.List[string]]::new()

    $wixCmd = Get-Command -Name 'wix' -ErrorAction SilentlyContinue
    if ($null -eq $wixCmd) {
        $globalWix = Join-Path $env:USERPROFILE '.dotnet\tools\wix.exe'
        if (Test-Path -Path $globalWix) {
            $wixCmd = Get-Command -Name $globalWix -ErrorAction SilentlyContinue
        }
    }

    if ($RequireMsi -or ($null -ne $wixCmd)) {
        $wixProjDir = Join-Path $stageRoot 'wixproj'
        New-Item -ItemType Directory -Force -Path $wixProjDir | Out-Null
        Copy-Item -Path $wxsPath -Destination (Join-Path $wixProjDir 'Undervolty.wxs') -Force
        $smuNugetCfg = Join-Path $repoRoot 'src\SmuCtl\nuget.config'
        if (Test-Path -Path $smuNugetCfg) {
            Copy-Item -Path $smuNugetCfg -Destination (Join-Path $wixProjDir 'nuget.config') -Force
        }
        $wixProjXml = @"
<Project Sdk="WixToolset.Sdk/5.0.2">
  <PropertyGroup>
    <OutputType>Package</OutputType>
    <InstallerPlatform>x64</InstallerPlatform>
    <OutputName>Undervolty-Setup</OutputName>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="WixToolset.UI.wixext" Version="5.0.2" />
  </ItemGroup>
</Project>
"@
        $wixProjPath = Join-Path $wixProjDir 'Undervolty.wixproj'
        Set-Content -Path $wixProjPath -Value $wixProjXml -Encoding utf8NoBOM

        if (-not $Quiet) {
            Write-Host "[5/5] Compiling Undervolty-Setup.msi via WixToolset.Sdk/5.0.2 (dotnet build)..." -ForegroundColor Cyan
        }
        $wixBuildLines = @(& dotnet build $wixProjPath -c Release --nologo 2>&1 | ForEach-Object { $_.ToString() })
        $wixBuildExit = $LASTEXITCODE
        if ($wixBuildExit -ne 0) {
            foreach ($line in $wixBuildLines) {
                Write-Host $line
            }
            if ($env:GITHUB_ACTIONS -eq 'true') {
                $errLines = @($wixBuildLines | Where-Object { $_ -match '(?i)\berror\b|WIX\d+|ICE\d+|MSB\d+' } | Select-Object -First 15)
                if ($errLines.Count -eq 0) {
                    $errLines = @($wixBuildLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 10)
                }
                foreach ($el in $errLines) {
                    Write-Host "::error::$el"
                }
            }
            throw "WixToolset.Sdk MSI build failed with exit code $wixBuildExit"
        }

        $builtMsi = Get-ChildItem -Path (Join-Path $wixProjDir 'bin') -Filter 'Undervolty-Setup.msi' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $builtMsi) {
            if ($env:GITHUB_ACTIONS -eq 'true') {
                Write-Host "::error::WixToolset.Sdk build succeeded but Undervolty-Setup.msi was not found under $wixProjDir\bin"
            }
            throw "WixToolset.Sdk build succeeded but Undervolty-Setup.msi was not found under $wixProjDir\bin"
        }
        Copy-Item -Path $builtMsi.FullName -Destination $msiPath -Force

        $prodCode = Read-MsiProperty -MsiPath $msiPath -PropertyName 'ProductCode'
        $upgCode  = Read-MsiProperty -MsiPath $msiPath -PropertyName 'UpgradeCode'
        $msiSha   = (Get-FileHash -Path $msiPath -Algorithm SHA256).Hash.ToUpperInvariant()

        $metaObj = [ordered]@{
            version     = $Version
            msiVersion  = $msiVersion
            productCode = $prodCode
            upgradeCode = $upgCode
            msiSha256   = $msiSha
            scope       = 'user'
            arch        = 'x64'
            builtUtc    = [DateTime]::UtcNow.ToString('O')
        }
        Set-Content -Path (Join-Path $OutputDir 'msi-metadata.json') -Value ($metaObj | ConvertTo-Json -Depth 4) -Encoding utf8NoBOM
        $artifacts.Add($msiPath)
        if (-not $Quiet) {
            Write-Host "[OK] Built Undervolty-Setup.msi (ProductCode=$prodCode, UpgradeCode=$upgCode)" -ForegroundColor Green
        }
    }
    elseif (-not $Quiet) {
        Write-Host "[5/5] WiX v5 build skipped in offline local mode — validated Undervolty.wxs XML cleanly (pass -RequireMsi or run CI on release tags to build Undervolty-Setup.msi)." -ForegroundColor Yellow
    }

    $artifacts.Add($portableZip)
    $artifacts.Add($smuZip)

    $sumLines = foreach ($a in $artifacts) {
        $hash = (Get-FileHash -Path $a -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $(Split-Path -Leaf $a)"
    }
    Set-Content -Path (Join-Path $OutputDir 'SHA256SUMS.txt') -Value ($sumLines -join "`n") -Encoding utf8NoBOM
}
finally {
    if (Test-Path -Path $stageRoot) {
        Remove-Item -Path $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$sw.Stop()
if (-not $Quiet) {
    $portMb = [Math]::Round((Get-Item -Path (Join-Path $OutputDir 'Undervolty-Portable-win-x64.zip')).Length / 1MB, 2)
    Write-Host ""
    Write-Host ("[OK] Built Undervolty Release Artifacts in {0}s:" -f [Math]::Round($sw.Elapsed.TotalSeconds, 1)) -ForegroundColor Green
    if (Test-Path -Path (Join-Path $OutputDir 'Undervolty-Setup.msi')) {
        $msiMb = [Math]::Round((Get-Item -Path (Join-Path $OutputDir 'Undervolty-Setup.msi')).Length / 1MB, 2)
        Write-Host "     Undervolty-Setup.msi            : $msiMb MB" -ForegroundColor Cyan
    }
    Write-Host "     Undervolty-Portable-win-x64.zip : $portMb MB" -ForegroundColor Cyan
    Write-Host "     WiX v5 Source                   : $(Join-Path $OutputDir 'Undervolty.wxs')" -ForegroundColor Gray
    Write-Host "     Output Directory                : $OutputDir" -ForegroundColor Gray
}
exit 0

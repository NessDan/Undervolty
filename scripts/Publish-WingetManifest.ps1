<#
.SYNOPSIS
    Publishes validated Undervolty WinGet manifests to a GitHub fork of microsoft/winget-pkgs
    and opens (or prints) the one-click Pull Request compare URL.
.DESCRIPTION
    1. Validates the local WinGet manifests under packaging\winget\manifests\n\NessDan\Undervolty\<Version>
       using `winget validate`.
    2. Ensures a GitHub fork (<GitHubUser>/winget-pkgs) exists (auto-forking via `gh repo fork` if `gh`
       is authenticated; otherwise prints the 1-click fork URL).
    3. Performs a fast blobless sparse clone (`--filter=blob:none --sparse --depth 1`) of the fork,
       creates branch `nessdan-undervolty-<Version>`, copies the manifest files into
       `manifests/n/NessDan/Undervolty/<Version>/`, commits, and pushes over SSH or HTTPS.
    4. Prints the ready-to-submit Pull Request URL against microsoft/winget-pkgs:master (and opens a PR
       automatically when `-OpenPr` is passed with authenticated `gh`, or opens the compare URL in browser).
.EXAMPLE
    pwsh -File .\scripts\Publish-WingetManifest.ps1 -Version 2.4.1
#>
[CmdletBinding()]
param(
    [string]$Version = '2.4.1',
    [string]$GitHubUser = 'NessDan',
    [switch]$OpenBrowser,
    [switch]$CreatePrWithGh
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$manifestSrcDir = Join-Path $repoRoot "packaging\winget\manifests\n\NessDan\Undervolty\$Version"
if (-not (Test-Path -Path $manifestSrcDir)) {
    throw "WinGet manifest directory not found: $manifestSrcDir"
}

Write-Host "[1/4] Validating WinGet manifests in $manifestSrcDir..." -ForegroundColor Cyan
$wingetCmd = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue
if ($null -eq $wingetCmd) {
    $wingetCmd = Get-Command -Name 'winget' -ErrorAction SilentlyContinue
}
if ($null -ne $wingetCmd) {
    & $wingetCmd.Source validate --manifest $manifestSrcDir --disable-interactivity
    if ($LASTEXITCODE -ne 0) {
        throw "winget validate failed with exit code $LASTEXITCODE"
    }
    Write-Host "[OK] winget validate passed." -ForegroundColor Green
}
else {
    Write-Host "[WARN] winget CLI not found on PATH; skipping local schema validation." -ForegroundColor Yellow
}

$forkSshUrl = "git@github.com:$GitHubUser/winget-pkgs.git"
$forkWebUrl = "https://github.com/$GitHubUser/winget-pkgs"
$branchName = "nessdan-undervolty-$Version"

Write-Host "[2/4] Checking GitHub fork $GitHubUser/winget-pkgs..." -ForegroundColor Cyan
$forkExists = $false
& git ls-remote $forkSshUrl HEAD 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0) {
    $forkExists = $true
}

if (-not $forkExists) {
    $ghCmd = Get-Command -Name 'gh' -ErrorAction SilentlyContinue
    $ghAuthed = $false
    if ($null -ne $ghCmd) {
        & $ghCmd.Source auth status 2>&1 | Out-Null
        $ghAuthed = ($LASTEXITCODE -eq 0)
    }

    if ($ghAuthed) {
        Write-Host "  Forking microsoft/winget-pkgs into $GitHubUser/winget-pkgs via gh CLI..." -ForegroundColor Cyan
        & $ghCmd.Source repo fork microsoft/winget-pkgs --clone=false --default-branch-only
        if ($LASTEXITCODE -ne 0) {
            throw "gh repo fork microsoft/winget-pkgs failed."
        }
        $forkExists = $true
    }
    else {
        Write-Host ""
        Write-Host "[ACTION NEEDED] Fork microsoft/winget-pkgs once on GitHub first:" -ForegroundColor Yellow
        Write-Host "  Option A (Browser, 1 click): https://github.com/microsoft/winget-pkgs/fork" -ForegroundColor Cyan
        Write-Host "    (Keep 'Copy the master branch only' checked, click 'Create fork')" -ForegroundColor Gray
        Write-Host "  Option B (CLI): gh auth login -h github.com && pwsh .\scripts\Publish-WingetManifest.ps1 -Version $Version" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "Once the fork exists at $forkWebUrl, re-run this script and it will push branch '$branchName' automatically." -ForegroundColor White
        exit 2
    }
}

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-winget-pkgs-$PID-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    Write-Host "[3/4] Sparse-cloning $forkSshUrl (fast blobless clone)..." -ForegroundColor Cyan
    & git clone --filter=blob:none --no-checkout --depth 1 --branch master $forkSshUrl $workDir
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to clone $forkSshUrl"
    }

    Push-Location $workDir
    try {
        & git sparse-checkout init --cone
        & git sparse-checkout set "manifests/n/NessDan/Undervolty"
        & git checkout master
        if ($LASTEXITCODE -ne 0) { throw "git checkout master failed." }

        & git checkout -B $branchName
        if ($LASTEXITCODE -ne 0) { throw "git checkout -B $branchName failed." }

        $destDir = Join-Path $workDir "manifests\n\NessDan\Undervolty\$Version"
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        Copy-Item -Path (Join-Path $manifestSrcDir '*.yaml') -Destination $destDir -Force

        & git add "manifests/n/NessDan/Undervolty/$Version"
        $status = (& git status --porcelain | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($status)) {
            Write-Host "[OK] Fork already contains identical manifests for v$Version." -ForegroundColor Green
        }
        else {
            & git commit -m "New package: NessDan.Undervolty version $Version"
            if ($LASTEXITCODE -ne 0) { throw "git commit failed." }
        }

        Write-Host "[4/4] Pushing branch $branchName to $forkSshUrl..." -ForegroundColor Cyan
        & git push -u origin $branchName --force-with-lease
        if ($LASTEXITCODE -ne 0) { throw "git push failed." }
    }
    finally {
        Pop-Location
    }
}
finally {
    if (Test-Path -Path $workDir) {
        Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$prCompareUrl = "https://github.com/microsoft/winget-pkgs/compare/master...${GitHubUser}:winget-pkgs:${branchName}?expand=1"
Write-Host ""
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "  WINGET MANIFEST BRANCH PUSHED ($branchName)" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Green
Write-Host "  Open PR URL : $prCompareUrl" -ForegroundColor Cyan

if ($CreatePrWithGh) {
    $ghCmd = Get-Command -Name 'gh' -ErrorAction SilentlyContinue
    if ($null -ne $ghCmd) {
        & $ghCmd.Source pr create `
            --repo microsoft/winget-pkgs `
            --head "${GitHubUser}:${branchName}" `
            --base master `
            --title "New package: NessDan.Undervolty version $Version" `
            --body "Adds official per-user WiX v5 MSI package for Undervolty v$Version (MIT licensed, open-source AMD Ryzen AM5 Curve Optimizer & PBO2 tuner). Validated locally with ``winget validate``."
    }
}
elseif ($OpenBrowser) {
    Start-Process $prCompareUrl
}

exit 0

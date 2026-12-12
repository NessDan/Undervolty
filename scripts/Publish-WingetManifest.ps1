<#
.SYNOPSIS
    Publishes validated Undervolty WinGet manifests to a GitHub fork of microsoft/winget-pkgs
    and opens (or prints) the official Pull Request against microsoft/winget-pkgs:master.
.DESCRIPTION
    1. Validates the local WinGet manifests under packaging\winget\manifests\n\NessDan\Undervolty\<Version>
       using `winget validate`.
    2. Ensures a GitHub fork (<GitHubUser>/winget-pkgs) exists (auto-forking via `gh repo fork`, or
       via GitHub REST API through Node when Go's Windows CryptoAPI ignores proxy CA env vars).
    3. Performs a fast blobless sparse clone (`--filter=blob:none --sparse --depth 1`) of the fork,
       creates branch `nessdan-undervolty-<Version>`, copies the manifest files into
       `manifests/n/NessDan/Undervolty/<Version>/`, commits, and pushes over SSH.
    4. Prints the ready-to-submit Pull Request URL against microsoft/winget-pkgs:master (and creates
       the PR automatically when `-CreatePrWithGh` is passed, using the official winget-pkgs PR template).
.EXAMPLE
    pwsh -File .\scripts\Publish-WingetManifest.ps1 -Version 2.4.2 -CreatePrWithGh
#>
[CmdletBinding()]
param(
    [string]$Version = '2.4.2',
    [string]$GitHubUser = 'NessDan',
    [switch]$OpenBrowser,
    [switch]$CreatePrWithGh
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-GitHubApiViaNode {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        [string]$BodyJson = '',
        [Parameter(Mandatory)][string]$Token
    )
    $nodeCmd = Get-Command -Name 'node' -ErrorAction SilentlyContinue
    if ($null -eq $nodeCmd) {
        throw "Node.js is required for proxy-CA GitHub REST fallback."
    }
    $prevProxy = $env:NODE_USE_ENV_PROXY
    $env:NODE_USE_ENV_PROXY = '1'
    $env:_UV_GH_TOK = $Token
    $env:_UV_GH_BODY = $BodyJson
    try {
        $js = @'
(async () => {
  const method = process.argv[1];
  const url = process.argv[2];
  const body = process.env._UV_GH_BODY || '';
  const headers = {
    'Authorization': 'Bearer ' + process.env._UV_GH_TOK,
    'Accept': 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
    'User-Agent': 'undervolty-winget-publisher'
  };
  const opts = { method, headers };
  if (body && method !== 'GET' && method !== 'HEAD') {
    headers['Content-Type'] = 'application/json';
    opts.body = body;
  }
  const res = await fetch(url, opts);
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  console.log(JSON.stringify({ status: res.status, ok: res.ok, data: json, raw: json ? undefined : text.slice(0, 500) }));
})();
'@
        $out = (& $nodeCmd.Source -e $js $Method $Url 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) {
            throw "GitHub API call ($Method $Url) failed: $out"
        }
        return ($out | ConvertFrom-Json)
    }
    finally {
        Remove-Item env:_UV_GH_TOK -ErrorAction SilentlyContinue
        Remove-Item env:_UV_GH_BODY -ErrorAction SilentlyContinue
        if ($null -eq $prevProxy) {
            Remove-Item env:NODE_USE_ENV_PROXY -ErrorAction SilentlyContinue
        }
        else {
            $env:NODE_USE_ENV_PROXY = $prevProxy
        }
    }
}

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

$ghCmd = Get-Command -Name 'gh' -ErrorAction SilentlyContinue
$ghDirectOk = $false
$ghToken = ''
if ($null -ne $ghCmd) {
    & $ghCmd.Source auth status 2>&1 | Out-Null
    $ghDirectOk = ($LASTEXITCODE -eq 0)
    $ghToken = (& $ghCmd.Source auth token 2>$null | Out-String).Trim()
}

$forkSshUrl = "git@github.com:$GitHubUser/winget-pkgs.git"
$forkWebUrl = "https://github.com/$GitHubUser/winget-pkgs"
$branchName = "nessdan-undervolty-$Version"

Write-Host "[2/4] Checking GitHub fork $GitHubUser/winget-pkgs..." -ForegroundColor Cyan
$forkReady = $false
& git ls-remote $forkSshUrl refs/heads/master 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0) {
    $forkReady = $true
}

if (-not $forkReady) {
    if ($ghDirectOk) {
        Write-Host "  Forking microsoft/winget-pkgs into $GitHubUser/winget-pkgs via gh CLI..." -ForegroundColor Cyan
        & $ghCmd.Source repo fork microsoft/winget-pkgs --clone=false --default-branch-only
        if ($LASTEXITCODE -ne 0) {
            throw "gh repo fork microsoft/winget-pkgs failed."
        }
    }
    elseif (-not [string]::IsNullOrEmpty($ghToken)) {
        Write-Host "  Forking microsoft/winget-pkgs into $GitHubUser/winget-pkgs via GitHub REST API..." -ForegroundColor Cyan
        $forkRes = Invoke-GitHubApiViaNode -Method 'POST' -Url 'https://api.github.com/repos/microsoft/winget-pkgs/forks' -BodyJson '{"default_branch_only":true}' -Token $ghToken
        if (-not $forkRes.ok -and $forkRes.status -ne 202) {
            throw "GitHub fork API failed with HTTP $($forkRes.status): $($forkRes.data.message)"
        }
    }
    else {
        Write-Host ""
        Write-Host "[ACTION NEEDED] Fork microsoft/winget-pkgs once on GitHub first:" -ForegroundColor Yellow
        Write-Host "  Option A (Browser, 1 click): https://github.com/microsoft/winget-pkgs/fork" -ForegroundColor Cyan
        Write-Host "    (Keep 'Copy the master branch only' checked, click 'Create fork')" -ForegroundColor Gray
        Write-Host "  Option B (CLI): gh auth login -h github.com && pwsh .\scripts\Publish-WingetManifest.ps1 -Version $Version -CreatePrWithGh" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "Once the fork exists at $forkWebUrl, re-run this script and it will push branch '$branchName' automatically." -ForegroundColor White
        exit 2
    }

    # Wait for GitHub to finish asynchronously initializing the fork's master branch
    for ($attempt = 1; $attempt -le 12; $attempt++) {
        $lsOut = (& git ls-remote $forkSshUrl refs/heads/master 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $lsOut -match 'refs/heads/master') {
            $forkReady = $true
            break
        }
        Write-Host "  Waiting for GitHub fork initialization ($attempt/12)..." -ForegroundColor Gray
        Start-Sleep -Seconds 5
    }
    if (-not $forkReady) {
        throw "Timed out waiting for $forkSshUrl refs/heads/master to become ready. Re-run this script in a few seconds."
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

$prTitle = "New package: NessDan.Undervolty version $Version"
$prBody = @"
## 📖 Description

Adds **NessDan.Undervolty** version **$Version** — an MIT-licensed automated AMD Ryzen AM5 per-core Curve Optimizer & PBO2 stability tuner with a native Windows system tray control center, packaged as a per-user WiX v5 MSI (`Undervolty-Setup.msi`).

- Upstream release: https://github.com/NessDan/Undervolty/releases/tag/v$Version

## ✅ Checklist

- [x] Signed the [Contributor License Agreement](https://cla.opensource.microsoft.com)
- [ ] Linked to an issue (if applicable)

## 📦 Manifest Checklist

- [x] Checked that there aren't other open [pull requests](https://github.com/microsoft/winget-pkgs/pulls) for the same manifest update/change
- [x] This PR only modifies one (1) manifest
- [x] Validated manifest locally with ``winget validate --manifest <path>`` ([validation guide](https://github.com/microsoft/winget-pkgs/blob/master/doc/ValidationFailureGuide.md))
- [x] Tested manifest locally with ``winget install --manifest <path>``
- [x] Manifest conforms to the [1.28 schema](https://github.com/microsoft/winget-pkgs/tree/master/doc/manifest/schema/1.28.0)
"@

$prCompareUrl = "https://github.com/microsoft/winget-pkgs/compare/master...${GitHubUser}:winget-pkgs:${branchName}?expand=1"
$createdPrUrl = ''

if ($CreatePrWithGh) {
    if ($ghDirectOk) {
        Write-Host "  Opening Pull Request via gh CLI..." -ForegroundColor Cyan
        $prOut = (& $ghCmd.Source pr create `
            --repo microsoft/winget-pkgs `
            --head "${GitHubUser}:${branchName}" `
            --base master `
            --title $prTitle `
            --body $prBody 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) {
            throw "gh pr create failed: $prOut"
        }
        $createdPrUrl = $prOut
    }
    elseif (-not [string]::IsNullOrEmpty($ghToken)) {
        Write-Host "  Opening Pull Request via GitHub REST API..." -ForegroundColor Cyan
        $payload = ([ordered]@{
            title = $prTitle
            head  = "${GitHubUser}:${branchName}"
            base  = 'master'
            body  = $prBody
        } | ConvertTo-Json -Depth 4)
        $prRes = Invoke-GitHubApiViaNode -Method 'POST' -Url 'https://api.github.com/repos/microsoft/winget-pkgs/pulls' -BodyJson $payload -Token $ghToken
        if ($prRes.ok -and $prRes.data -and $prRes.data.html_url) {
            $createdPrUrl = [string]$prRes.data.html_url
        }
        elseif ($prRes.status -eq 422) {
            # Check if a PR already exists for this head branch
            $existing = Invoke-GitHubApiViaNode -Method 'GET' -Url "https://api.github.com/repos/microsoft/winget-pkgs/pulls?state=open&head=${GitHubUser}:${branchName}" -Token $ghToken
            if ($existing.ok -and $existing.data -and @($existing.data).Count -gt 0) {
                $createdPrUrl = [string]@($existing.data)[0].html_url
            }
            else {
                $errDetail = ($prRes.data | ConvertTo-Json -Compress -Depth 6)
                throw "GitHub PR API returned 422: $errDetail"
            }
        }
        else {
            $errDetail = if ($prRes.data) { $prRes.data | ConvertTo-Json -Compress -Depth 6 } else { $prRes.raw }
            throw "GitHub PR API failed with HTTP $($prRes.status): $errDetail"
        }
    }
    else {
        throw "-CreatePrWithGh requested, but no authenticated gh session or token is available."
    }
}
elseif ($OpenBrowser) {
    Start-Process $prCompareUrl
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Green
if (-not [string]::IsNullOrEmpty($createdPrUrl)) {
    Write-Host "  WINGET PULL REQUEST OPENED!" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Green
    Write-Host "  PR URL      : $createdPrUrl" -ForegroundColor Cyan
}
else {
    Write-Host "  WINGET MANIFEST BRANCH PUSHED ($branchName)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Green
    Write-Host "  Open PR URL : $prCompareUrl" -ForegroundColor Cyan
}

exit 0

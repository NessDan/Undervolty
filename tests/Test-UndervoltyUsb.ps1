#Requires -Version 7.0
<#
.SYNOPSIS
    Cross-Ecosystem Automated Verification Suite for Undervolty USB
    (Linux Python Appliance <-> Windows Undervolty ProfileVault / UV1 / Cloud BIOS Page / Safety Guards).

.DESCRIPTION
    100% isolated using temp directories and -RuntimeRootOverride; never touches
    %LOCALAPPDATA%\Undervolty or any live host tuning processes.
#>
[CmdletBinding()]
param(
    [switch]$IncludeWslBuildAndQemu,
    [string]$WslDistro = 'Ubuntu'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("undervolty-usb-test-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

$passed = 0
$failed = 0

function Assert-Check {
    param([bool]$Condition, [string]$Label)
    if ($Condition) {
        $script:passed++
        Write-Host "  [PASS] $Label" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "  [FAIL] $Label" -ForegroundColor Red
        throw "Assertion failed: $Label"
    }
}

try {
    Write-Host ""
    Write-Host "=== Undervolty USB — Cross-Ecosystem Verification Suite ===" -ForegroundColor Cyan

    . (Join-Path $repoRoot 'scripts\lib\Config.ps1')
    . (Join-Path $repoRoot 'scripts\lib\QrCode.ps1')
    . (Join-Path $repoRoot 'scripts\lib\ReportGenerator.ps1')
    . (Join-Path $repoRoot 'scripts\lib\Telemetry.ps1')
    . (Join-Path $repoRoot 'scripts\lib\ProfileVault.ps1')

    # 1. Run Python appliance simulator to generate real USB exports (.uvprofile.json, state.json, UV1, /b?... URL)
    $usbMockRoot = Join-Path $tempRoot 'usb_uvdata\undervolty'
    $pyExe = (Get-Command python3 -ErrorAction SilentlyContinue)?.Source
    if (-not $pyExe) { $pyExe = (Get-Command python -ErrorAction SilentlyContinue)?.Source }

    $wslPath = "/mnt/" + $repoRoot.Substring(0, 1).ToLowerInvariant() + $repoRoot.Substring(2).Replace('\', '/')
    $wslUsbMock = "/mnt/" + $usbMockRoot.Substring(0, 1).ToLowerInvariant() + $usbMockRoot.Substring(2).Replace('\', '/')

    Write-Host "[1/6] Generating real Undervolty USB exports via Python 8-phase orchestrator & shift-left bare-metal guards..." -ForegroundColor Cyan
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        & wsl.exe -d $WslDistro -u root -- bash -lc "python3 '$wslPath/usb-os/tests/test_undervolty_usb.py' && python3 '$wslPath/usb-os/app/undervolty_orchestrator.py' --data-root '$wslUsbMock' --profile SelfTest --fresh --simulate"
        Assert-Check ($LASTEXITCODE -eq 0) "WSL2 Python unit tests + simulated 8-phase USB export succeeded"
    } elseif ($pyExe) {
        & $pyExe (Join-Path $repoRoot 'usb-os\tests\test_undervolty_usb.py')
        Assert-Check ($LASTEXITCODE -eq 0) "Local Python unit tests succeeded"
        & $pyExe (Join-Path $repoRoot 'usb-os\app\undervolty_orchestrator.py') --data-root $usbMockRoot --profile SelfTest --fresh --simulate
        Assert-Check ($LASTEXITCODE -eq 0) "Local Python 8-phase USB export succeeded"
    } else {
        throw "Neither WSL2 nor local Python 3 found to run usb-os tests."
    }

    # 2. Cross-ecosystem UV1 codec check: Python encoder -> Windows PowerShell ProfileVault decoder!
    Write-Host "[2/6] Testing Python UV1:... transfer code -> Windows PowerShell decoder..." -ForegroundColor Cyan
    $uv1Path = Join-Path $usbMockRoot 'exports\transfer_code.txt'
    Assert-Check (Test-Path -Path $uv1Path) "transfer_code.txt exists on mock USB"
    $uv1Code = (Get-Content -Path $uv1Path -Raw).Trim()
    Assert-Check ($uv1Code.StartsWith('UV1:')) "UV1 transfer code starts with 'UV1:'"

    $decoded = ConvertFrom-UndervoltyTransferCode -TransferCode $uv1Code
    Assert-Check ($decoded.Version -eq 1) "PowerShell decoded UV1 schema version = 1"
    Assert-Check ($decoded.PhysicalCores -eq 8) "PowerShell decoded exact core count (8 cores)"
    Assert-Check ($decoded.CoOffsets.Count -eq 8) "PowerShell decoded all 8 per-core CO offsets"
    Assert-Check ($decoded.CurveShaperSpec -match '(?:med|high):0,-\d+,-\d+') "PowerShell preserved Zen 5 Curve Shaper spec ($($decoded.CurveShaperSpec))"

    # 3. Cross-ecosystem Import-UndervoltyUsb.ps1 -> isolated Windows Undervolty vault + Activate + Apply script
    Write-Host "[3/6] Testing Import-UndervoltyUsb.ps1 into isolated Windows runtime root..." -ForegroundColor Cyan
    $winRuntime = Join-Path $tempRoot 'win_runtime'
    $impJson = & (Join-Path $repoRoot 'scripts\Import-UndervoltyUsb.ps1') `
        -UsbPath $usbMockRoot -RuntimeRootOverride $winRuntime -Activate -AddSafetyMargin 1 -ForceCpuMismatch -Json
    Assert-Check ($LASTEXITCODE -eq 0) "Import-UndervoltyUsb.ps1 exited 0"
    $impObj = $impJson | ConvertFrom-Json
    Assert-Check ([bool]$impObj.ok) "Import-UndervoltyUsb.ps1 returned ok=true (profileId=$($impObj.profileId), avgCo=$($impObj.avgCo))"
    Assert-Check ([bool]$impObj.activated) "Imported USB profile activated cleanly in Windows Undervolty"
    Assert-Check (Test-Path -Path (Join-Path $winRuntime 'reports\Apply-FinalOverclock.ps1')) "Windows Apply-FinalOverclock.ps1 generated from USB tune"
    Assert-Check (Test-Path -Path (Join-Path $winRuntime 'reports\dashboard.html')) "Windows offline dashboard.html generated from USB tune"

    # Also verify direct UV1 import into Windows ProfileVault
    $cfgIso = Get-UndervoltConfig -RuntimeRootOverride $winRuntime
    $uv1Imported = Import-UndervoltyTransferCode -Config $cfgIso -TransferCode $uv1Code -Name 'UV1 Direct Import Test'
    Assert-Check ($uv1Imported['id'] -eq 'uv1-direct-import-test') "Direct UV1 import saved cleanly to Windows Profile Vault"

    # 4. Cross-ecosystem Phone BIOS URL check against Cloudflare worker biosPage.mjs!
    Write-Host "[4/6] Verifying USB /b?... Phone BIOS URL renders cleanly via cloud/src/biosPage.mjs..." -ForegroundColor Cyan
    $biosUrlPath = Join-Path $usbMockRoot 'exports\bios_qr_url.txt'
    $biosUrl = (Get-Content -Path $biosUrlPath -Raw).Trim()
    Assert-Check ($biosUrl -match '/b\?.*h=[0-9a-f]{16}') "BIOS QR URL contains valid hex-encoded 8-core CO payload"

    if (Get-Command node -ErrorAction SilentlyContinue) {
        $biosMod = (Join-Path $repoRoot 'cloud\undervolty-telemetry\src\biosPage.mjs').Replace('\', '/')
        $nodeOut = & node --input-type=module -e "import { renderBiosCheatSheetHtml } from 'file:///$biosMod'; const html = renderBiosCheatSheetHtml(new URL(process.argv[1])); if (!html.includes('Core 0') || !html.includes('Core 7') || !html.includes('ASUS')) { process.exit(2); } console.log('BIOS_RENDER_OK:' + html.length);" $biosUrl
        Assert-Check ($LASTEXITCODE -eq 0 -and $nodeOut -match 'BIOS_RENDER_OK:') "biosPage.mjs rendered USB /b?... URL cleanly ($nodeOut)"
    }

    # 5. Shift-Left Headless Browser Audit of USB Phone Control Center & SSR BIOS (360/390/412/1280)
    Write-Host "[5/6] Running headless Edge/Chrome Shift-Left audit of USB Phone Web UI (Invoke-UsbWebUiAudit.mjs)..." -ForegroundColor Cyan
    if (Get-Command node -ErrorAction SilentlyContinue) {
        & node (Join-Path $repoRoot 'tests\Invoke-UsbWebUiAudit.mjs') --wsl-distro $WslDistro
        Assert-Check ($LASTEXITCODE -eq 0) "Headless USB Phone Web UI & Mobile Shift-Left audit passed"
    } else {
        Write-Host "  [SKIP] node not found; skipped Invoke-UsbWebUiAudit.mjs" -ForegroundColor Yellow
    }

    # 6. Verify New-UndervoltyUsb.ps1 -ListDrives works under StrictMode & safety guard genuinely blocks Disk 0 (full & -UpdateBootOnly)
    Write-Host "[6/6] Testing New-UndervoltyUsb.ps1 -ListDrives & non-USB Disk 0 safety block (full & -UpdateBootOnly)..." -ForegroundColor Cyan
    & (Join-Path $repoRoot 'scripts\New-UndervoltyUsb.ps1') -ListDrives | Out-Null
    Assert-Check ($LASTEXITCODE -eq 0) "New-UndervoltyUsb.ps1 -ListDrives exited cleanly under StrictMode"
    # Stage dummy boot files so New-UndervoltyUsb.ps1 CANNOT fail early on missing files — MUST hit SAFETY BLOCK!
    $dummyStage = Join-Path $tempRoot 'dummy-dist\usb-boot-files'
    New-Item -ItemType Directory -Force -Path (Join-Path $dummyStage 'EFI\BOOT'), (Join-Path $dummyStage 'boot\grub') | Out-Null
    Set-Content -Path (Join-Path $dummyStage 'EFI\BOOT\BOOTX64.EFI') -Value 'stub'
    Set-Content -Path (Join-Path $dummyStage 'boot\vmlinuz') -Value 'stub'
    Set-Content -Path (Join-Path $dummyStage 'boot\initramfs.img') -Value 'stub'
    Set-Content -Path (Join-Path $dummyStage 'boot\.undervolty-usb-boot') -Value 'stub'
    Set-Content -Path (Join-Path $dummyStage 'boot\grub\grub.cfg') -Value 'stub'
    $blocked = $false
    $blockMsg = ''
    try {
        & (Join-Path $repoRoot 'scripts\New-UndervoltyUsb.ps1') -DiskNumber 0 -DistDir (Join-Path $tempRoot 'dummy-dist') -WhatIf -ErrorAction Stop | Out-Null
    } catch {
        $blockMsg = $_.Exception.Message
        if ($blockMsg -match 'SAFETY BLOCK') {
            $blocked = $true
        }
    }
    Assert-Check $blocked "New-UndervoltyUsb.ps1 triggered explicit SAFETY BLOCK on Disk 0 ($blockMsg)"

    $blockedUpd = $false
    $blockUpdMsg = ''
    try {
        & (Join-Path $repoRoot 'scripts\New-UndervoltyUsb.ps1') -DiskNumber 0 -UpdateBootOnly -DistDir (Join-Path $tempRoot 'dummy-dist') -WhatIf -ErrorAction Stop | Out-Null
    } catch {
        $blockUpdMsg = $_.Exception.Message
        if ($blockUpdMsg -match 'SAFETY BLOCK') {
            $blockedUpd = $true
        }
    }
    Assert-Check $blockedUpd "New-UndervoltyUsb.ps1 -UpdateBootOnly triggered explicit SAFETY BLOCK on Disk 0 ($blockUpdMsg)"

    if ($IncludeWslBuildAndQemu) {
        Write-Host "[EXTRA] Running full WSL2 ISO/IMG build + QEMU UEFI/Ring-0 boot verification..." -ForegroundColor Cyan
        & (Join-Path $repoRoot 'scripts\Build-UndervoltyUsb.ps1') -WslDistro $WslDistro -OutDir (Join-Path $tempRoot 'dist') -RunQemuTest
        Assert-Check ($LASTEXITCODE -eq 0) "Full WSL2 ISO/IMG build + QEMU end-to-end boot verification passed"
    }

    Write-Host ""
    Write-Host "ALL UNDERVOLTY USB TESTS PASSED ($passed checks, $failed failed)!" -ForegroundColor Green
}
finally {
    if (Test-Path -Path $tempRoot) {
        Remove-Item -Path $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

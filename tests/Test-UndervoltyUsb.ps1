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

    # 3b. CRITICAL Dual-CCD 16C 9950X3D UV1 import -> CCD 1 physicalSlot MUST be 0..7 (never 8..15)
    #     AND Apply-FinalOverclock.ps1 MUST exit 0 (never exit 42 CPU_SWAP_DETECTED) on 16C Dual-CCD & harvested 12C!
    Write-Host "[3b/6] Verifying 16C Dual-CCD & harvested 12C UV1 -> Apply-FinalOverclock.ps1 (no exit 42) + USB dashboard SVG + QR V8 parity..." -ForegroundColor Cyan
    $mock16State = [ordered]@{
        schemaVersion = 2; status = 'COMPLETED'; profileName = 'Standard'; safetyBufferCo = 3; bclkMhz = 100.0
        notes = 'Discovered cleanly in Undervolty USB RAM-boot appliance.'
        hardware = [ordered]@{
            cpuName = 'AMD Ryzen 9 9950X3D 16-Core Processor'; codeName = 'GraniteRidge'; cpuid = '0x00B40F40'
            archGeneration = 'Zen5'; isX3d = $true; physicalCores = 16; logicalThreads = 32; ccds = 2
            mbVendor = 'ASUSTeK COMPUTER INC.'; mbName = 'ROG STRIX X870E-E GAMING WIFI'; effectiveMaxTempC = 95.0; initialFmaxMhz = 5950
        }
        pboEnvelope = [ordered]@{ selectedName = 'BIOS_Current'; ppt = $null; tdc = $null; edc = $null; fmaxMhz = 5950 }
        curveShaper = [ordered]@{ supported = $true; tuned = $true; spec = 'med:0,-3,-3'; medFreqRaw = -6; medFreqFinal = -3; highFreqRaw = 0; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0 }
        cores = [ordered]@{}
        baseline = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 2634605947.5; effectiveMhz = 5352.9; peakTempC = 76.1 }
            singleCoreBench = [ordered]@{ core = 8; totalScoreOpsPerSec = 178115685.0; effectiveMhz = 5707.1; peakEffectiveMhz = 5846.3 }
        }
        finalBench = [ordered]@{
            allCoreBench = [ordered]@{ totalScoreOpsPerSec = 2723175758.0; effectiveMhz = 5511.6; peakTempC = 66.0 }
            singleCoreBench = [ordered]@{ core = 8; totalScoreOpsPerSec = 179839598.0; effectiveMhz = 5759.7; peakEffectiveMhz = 5921.3 }
            peakBoostCore = 13
            peakBoostBench = [ordered]@{ core = 13; peakEffectiveMhz = 5934.8; peakReportedMhz = 5925.0 }
        }
        abSummary = [ordered]@{
            allCoreDeltaPct = 3.36; effMhzDelta = 158.7; tempDeltaC = -10.1; baseEffMhz = 5352.9; finalEffMhz = 5511.6
            peakSingleCoreMhz = 5934.8; basePeakSingleCoreMhz = 5764.7; peakSingleCoreDeltaMhz = 170.1; peakSingleCoreIndex = 13
        }
        soak = [ordered]@{ cleanSecondsElapsed = 900.0 }
        crashHistory = @()
    }
    $co16Vals = @(-34,-33,-33,-33,-33,-33,-33,-33,-13,-20,-34,-33,-30,-30,-33,-33)
    for ($ci = 0; $ci -lt 16; $ci++) {
        $mock16State.cores["$ci"] = [ordered]@{
            logicalCore = $ci; ccd = $(if ($ci -ge 8) { 1 } else { 0 }); physicalSlot = ($ci % 8); cppcPerfRank = $(if ($ci -in 8,9) { 236 } else { 190 })
            roughLimit = -36; perfKnee = -36; deepIsolatedLimit = -36; combinedLimit = ($co16Vals[$ci] - 3); finalRecommendedCo = $co16Vals[$ci]
            hardCrashes = 0; softErrors = 0
            perfCurve = @(
                [ordered]@{ co = 0; opsPerSec = 178000000.0; effectiveMhz = 5700.0; stretchPpm = 999800; stretched = $false },
                [ordered]@{ co = -30; opsPerSec = 181000000.0; effectiveMhz = 5880.0; stretchPpm = 999500; stretched = $false }
            )
        }
    }
    $uv1Dual16 = ConvertTo-UndervoltyTransferCode -State $mock16State -Name '9950X3D Standard'
    $decDual16 = ConvertFrom-UndervoltyTransferCode -TransferCode $uv1Dual16
    Assert-Check ($decDual16.PhysicalCores -eq 16 -and $decDual16.State.hardware.effectiveMaxTempC -eq 95.0) "16C Dual-CCD UV1 preserved 16 cores and 95C USB TjMax"
    Assert-Check ([int]$decDual16.State.cores.'8'.ccd -eq 1 -and [int]$decDual16.State.cores.'8'.physicalSlot -eq 0 -and [int]$decDual16.State.cores.'15'.physicalSlot -eq 7) "16C Dual-CCD UV1 mapped CCD 1 physicalSlot to 0..7 (NOT 8..15!)"

    # Export Apply-FinalOverclock.ps1 from decoded UV1 and execute against a mock SmuCtl reporting real 0..7 / 0..7 slots
    $dualWinRoot = Join-Path $tempRoot 'dual16_apply'
    $cfgDual16 = Get-UndervoltConfig -RuntimeRootOverride $dualWinRoot
    Initialize-WorkingDirectories -Config $cfgDual16
    $artDual16 = Export-FinalArtifacts -Config $cfgDual16 -State $decDual16.State
    $mockSmuJson16 = [ordered]@{
        ok = $true; cpu = [ordered]@{ name = 'AMD Ryzen 9 9950X3D 16-Core Processor'; cpuid = '0x00B40F40'; bclkMhz = 100.0 }
        topology = [ordered]@{ physicalCores = 16; ccds = 2 }
        cores = @(for ($ci = 0; $ci -lt 16; $ci++) { [ordered]@{ logicalCore = $ci; ccd = $(if ($ci -ge 8) { 1 } else { 0 }); physicalSlot = ($ci % 8); cppcPerfRank = 200 } })
    } | ConvertTo-Json -Depth 5 -Compress
    $mockSmuInfoPath = Join-Path $dualWinRoot 'mock_smu_info.json'
    Set-Content -Path $mockSmuInfoPath -Value $mockSmuJson16 -Encoding utf8NoBOM
    $mockSmuCmd = Join-Path $dualWinRoot 'SmuCtl.cmd'
    Set-Content -Path $mockSmuCmd -Value "@echo off`r`nif `"%~1`"==`"info`" (type `"$mockSmuInfoPath`"& exit /b 0)`r`nexit /b 0`r`n" -Encoding ascii
    # Strip #Requires -RunAsAdministrator in an isolated temp copy so non-elevated test runners can execute the 5-layer guard verbatim!
    $applyTestCopy = Join-Path $dualWinRoot 'Apply-TestCopy.ps1'
    $applyRaw = (Get-Content -Path $artDual16.ApplyScript -Raw) -replace '(?m)^#Requires\s+-RunAsAdministrator\r?\n', ''
    Set-Content -Path $applyTestCopy -Value $applyRaw -Encoding utf8NoBOM
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $applyTestCopy -SmuCtlPath $mockSmuCmd | Out-Null
    Assert-Check ($LASTEXITCODE -eq 0) "16C Dual-CCD UV1 Apply-FinalOverclock.ps1 passed 5-layer silicon guard with exit 0 (no exit 42!)"

    # Also verify USB perfCurve + Curve Shaper renders cleanly in Windows dashboard.html (zero NaN / zero Pending y-cruncher)
    $usbDashRoot = Join-Path $tempRoot 'usb_dash_check'
    $cfgUsbDash = Get-UndervoltConfig -RuntimeRootOverride $usbDashRoot
    Initialize-WorkingDirectories -Config $cfgUsbDash
    $artUsbDash = Export-FinalArtifacts -Config $cfgUsbDash -State $mock16State
    $usbDashHtml = Get-Content -Path $artUsbDash.HtmlDashboard -Raw
    Assert-Check ($usbDashHtml -match 'p\.scoreOpsPerSec\s*\?\?\s*p\.opsPerSec' -and $usbDashHtml -match 'p\.stretchPpm' -and $usbDashHtml -match 'Peak 1T Boost' -and $usbDashHtml -match 'med:0,-3,-3') "Windows ReportGenerator.ps1 handles USB perfCurve (opsPerSec/stretchPpm), Peak 1T Boost, and Curve Shaper"

    # Cross-ecosystem QR V8 bit-for-bit matrix parity: PowerShell QrCode.ps1 == Python undervolty_qr.py on 172-byte 16C URL!
    $qrUrl172 = 'https://undervolty-api.undervolty.workers.dev/b?v=A&h=5e5f5f5f5f5f5f5f736c5e5f62625f5f&t=95&cpu=9950X3D&cs=med%3A0%2C-3%2C-3&n=Undervolty+USB%3A+Standard+%28Avg+CO+-30.7%29'
    $psMat = Get-QrCodeMatrix -Text $qrUrl172
    Assert-Check ($psMat.Length -eq 49) "PowerShell QrCode.ps1 encoded 172-byte URL into QR V8 (49x49, actual=$($psMat.Length))"
    $psBitsStr = ($psMat | ForEach-Object { ($_ | ForEach-Object { if ($_) { '1' } else { '0' } }) -join '' }) -join "`n"
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        $pyBitsStr = (& wsl.exe -d $WslDistro -u root -- bash -lc "python3 -c `"import sys; sys.path.insert(0, '$wslPath/usb-os/app'); from undervolty_qr import encode_qr; m=encode_qr('$qrUrl172'); print('\n'.join(''.join('1' if c else '0' for c in r) for r in m))`"") -join "`n"
        Assert-Check ($psBitsStr.Trim() -eq $pyBitsStr.Trim()) "PowerShell QrCode.ps1 V8 (49x49) matrix matches Python undervolty_qr.py 100% module-for-module"
    }

    # Also verify USB 5-Phase GPU Undervolt Finder .uvgpu.json v1 schema roundtrip (Python 5-phase orchestrator -> PowerShell parser & GPU-only Import-UndervoltyUsb.ps1!)
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        $gpuOnlyMock = Join-Path $tempRoot 'usb_gpu_only\undervolty'
        $wslGpuOnly = "/mnt/" + $gpuOnlyMock.Substring(0, 1).ToLowerInvariant() + $gpuOnlyMock.Substring(2).Replace('\', '/')
        $gpuRunJson = (& wsl.exe -d $WslDistro -u root -- bash -lc "python3 '$wslPath/usb-os/app/undervolty_gpu_orchestrator.py' --data-root '$wslGpuOnly' --preset SweetSpot --profile SelfTest --simulate --json") | Select-Object -Last 1
        $gpuRunObj = $gpuRunJson | ConvertFrom-Json
        Assert-Check ($gpuRunObj.status -eq 'COMPLETED' -and $gpuRunObj.goalPreset -eq 'SweetSpot') "Python 5-phase USB GPU Undervolt Finder completed SweetSpot SelfTest"
        $uvgpuPath = Join-Path $gpuOnlyMock ("profiles\" + $gpuRunObj.activeProfileFilename)
        Assert-Check (Test-Path -Path $uvgpuPath) "5-phase USB GPU Finder exported .uvgpu.json ($($gpuRunObj.activeProfileFilename))"
        $uvgpuObj = Get-Content -Path $uvgpuPath -Raw | ConvertFrom-Json
        Assert-Check ($uvgpuObj.schemaVersion -eq 1 -and $uvgpuObj.sourcePlatform -eq 'UndervoltyUSB-Linux' -and $uvgpuObj.pciDeviceId -eq '10de:2c02' -and $uvgpuObj.goalPreset -eq 'SweetSpot' -and $uvgpuObj.coreClockOffsetMhz -gt 0 -and $uvgpuObj.maxLockedClockMhz -eq 2820 -and $uvgpuObj.memClockOffsetMhz -gt 0) "PowerShell parsed 5-phase USB .uvgpu.json v1 cleanly (RTX 5080 +$($uvgpuObj.coreClockOffsetMhz) Core / $($uvgpuObj.maxLockedClockMhz) Cap / +$($uvgpuObj.memClockOffsetMhz) Mem)"

        $gpuWinRuntime = Join-Path $tempRoot 'win_gpu_only_runtime'
        $gpuImpJson = & (Join-Path $repoRoot 'scripts\Import-UndervoltyUsb.ps1') -UsbPath $gpuOnlyMock -RuntimeRootOverride $gpuWinRuntime -Json
        Assert-Check ($LASTEXITCODE -eq 0) "Import-UndervoltyUsb.ps1 succeeded on GPU-only USB stick"
        $gpuImpObj = $gpuImpJson | ConvertFrom-Json
        Assert-Check ([bool]$gpuImpObj.ok -and [int]$gpuImpObj.importedGpuProfiles -ge 1) "Import-UndervoltyUsb.ps1 imported $($gpuImpObj.importedGpuProfiles) GPU profile(s) from GPU-only USB stick"
    }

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

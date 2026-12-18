#Requires -Version 7.0
Set-StrictMode -Version Latest

if (-not (Get-Command Get-Prop -ErrorAction SilentlyContinue)) {
    $cfgLib = Join-Path $PSScriptRoot 'Config.ps1'
    if (Test-Path -Path $cfgLib) { . $cfgLib }
}

function Resolve-Am5BoardVendor {
    param(
        [string]$MbVendor = '',
        [string]$MbName = ''
    )
    $v = if ($null -ne $MbVendor) { $MbVendor.Trim() } else { '' }
    $m = if ($null -ne $MbName) { $MbName.Trim() } else { '' }

    if ($v -imatch 'ASUS|ASUSTEK' -or $m -imatch 'ASUS|\bROG\b|\bTUF\b|STRIX|CROSSHAIR|PROART|\bPRIME\b') { return 'ASUS' }
    if ($v -imatch 'MSI|MICRO-STAR' -or $m -imatch '\bMSI\b|\bMPG\b|\bMAG\b|\bMEG\b|TOMAHAWK|CARBON|MORTAR|GODLIKE') { return 'MSI' }
    if ($v -imatch 'GIGABYTE' -or $m -imatch 'GIGABYTE|AORUS|\bAERO\b|\bEAGLE\b|DS3H') { return 'Gigabyte' }
    if ($v -imatch 'ASROCK' -or $m -imatch 'ASROCK|TAICHI|STEEL LEGEND|PHANTOM GAMING|PRO RS|RIPTIDE|LIVEMIXER|\bNOVA\b') { return 'ASRock' }
    return 'Generic AM5'
}

function Test-Am5AsyncEclkBoard {
    param([string]$MbName = '')
    if ([string]::IsNullOrWhiteSpace($MbName)) { return $false }
    $pattern = '(?i)ROG\s+CROSSHAIR\s+X(?:670|870)E|ROG\s+STRIX\s+(?:B650E-E|X670E-E|X870E-E)|\bTAICHI\b|(?:X670E|X870E)[^\r\n]*AORUS\s+MASTER|AORUS\s+MASTER[^\r\n]*(?:X670E|X870E)|AORUS\s+TACHYON|MEG\s+X(?:670|870)E\s+(?:ACE|GODLIKE)'
    return [bool]($MbName -match $pattern)
}

function Get-Am5HardwareAdvisorReport {
    [CmdletBinding()]
    param(
        $State = $null,
        $SmuInfo = $null,
        $RamAdvisory = $null,
        [string]$CpuName = '',
        [string]$ArchGeneration = '',
        [Nullable[bool]]$IsX3d = $null,
        [Nullable[int]]$Ccds = $null,
        [string]$MbVendor = '',
        [string]$MbName = '',
        [Nullable[double]]$BclkMhz = $null,
        [Nullable[double]]$FclkMhz = $null,
        [Nullable[double]]$UclkMhz = $null,
        [Nullable[double]]$MclkMhz = $null,
        [Nullable[double]]$VddcrSocV = $null,
        [string]$UclkMode = '',
        [Nullable[bool]]$ExpoActive = $null,
        [Nullable[int]]$DimmCount = $null,
        [Nullable[int]]$TotalRamGb = $null,
        [Nullable[int]]$ConfiguredRamMts = $null,
        [Nullable[bool]]$HasNonZeroCo = $null,
        [Nullable[bool]]$CurveShaperSupported = $null,
        [Nullable[bool]]$CurveShaperHasNonZero = $null,
        $CurveShaperTiers = $null,
        [string]$PboSelectedName = '',
        [Nullable[int]]$PboPptW = $null,
        [Nullable[int]]$ConfiguredPowerLimitW = $null,
        [Nullable[int]]$FusedPowerLimitW = $null,
        [Nullable[bool]]$MockVcacheServiceRunning = $null,
        [Nullable[bool]]$MockGameModeEnabled = $null,
        [switch]$SkipLiveSystemQueries
    )

    $invCulture = [System.Globalization.CultureInfo]::InvariantCulture
    $hw = if ($null -ne $State) { Get-Prop $State 'hardware' $null } else { $null }
    $pboEnv = if ($null -ne $State) { Get-Prop $State 'pboEnvelope' $null } else { $null }

    $smuCpu = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'cpu' $null } else { $null }
    $smuTopo = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'topology' $null } else { $null }
    $smuPbo = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'pbo' $null } else { $null }
    $smuMemFab = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'memoryAndFabric' $null } else { $null }
    $smuClks = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'clocksAndPower' $null } else { $null }
    $smuCs = if ($null -ne $SmuInfo) { Get-Prop $SmuInfo 'curveShaper' $null } else { $null }

    $hwMemFab = Get-Prop $hw 'memoryAndFabric' $null
    $hwCs = Get-Prop $hw 'curveShaper' $null

    # 1. Resolve CPU & Motherboard identity
    $cpuNameVal = $CpuName
    if ([string]::IsNullOrWhiteSpace($cpuNameVal)) { $cpuNameVal = [string](Get-Prop $smuCpu 'name' '') }
    if ([string]::IsNullOrWhiteSpace($cpuNameVal)) { $cpuNameVal = [string](Get-Prop $hw 'cpuName' '') }

    $mbVendorVal = $MbVendor
    if ([string]::IsNullOrWhiteSpace($mbVendorVal)) { $mbVendorVal = [string](Get-Prop $smuCpu 'mbVendor' '') }
    if ([string]::IsNullOrWhiteSpace($mbVendorVal)) { $mbVendorVal = [string](Get-Prop $hw 'mbVendor' '') }

    $mbNameVal = $MbName
    if ([string]::IsNullOrWhiteSpace($mbNameVal)) { $mbNameVal = [string](Get-Prop $smuCpu 'mbName' '') }
    if ([string]::IsNullOrWhiteSpace($mbNameVal)) { $mbNameVal = [string](Get-Prop $hw 'mbName' '') }

    if (-not $SkipLiveSystemQueries) {
        if ([string]::IsNullOrWhiteSpace($cpuNameVal)) {
            try {
                $wmiProc = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($null -ne $wmiProc) { $cpuNameVal = ([string](Get-Prop $wmiProc 'Name' '')).Trim() }
            } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($mbVendorVal) -and [string]::IsNullOrWhiteSpace($mbNameVal)) {
            try {
                $wmiBb = Get-CimInstance -ClassName Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($null -ne $wmiBb) {
                    $mbVendorVal = ([string](Get-Prop $wmiBb 'Manufacturer' '')).Trim()
                    $mbNameVal = ([string](Get-Prop $wmiBb 'Product' '')).Trim()
                }
            } catch {}
        }
    }
    $cpuNameVal = $cpuNameVal.Trim()
    $mbVendorVal = $mbVendorVal.Trim()
    $mbNameVal = $mbNameVal.Trim()
    $vendor = Resolve-Am5BoardVendor -MbVendor $mbVendorVal -MbName $mbNameVal

    # Architecture, X3D & CCD topology
    $archVal = $ArchGeneration
    if ([string]::IsNullOrWhiteSpace($archVal)) { $archVal = [string](Get-Prop $smuCpu 'archGeneration' '') }
    if ([string]::IsNullOrWhiteSpace($archVal)) { $archVal = [string](Get-Prop $hw 'archGeneration' '') }
    if ([string]::IsNullOrWhiteSpace($archVal)) {
        $famStr = [string](Get-Prop $smuCpu 'family' '')
        if ($famStr -imatch '1A' -or $cpuNameVal -imatch '\b9\d{3}') { $archVal = 'Zen5' }
        else { $archVal = 'Zen4' }
    }

    $isX3dVal = if ($null -ne $IsX3d) {
        [bool]$IsX3d
    } elseif ($null -ne (Get-Prop $smuCpu 'isX3d' $null)) {
        [bool](Get-Prop $smuCpu 'isX3d' $false)
    } elseif ($null -ne (Get-Prop $hw 'isX3d' $null)) {
        [bool](Get-Prop $hw 'isX3d' $false)
    } else {
        [bool]($cpuNameVal -imatch 'X3D')
    }

    $ccdsVal = if ($null -ne $Ccds -and [int]$Ccds -gt 0) {
        [int]$Ccds
    } elseif ([int](Get-Prop $smuTopo 'ccds' 0) -gt 0) {
        [int](Get-Prop $smuTopo 'ccds' 1)
    } elseif ([int](Get-Prop $hw 'ccds' 0) -gt 0) {
        [int](Get-Prop $hw 'ccds' 1)
    } elseif ($cpuNameVal -imatch '\b(7900|7950|9900|9950)') {
        2
    } else {
        1
    }

    $isZen5 = ($archVal -ieq 'Zen5') -or ($cpuNameVal -imatch '\b9\d{3}')
    $isDualCcdX3d = $isX3dVal -and ($ccdsVal -ge 2 -or $cpuNameVal -imatch '\b(7900|7950|9900|9950)X3D')
    $is7000X3d = $isX3dVal -and ((-not $isZen5) -or $cpuNameVal -imatch '\b7\d{3}X3D')
    $supportsBoostOverride = -not $is7000X3d
    $is8000Apu = [bool]($cpuNameVal -imatch '\b8\d{3}[GF]')

    # BCLK
    $bclkVal = 100.0
    if ($null -ne $BclkMhz -and [double]$BclkMhz -ge 80.0 -and [double]$BclkMhz -le 150.0) {
        $bclkVal = [double]$BclkMhz
    }
    elseif ($null -ne (Get-Prop $smuClks 'bclkMhz' $null) -and [double](Get-Prop $smuClks 'bclkMhz' 0) -ge 80.0) {
        $bclkVal = [double](Get-Prop $smuClks 'bclkMhz' 100.0)
    }
    elseif ($null -ne (Get-Prop $hw 'bclkMhz' $null) -and [double](Get-Prop $hw 'bclkMhz' 0) -ge 80.0) {
        $bclkVal = [double](Get-Prop $hw 'bclkMhz' 100.0)
    }
    elseif ($null -ne (Get-Prop $State 'bclkMhz' $null) -and [double](Get-Prop $State 'bclkMhz' 0) -ge 80.0) {
        $bclkVal = [double](Get-Prop $State 'bclkMhz' 100.0)
    }
    elseif (-not $SkipLiveSystemQueries -and (Get-Command Get-LiveEffectiveBclkMhz -ErrorAction SilentlyContinue)) {
        try { $bclkVal = [double](Get-LiveEffectiveBclkMhz) } catch { $bclkVal = 100.0 }
    }
    $bclkVal = [Math]::Round($bclkVal, 3)

    # Memory / Fabric telemetry
    $fclkRaw = if ($null -ne $FclkMhz) { $FclkMhz } else { Get-Prop $smuMemFab 'fclkMhz' (Get-Prop $smuClks 'fclkMhz' (Get-Prop $hwMemFab 'fclkMhz' $null)) }
    $uclkRaw = if ($null -ne $UclkMhz) { $UclkMhz } else { Get-Prop $smuMemFab 'uclkMhz' (Get-Prop $smuClks 'uclkMhz' (Get-Prop $hwMemFab 'uclkMhz' $null)) }
    $mclkRaw = if ($null -ne $MclkMhz) { $MclkMhz } else { Get-Prop $smuMemFab 'mclkMhz' (Get-Prop $smuClks 'mclkMhz' (Get-Prop $hwMemFab 'mclkMhz' $null)) }
    $socRaw  = if ($null -ne $VddcrSocV) { $VddcrSocV } else { Get-Prop $smuMemFab 'vddcrSocV' (Get-Prop $smuClks 'vddcrSocV' (Get-Prop $hwMemFab 'vddcrSocV' $null)) }

    $fclkOut = if ($null -ne $fclkRaw -and [double]$fclkRaw -gt 100.0) { [Math]::Round([double]$fclkRaw, 1) } else { $null }
    $uclkOut = if ($null -ne $uclkRaw -and [double]$uclkRaw -gt 100.0) { [Math]::Round([double]$uclkRaw, 1) } else { $null }
    $mclkOut = if ($null -ne $mclkRaw -and [double]$mclkRaw -gt 100.0) { [Math]::Round([double]$mclkRaw, 1) } else { $null }
    $socOut  = if ($null -ne $socRaw -and [double]$socRaw -gt 0.1 -and [double]$socRaw -lt 2.5) { [Math]::Round([double]$socRaw, 4) } else { $null }

    $uclkModeVal = $UclkMode
    if ([string]::IsNullOrWhiteSpace($uclkModeVal)) {
        $uclkModeVal = [string](Get-Prop $smuMemFab 'uclkMode' (Get-Prop $hwMemFab 'uclkMode' ''))
    }
    if ([string]::IsNullOrWhiteSpace($uclkModeVal) -or $uclkModeVal -eq 'Unknown') {
        if ($null -ne $uclkOut -and $null -ne $mclkOut -and $mclkOut -gt 0.0) {
            $uRatio = $uclkOut / $mclkOut
            if ($uRatio -ge 0.90 -and $uRatio -le 1.10) { $uclkModeVal = '1:1' }
            elseif ($uRatio -ge 0.42 -and $uRatio -le 0.58) { $uclkModeVal = '1:2' }
            else { $uclkModeVal = 'Unknown' }
        }
        else {
            $uclkModeVal = 'Unknown'
        }
    }

    $expoOut = if ($null -ne $ExpoActive) {
        [bool]$ExpoActive
    } else {
        $exRaw = Get-Prop $smuMemFab 'expoActive' (Get-Prop $smuPbo 'isExpoActive' (Get-Prop $hwMemFab 'expoActive' $null))
        if ($null -ne $exRaw) { [bool]$exRaw } else { $null }
    }

    # RAM SMBIOS (DIMMs, capacity, MT/s)
    $dimmCountVal = if ($null -ne $DimmCount) { [int]$DimmCount } elseif ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'dimmCount' (Get-Prop $RamAdvisory 'DimmCount' 0)) } else { 0 }
    $totalGbVal = if ($null -ne $TotalRamGb) { [int]$TotalRamGb } elseif ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'totalGb' (Get-Prop $RamAdvisory 'TotalGb' 0)) } else { 0 }
    $mtsVal = if ($null -ne $ConfiguredRamMts) { [int]$ConfiguredRamMts } elseif ($null -ne $RamAdvisory) { [int](Get-Prop $RamAdvisory 'configuredMts' (Get-Prop $RamAdvisory 'ConfiguredMts' 0)) } else { 0 }
    if (-not $SkipLiveSystemQueries -and $null -eq $RamAdvisory -and ($null -eq $DimmCount -or $null -eq $TotalRamGb -or $null -eq $ConfiguredRamMts)) {
        if (Get-Command Get-Am5RamAndBiosAdvisory -ErrorAction SilentlyContinue) {
            try {
                $ramInfo = Get-Am5RamAndBiosAdvisory -DimmCount $DimmCount -TotalGb $TotalRamGb -ConfiguredMts $ConfiguredRamMts `
                    -CpuName $cpuNameVal -MbVendor $mbVendorVal -MbName $mbNameVal
                if ($null -eq $DimmCount) { $dimmCountVal = [int]$ramInfo.DimmCount }
                if ($null -eq $TotalRamGb) { $totalGbVal = [int]$ramInfo.TotalGb }
                if ($null -eq $ConfiguredRamMts) { $mtsVal = [int]$ramInfo.ConfiguredMts }
            } catch {}
        }
    }
    if ($mtsVal -le 0 -and $null -ne $mclkOut -and $mclkOut -gt 0.0) {
        $mtsVal = [int][Math]::Round($mclkOut * 2.0, 0)
    }
    $perStickGb = if ($dimmCountVal -gt 0 -and $totalGbVal -gt 0) { [int][Math]::Round($totalGbVal / [double]$dimmCountVal, 0) } else { 0 }
    $isDualRank = ($perStickGb -ge 32)

    # Initial CO state
    $hasNonZeroCoVal = if ($null -ne $HasNonZeroCo) {
        [bool]$HasNonZeroCo
    } elseif ($null -ne (Get-Prop $smuPbo 'hasNonZeroCo' $null)) {
        [bool](Get-Prop $smuPbo 'hasNonZeroCo' $false)
    } elseif ($null -ne (Get-Prop $hw 'hasNonZeroInitialCo' $null)) {
        [bool](Get-Prop $hw 'hasNonZeroInitialCo' $false)
    } else {
        $null
    }

    # Curve Shaper state
    $csSupportedVal = if ($null -ne $CurveShaperSupported) {
        [bool]$CurveShaperSupported
    } elseif ($null -ne (Get-Prop $smuCs 'supported' $null)) {
        [bool](Get-Prop $smuCs 'supported' $false)
    } elseif ($null -ne (Get-Prop $hwCs 'supported' $null)) {
        [bool](Get-Prop $hwCs 'supported' $false)
    } else {
        [bool]$isZen5
    }
    $csHasNonZeroVal = if ($null -ne $CurveShaperHasNonZero) {
        [bool]$CurveShaperHasNonZero
    } elseif ($null -ne (Get-Prop $smuCs 'hasNonZero' $null)) {
        [bool](Get-Prop $smuCs 'hasNonZero' $false)
    } elseif ($null -ne (Get-Prop $hwCs 'hasNonZero' $null)) {
        [bool](Get-Prop $hwCs 'hasNonZero' $false)
    } else {
        $false
    }
    $csTiersVal = if ($null -ne $CurveShaperTiers) {
        @($CurveShaperTiers)
    } elseif ($null -ne (Get-Prop $smuCs 'tiers' $null)) {
        @(Get-Prop $smuCs 'tiers' @())
    } elseif ($null -ne (Get-Prop $hwCs 'tiers' $null)) {
        @(Get-Prop $hwCs 'tiers' @())
    } else {
        @()
    }

    # PBO & Power Envelope state
    $pboSelVal = if (-not [string]::IsNullOrWhiteSpace($PboSelectedName)) {
        $PboSelectedName.Trim()
    } else {
        [string](Get-Prop $pboEnv 'selectedName' '')
    }
    $pboPptRaw = if ($null -ne $PboPptW) { $PboPptW } else { Get-Prop $pboEnv 'ppt' $null }
    $pboPptOut = if ($null -ne $pboPptRaw -and [int]$pboPptRaw -gt 0) { [int]$pboPptRaw } else { $null }

    $cfgPptRaw = if ($null -ne $ConfiguredPowerLimitW) {
        $ConfiguredPowerLimitW
    } else {
        Get-Prop $smuPbo 'configuredPowerLimitW' (Get-Prop $hw 'configuredPowerLimitW' $null)
    }
    $cfgPptOut = if ($null -ne $cfgPptRaw -and [int]$cfgPptRaw -gt 0) { [int]$cfgPptRaw } else { $null }

    $fusedPptRaw = if ($null -ne $FusedPowerLimitW) {
        $FusedPowerLimitW
    } else {
        $fLim = Get-Prop $smuPbo 'fusedLimits' $null
        Get-Prop $fLim 'powerLimit' (Get-Prop $hw 'fusedPowerLimitW' $null)
    }
    $fusedPptOut = if ($null -ne $fusedPptRaw -and [int]$fusedPptRaw -gt 0) {
        $fi = [int]$fusedPptRaw
        if ($fi -gt 1000) { [int][Math]::Round($fi / 1000.0) } else { $fi }
    } else {
        $null
    }

    $hasThermalPptCap = ($pboSelVal -like 'ThermalStepped_*')
    $thermalPptCapW = $null
    if ($hasThermalPptCap) {
        if ($null -ne $pboPptOut) {
            $thermalPptCapW = $pboPptOut
        }
        elseif ($pboSelVal -match 'ThermalStepped_(\d+)W') {
            $thermalPptCapW = [int]$Matches[1]
        }
    }

    # ==========================================================================
    # LEVER 1: Async eCLK / BCLK2 External Clock Generator
    # ==========================================================================
    $boardHasAsyncEclk = Test-Am5AsyncEclkBoard -MbName $mbNameVal
    $eclkActive = ($bclkVal -ge 101.0)
    $hasAsyncClockGen = $boardHasAsyncEclk -or $eclkActive

    $eclkBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Asynchronous Clock -> eCLK Mode = Asynchronous (BCLK2)' }
        'MSI'      { 'OC -> CPU Base Clock -> Asynchronous / External Clock Generator' }
        'Gigabyte' { 'Tweaker -> External Clock Generator / Asynchronous BCLK' }
        'ASRock'   { 'OC Tweaker -> External Clock Generator (Asynchronous eCLK)' }
        default    { 'BIOS Overclocking -> Asynchronous eCLK / BCLK2' }
    }

    if ($eclkActive) {
        $bclkFmt = [string]::Format($invCulture, '{0:F1}', $bclkVal)
        $pctOver = [string]::Format($invCulture, '+{0:F1}%', ($bclkVal - 100.0))
        $eclkStatus = 'Active'
        $eclkBadge = "Active (${bclkFmt} MHz)"
        $eclkSummary = "Async eCLK active at ${bclkFmt} MHz ($pctOver clocks; PCIe/NVMe isolated at 100 MHz)."
        $eclkHint = 'Save separate Profile Vault entries per BCLK2 step so Undervolty guards against clock drift.'
    }
    elseif ($boardHasAsyncEclk) {
        $eclkStatus = 'Opportunity'
        $eclkBadge = 'Free Boost (eCLK)'
        $eclkSummary = 'Board has an async eCLK generator — raise CPU BCLK2 (102–105 MHz) safely without touching PCIe/NVMe.'
        $eclkHint = 'Enable Asynchronous eCLK in BIOS and step BCLK2 in +1 MHz increments, then re-tune CO.'
    }
    else {
        $eclkStatus = 'SafeInfo'
        $eclkBadge = 'Sync BCLK (Keep 100)'
        $eclkSummary = 'Sync clock generator detected — keep BCLK at 100.0 MHz to protect NVMe SSDs and PCIe lanes.'
        $eclkHint = 'Do not raise synchronous BCLK above 100 MHz; use PBO + per-core Curve Optimizer instead.'
    }

    $asyncEclkObj = [ordered]@{
        id               = 'async_eclk'
        boardSupported   = [bool]$boardHasAsyncEclk
        hasAsyncClockGen = [bool]$hasAsyncClockGen
        isActive         = [bool]$eclkActive
        liveBclkMhz      = $bclkVal
        status           = $eclkStatus
        badgeText        = $eclkBadge
        shortSummary     = $eclkSummary
        biosPath         = $eclkBiosPath
        actionHint       = $eclkHint
    }

    # ==========================================================================
    # LEVER 2: DDR5 1:1 UCLK & FCLK / VSOC Efficiency
    # ==========================================================================
    $memBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Ai Overclock Tuner (EXPO) & UCLK DIV1 MODE = UCLK=MEMCLK' }
        'MSI'      { 'OC -> EXPO / A-XMP & UCLK DIV1 MODE = UCLK=MEMCLK' }
        'Gigabyte' { 'Tweaker -> Extreme Memory Profile (EXPO) & UCLK DIV1 MODE = UCLK=MEMCLK' }
        'ASRock'   { 'OC Tweaker -> DRAM Profile (EXPO) & UCLK DIV1 MODE = UCLK=MEMCLK' }
        default    { 'BIOS DRAM Configuration -> EXPO & UCLK DIV1 MODE = UCLK=MEMCLK' }
    }

    $hasGearPenalty = ($uclkModeVal -eq '1:2')
    $hasHighVsoc = ($null -ne $socOut -and $socOut -gt 1.28)
    $socFmt = if ($null -ne $socOut) { [string]::Format($invCulture, '{0:F2}', $socOut) } else { '' }
    $mclkInt = if ($null -ne $mclkOut) { [int][Math]::Round($mclkOut) } else { 0 }
    $uclkInt = if ($null -ne $uclkOut) { [int][Math]::Round($uclkOut) } else { 0 }
    $fclkInt = if ($null -ne $fclkOut) { [int][Math]::Round($fclkOut) } else { 0 }

    if ($hasGearPenalty) {
        $memStatus = 'Warning'
        $memBadge = '1:2 Gear Penalty'
        $memSummary = "Memory controller is in 1:2 mode (UCLK ${uclkInt} vs MCLK ${mclkInt} MHz) — adds ~8–12 ns gaming latency."
        $memHint = 'Set UCLK DIV1 MODE = UCLK=MEMCLK (1:1) at DDR5-6000–6200 (or push DDR5-8000+ if keeping 1:2).'
    }
    elseif ($hasHighVsoc) {
        $memStatus = 'Warning'
        $memBadge = "High VSOC (${socFmt}V)"
        $memSummary = "VDDCR_SOC is ${socFmt}V (>1.28V) — wastes ~8–12W power budget and adds IOD heat."
        $memHint = 'Lower SOC Voltage toward 1.20–1.25V in BIOS (AMD hard cap 1.30V) to free thermal headroom.'
    }
    elseif ($dimmCountVal -ge 4 -and $mtsVal -ge 5600) {
        $memStatus = 'Warning'
        $memBadge = '4-DIMM IMC Load'
        $memSummary = "4 DDR5 sticks (${totalGbVal} GB @ ${mtsVal} MT/s) heavily loads the AM5 memory controller."
        $memHint = 'If Phase 0 RAM Gate fails, keep EXPO enabled and lower DRAM Frequency to 5200–5400 MT/s.'
    }
    elseif ($isDualRank -and $mtsVal -ge 6000) {
        $memStatus = 'Warning'
        $memBadge = 'Dual-Rank IMC Check'
        $memSummary = "Dual-Rank ${totalGbVal} GB (${dimmCountVal}x${perStickGb} GB @ ${mtsVal} MT/s) exceeds AMD's 5200–5600 Dual-Rank spec."
        $memHint = 'If Phase 0 RAM Gate fails, keep EXPO II enabled and step DRAM Frequency to 5600–5800 MT/s (VSOC <= 1.25V).'
    }
    elseif (($mtsVal -gt 0 -and $mtsVal -le 4800) -or ($expoOut -eq $false -and $mtsVal -le 4800)) {
        $memStatus = 'Opportunity'
        $memBadge = 'Enable EXPO'
        $memSummary = "DDR5 running at stock JEDEC (${mtsVal} MT/s) — enable EXPO before tuning CPU curve."
        $memHint = 'Enable EXPO I/II in BIOS before CPU undervolting so IMC load is already factored in.'
    }
    elseif ($mtsVal -gt 6200 -and (-not $is8000Apu) -and $uclkModeVal -eq 'Unknown') {
        $memStatus = 'Warning'
        $memBadge = 'Verify 1:1 Gear'
        $memSummary = "DDR5-${mtsVal} on chiplet AM5 often drops UCLK to 1:2 mode unless forced in BIOS."
        $memHint = 'Verify UCLK=MEMCLK (1:1) or target DDR5-6000–6200 1:1 with FCLK 2000–2067 MHz.'
    }
    elseif ($uclkModeVal -eq '1:1') {
        $memStatus = 'Active'
        $memBadge = '1:1 Optimal'
        $parts = [System.Collections.Generic.List[string]]::new()
        if ($mclkInt -gt 0) { $parts.Add("MCLK $mclkInt") }
        if ($uclkInt -gt 0) { $parts.Add("UCLK $uclkInt") }
        if ($fclkInt -gt 0) { $parts.Add("FCLK $fclkInt MHz") }
        if (-not [string]::IsNullOrWhiteSpace($socFmt)) { $parts.Add("VSOC ${socFmt}V") }
        $detailStr = if ($parts.Count -gt 0) { " ($($parts -join ' / '))" } else { '' }
        $memSummary = "DDR5 1:1 UCLK=MEMCLK active${detailStr} — optimal low-latency AM5 fabric ratio."
        $memHint = 'Keep VSOC <= 1.25V and pair DDR5-6000 with FCLK 2000 MHz (or 2067–2133 MHz if stable).'
    }
    elseif ($mtsVal -gt 4800) {
        $memStatus = 'Active'
        $memBadge = "DDR5-${mtsVal} OK"
        $memSummary = "DDR5-${mtsVal} active (${totalGbVal} GB, ${dimmCountVal} DIMMs) — confirm 1:1 UCLK=MEMCLK in BIOS."
        $memHint = 'Keep UCLK=MEMCLK (1:1), FCLK 2000 MHz, and VSOC <= 1.25V for lowest latency.'
    }
    else {
        $memStatus = 'SafeInfo'
        $memBadge = 'Verify 1:1 / EXPO'
        $memSummary = 'Confirm EXPO is enabled with UCLK=MEMCLK (1:1) and VSOC <= 1.25V before tuning.'
        $memHint = 'Run elevated to read live SMU FCLK/UCLK/MCLK and VSOC telemetry.'
    }

    $memoryAndFabricObj = [ordered]@{
        id               = 'ddr5_uclk_fclk'
        fclkMhz          = $fclkOut
        uclkMhz          = $uclkOut
        mclkMhz          = $mclkOut
        vddcrSocV        = $socOut
        uclkMode         = $uclkModeVal
        expoActive       = $expoOut
        dimmCount        = $dimmCountVal
        totalRamGb       = $totalGbVal
        perStickGb       = $perStickGb
        configuredRamMts = $mtsVal
        isDualRank       = [bool]$isDualRank
        hasGearPenalty   = [bool]$hasGearPenalty
        hasHighVsoc      = [bool]$hasHighVsoc
        status           = $memStatus
        badgeText        = $memBadge
        shortSummary     = $memSummary
        biosPath         = $memBiosPath
        actionHint       = $memHint
    }

    # ==========================================================================
    # LEVER 3: Dual-CCD 3D V-Cache Game Parking (9950X3D / 7950X3D)
    # ==========================================================================
    $x3dBiosPath = 'Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Driver'
    $vcacheSvcStatus = 'NotApplicable'
    $vcacheSvcRunning = $null
    $gameModeEnabled = $null

    if ($isDualCcdX3d) {
        if ($null -ne $MockVcacheServiceRunning) {
            $vcacheSvcRunning = [bool]$MockVcacheServiceRunning
            $vcacheSvcStatus = if ($vcacheSvcRunning) { 'Running' } else { 'Stopped' }
        }
        elseif (-not $SkipLiveSystemQueries) {
            try {
                $svc = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                if ($null -eq $svc) {
                    $vcacheSvcStatus = 'Missing'
                    $vcacheSvcRunning = $false
                }
                elseif ([string]$svc.Status -eq 'Running') {
                    $vcacheSvcStatus = 'Running'
                    $vcacheSvcRunning = $true
                }
                else {
                    $vcacheSvcStatus = [string]$svc.Status
                    $vcacheSvcRunning = $false
                }
            }
            catch {
                $vcacheSvcStatus = 'Unknown'
                $vcacheSvcRunning = $null
            }
        }
        else {
            $vcacheSvcStatus = 'Unknown'
        }

        if ($null -ne $MockGameModeEnabled) {
            $gameModeEnabled = [bool]$MockGameModeEnabled
        }
        elseif (-not $SkipLiveSystemQueries) {
            try {
                $gbKey = 'HKCU:\Software\Microsoft\GameBar'
                if (Test-Path -Path $gbKey) {
                    $gbProps = Get-ItemProperty -Path $gbKey -ErrorAction SilentlyContinue
                    $autoGm = Get-Prop $gbProps 'AutoGameModeEnabled' $null
                    $allowGm = Get-Prop $gbProps 'AllowAutoGameMode' $null
                    if ($null -ne $autoGm) { $gameModeEnabled = ([int]$autoGm -ne 0) }
                    elseif ($null -ne $allowGm) { $gameModeEnabled = ([int]$allowGm -ne 0) }
                    else { $gameModeEnabled = $true }
                }
                else {
                    $gameModeEnabled = $true
                }
            }
            catch {
                $gameModeEnabled = $null
            }
        }

        $missingIssues = [System.Collections.Generic.List[string]]::new()
        if ($vcacheSvcRunning -eq $false) { $missingIssues.Add("amd3dvcacheSvc is $vcacheSvcStatus") }
        if ($gameModeEnabled -eq $false) { $missingIssues.Add('Windows Game Mode is OFF') }

        if ($missingIssues.Count -gt 0) {
            $x3dStatus = 'Warning'
            $x3dBadge = 'Fix V-Cache Parking'
            $x3dSummary = "Dual-CCD X3D parking issue ($($missingIssues -join '; ')) — games may spill onto non-V-Cache CCD1."
            $x3dHint = 'Install latest AMD Chipset Drivers (amd3dvcacheSvc), turn Windows Game Mode ON, and set BIOS CPPC = Driver.'
        }
        elseif ($vcacheSvcRunning -eq $true -and $gameModeEnabled -ne $false) {
            $x3dStatus = 'Active'
            $x3dBadge = 'V-Cache Active'
            $x3dSummary = 'AMD 3D V-Cache Optimizer service & Windows Game Mode active — confirm BIOS CPPC = Driver.'
            $x3dHint = 'Keep Windows Power Plan on Balanced (not High Performance) so CCD1 parks cleanly in games.'
        }
        else {
            $x3dStatus = 'Opportunity'
            $x3dBadge = 'Verify V-Cache'
            $x3dSummary = 'Dual-CCD X3D detected — verify amd3dvcacheSvc Running, Game Mode ON, and BIOS CPPC = Driver.'
            $x3dHint = 'Install AMD Chipset Drivers, enable Windows Game Mode, and set CPPC Dynamic Preferred Cores = Driver.'
        }
    }
    else {
        $x3dStatus = 'SafeInfo'
        $x3dBadge = 'Not Needed'
        $x3dSummary = if ($isX3dVal) {
            'Single-CCD X3D processor — all cores share 3D V-Cache, so cross-CCD game parking is not needed.'
        } else {
            'Non-X3D processor — standard Windows scheduler applies with no 3D V-Cache parking required.'
        }
        $x3dHint = 'No action required for this CPU topology.'
    }

    $x3dDualCcdObj = [ordered]@{
        id                   = 'x3d_dual_ccd_parking'
        applicable           = [bool]$isDualCcdX3d
        vcacheServiceStatus  = $vcacheSvcStatus
        vcacheServiceRunning = $vcacheSvcRunning
        gameModeEnabled      = $gameModeEnabled
        recommendedCppcMode  = if ($isDualCcdX3d) { 'Driver' } else { 'Auto' }
        status               = $x3dStatus
        badgeText            = $x3dBadge
        shortSummary         = $x3dSummary
        biosPath             = $x3dBiosPath
        actionHint           = $x3dHint
    }

    # ==========================================================================
    # LEVER 4: Zen 5 Curve Shaper Companion (Ryzen 9000 / 9800X3D / 9950X3D)
    # ==========================================================================
    $csBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper' }
        'MSI'      { 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Shaper' }
        'Gigabyte' { 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Shaper' }
        'ASRock'   { 'OC Tweaker -> AMD Overclocking -> PBO -> Curve Shaper' }
        default    { 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Shaper' }
    }
    $csRecipe = 'Min/Low Freq: +5 to +10 (guards idle stability); Med/High Freq (Low/Med Temp): -10 to -20; Max Freq High Temp: 0 to -5.'

    if ($isZen5) {
        if ($csHasNonZeroVal) {
            $csStatus = 'Active'
            $csBadge = 'Shaper Active'
            $csSummary = 'Zen 5 Curve Shaper is active alongside per-core Curve Optimizer (non-zero bands detected).'
            $csHint = "Stacked with CO: $csRecipe"
        }
        else {
            $csStatus = 'Opportunity'
            $csBadge = 'Zen 5 Companion'
            $csSummary = 'Zen 5 supports 15-band Curve Shaper — stack on top of per-core CO after baseline tuning.'
            $csHint = "Recipe: $csRecipe"
        }
    }
    else {
        $csStatus = 'SafeInfo'
        $csBadge = 'Zen 5 Only'
        $csSummary = 'Curve Shaper requires Zen 5 (Ryzen 9000+); per-core Curve Optimizer is your primary lever on Zen 4.'
        $csHint = 'Focus on per-core Curve Optimizer + PBO tuning on Zen 4.'
    }

    $zen5CsObj = [ordered]@{
        id           = 'zen5_curve_shaper'
        applicable   = [bool]$isZen5
        supported    = [bool]$csSupportedVal
        hasNonZero   = [bool]$csHasNonZeroVal
        tiers        = @($csTiersVal)
        recipe       = $csRecipe
        status       = $csStatus
        badgeText    = $csBadge
        shortSummary = $csSummary
        biosPath     = $csBiosPath
        actionHint   = $csHint
    }

    # ==========================================================================
    # LEVER 5: PBO Boost & Power Envelope (+200 MHz Override + Thermal PPT Cap)
    # ==========================================================================
    $pboBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Precision Boost Overdrive (PBO Limits & Boost Clock Override)' }
        'MSI'      { 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive' }
        'Gigabyte' { 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive' }
        'ASRock'   { 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive' }
        default    { 'Advanced -> AMD Overclocking -> Precision Boost Overdrive' }
    }

    if ($hasThermalPptCap) {
        $capLbl = if ($null -ne $thermalPptCapW) { "${thermalPptCapW}W" } else { 'Stepped' }
        $pboStatus = 'Warning'
        $pboBadge = "PPT Cap ($capLbl)"
        $pboSummary = "Prime95 small-FFT thermal step-down capped PPT to $capLbl — unlock Auto / Motherboard for full all-core speed."
        $pboHint = 'Toggle "Use Full Motherboard PPT" (or set BIOS PBO Limits = Motherboard) if daily/gaming temps stay <90°C.'
    }
    elseif (-not $supportsBoostOverride) {
        $pboStatus = 'SafeInfo'
        $pboBadge = 'FMax Locked (7000X3D)'
        $pboSummary = 'Ryzen 7000X3D locks +200 MHz Boost Override — keep Boost Override = Auto and rely on per-core CO + 87°C cap.'
        $pboHint = 'Set PBO Limits = Motherboard, Boost Clock Override = Auto, and Thermal Limit = 87°C.'
    }
    elseif ($pboSelVal -eq 'BIOS_Current' -or ($null -ne $pboPptOut -and $pboPptOut -gt 0)) {
        $pboStatus = 'Active'
        $pboBadge = '+200 MHz Supported'
        $pboSummary = 'CPU supports +200 MHz PBO Boost Override and full Motherboard power limits.'
        $pboHint = 'Set PBO Limits = Motherboard and CPU Boost Clock Override = +200 MHz in BIOS before tuning.'
    }
    else {
        $pboStatus = 'Opportunity'
        $pboBadge = 'Enable PBO +200'
        $pboSummary = 'CPU supports PBO Limits = Motherboard and +200 MHz Boost Clock Override for extra peak clocks.'
        $pboHint = 'Enable PBO Limits = Motherboard and CPU Boost Clock Override = +200 MHz in BIOS before your first run.'
    }

    $pboPowerObj = [ordered]@{
        id                    = 'pbo_power_envelope'
        supportsBoostOverride = [bool]$supportsBoostOverride
        selectedName          = $pboSelVal
        pptW                  = $pboPptOut
        configuredPowerLimitW = $cfgPptOut
        fusedPowerLimitW      = $fusedPptOut
        hasThermalPptCap      = [bool]$hasThermalPptCap
        thermalPptCapW        = $thermalPptCapW
        status                = $pboStatus
        badgeText             = $pboBadge
        shortSummary          = $pboSummary
        biosPath              = $pboBiosPath
        actionHint            = $pboHint
    }

    # ==========================================================================
    # Unified 5-Lever Unlocks Array (1:1 parity with C# AdvisorUnlockItem)
    # ==========================================================================
    $unlocks = @(
        [ordered]@{
            id           = 'async_eclk'
            title        = 'Async eCLK / BCLK2'
            badgeText    = $eclkBadge
            status       = $eclkStatus
            shortSummary = $eclkSummary
            biosPath     = $eclkBiosPath
            actionHint   = $eclkHint
        },
        [ordered]@{
            id           = 'ddr5_uclk_fclk'
            title        = 'DDR5 1:1 UCLK & FCLK'
            badgeText    = $memBadge
            status       = $memStatus
            shortSummary = $memSummary
            biosPath     = $memBiosPath
            actionHint   = $memHint
        },
        [ordered]@{
            id           = 'x3d_dual_ccd_parking'
            title        = 'Dual-CCD V-Cache Parking'
            badgeText    = $x3dBadge
            status       = $x3dStatus
            shortSummary = $x3dSummary
            biosPath     = $x3dBiosPath
            actionHint   = $x3dHint
        },
        [ordered]@{
            id           = 'zen5_curve_shaper'
            title        = 'Zen 5 Curve Shaper'
            badgeText    = $csBadge
            status       = $csStatus
            shortSummary = $csSummary
            biosPath     = $csBiosPath
            actionHint   = $csHint
        },
        [ordered]@{
            id           = 'pbo_power_envelope'
            title        = 'PBO Boost & Power Envelope'
            badgeText    = $pboBadge
            status       = $pboStatus
            shortSummary = $pboSummary
            biosPath     = $pboBiosPath
            actionHint   = $pboHint
        }
    )

    # ==========================================================================
    # Pre-Flight Vendor BIOS Onboarding Checklist (3-4 crisp steps)
    # ==========================================================================
    $ramPills = switch ($vendor) {
        'ASUS'     { @('Ai Tweaker', 'Ai Overclock Tuner') }
        'MSI'      { @('OC', 'EXPO / A-XMP') }
        'Gigabyte' { @('Tweaker', 'Extreme Memory Profile') }
        'ASRock'   { @('OC Tweaker', 'DRAM Profile') }
        default    { @('BIOS Memory', 'EXPO / XMP') }
    }
    $ramTarget = if ($dimmCountVal -ge 4) {
        'EXPO • 5200–5400 MT/s'
    } elseif ($isDualRank) {
        'EXPO II • 5600–6000 (1:1)'
    } else {
        'EXPO I/II • 6000 (1:1)'
    }
    $ramVerifyStatus = 'Info'
    $ramVerifyText = 'Confirm EXPO & 1:1 UCLK'
    if ($hasGearPenalty) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = '1:2 UCLK detected — set 1:1'
    } elseif ($mtsVal -gt 0 -and $mtsVal -le 4800) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = "Stock ${mtsVal} MT/s — enable EXPO"
    } elseif ($uclkModeVal -eq '1:1' -or $mtsVal -gt 4800 -or $expoOut -eq $true) {
        $ramVerifyStatus = 'Verified'
        $ramVerifyText = if ($mtsVal -gt 0) { "DDR5-${mtsVal} active" } else { 'EXPO active' }
    }

    $pboPills = switch ($vendor) {
        'ASUS'     { @('Ai Tweaker', 'Precision Boost Overdrive') }
        'MSI'      { @('OC', 'AMD Overclocking', 'PBO') }
        'Gigabyte' { @('Tweaker', 'AMD Overclocking', 'PBO') }
        'ASRock'   { @('OC Tweaker', 'AMD Overclocking', 'PBO') }
        default    { @('Advanced', 'AMD Overclocking', 'PBO') }
    }
    $coPills = switch ($vendor) {
        'ASUS'     { @('Ai Tweaker', 'PBO', 'Curve Optimizer') }
        'MSI'      { @('OC', 'AMD Overclocking', 'Curve Optimizer') }
        'Gigabyte' { @('Tweaker', 'AMD Overclocking', 'Curve Optimizer') }
        'ASRock'   { @('OC Tweaker', 'AMD Overclocking', 'Curve Optimizer') }
        default    { @('Advanced', 'AMD Overclocking', 'Curve Optimizer') }
    }

    $coVerifyStatus = 'Info'
    $coVerifyText = 'Confirm BIOS CO = 0'
    if ($hasNonZeroCoVal -eq $true) {
        $coVerifyStatus = 'ActionNeeded'
        $coVerifyText = 'Non-zero CO active in SMU'
    } elseif ($hasNonZeroCoVal -eq $false) {
        $coVerifyStatus = 'Verified'
        $coVerifyText = 'All cores at CO = 0'
    }

    $biosChecklist = [System.Collections.Generic.List[object]]::new()
    $biosChecklist.Add([ordered]@{
        stepNumber       = 1
        id               = 'ram_expo'
        title            = 'Enable Daily RAM Profile'
        breadcrumbPills  = $ramPills
        targetValuePill  = $ramTarget
        whyShort         = 'Lock RAM speed first so IMC load stays constant.'
        liveVerifyStatus = $ramVerifyStatus
        liveVerifyText   = $ramVerifyText
    })
    $biosChecklist.Add([ordered]@{
        stepNumber       = 2
        id               = 'pbo_boost'
        title            = 'Configure PBO & Boost'
        breadcrumbPills  = $pboPills
        targetValuePill  = if ($supportsBoostOverride) { 'Motherboard • +200 MHz' } else { 'Motherboard • Boost Auto' }
        whyShort         = if ($supportsBoostOverride) { 'Opens full power and +200 MHz boost ceiling.' } else { '7000X3D locks FMax; let CO boost clocks.' }
        liveVerifyStatus = if ($hasThermalPptCap) { 'ActionNeeded' } else { 'Info' }
        liveVerifyText   = if ($hasThermalPptCap) { "Thermal cap (${thermalPptCapW}W) active" } else { 'Set in BIOS before first run' }
    })
    $biosChecklist.Add([ordered]@{
        stepNumber       = 3
        id               = 'reset_co'
        title            = 'Reset BIOS Curve Optimizer'
        breadcrumbPills  = $coPills
        targetValuePill  = 'Disabled / 0'
        whyShort         = 'Clean zero baseline for accurate per-core discovery.'
        liveVerifyStatus = $coVerifyStatus
        liveVerifyText   = $coVerifyText
    })
    if ($isDualCcdX3d) {
        $cppcVerifyStatus = if ($vcacheSvcRunning -eq $true -and $gameModeEnabled -ne $false) {
            'Verified'
        } elseif ($vcacheSvcRunning -eq $false -or $gameModeEnabled -eq $false) {
            'ActionNeeded'
        } else {
            'Info'
        }
        $cppcVerifyText = if ($cppcVerifyStatus -eq 'Verified') {
            'V-Cache service & Game Mode OK'
        } elseif ($cppcVerifyStatus -eq 'ActionNeeded') {
            'Check AMD Chipset Driver & Game Mode'
        } else {
            'Set CPPC = Driver in BIOS'
        }
        $biosChecklist.Add([ordered]@{
            stepNumber       = 4
            id               = 'cppc_driver'
            title            = '3D V-Cache Game Parking'
            breadcrumbPills  = @('Advanced', 'AMD CBS', 'SMU Common', 'CPPC Preferred Cores')
            targetValuePill  = 'Driver'
            whyShort         = 'Routes games onto 3D V-Cache CCD0 automatically.'
            liveVerifyStatus = $cppcVerifyStatus
            liveVerifyText   = $cppcVerifyText
        })
    }

    return [ordered]@{
        schemaVersion         = 1
        cpuName               = $cpuNameVal
        archGeneration        = $archVal
        isX3d                 = [bool]$isX3dVal
        isDualCcdX3d          = [bool]$isDualCcdX3d
        ccds                  = [int]$ccdsVal
        mbVendor              = $mbVendorVal
        mbName                = $mbNameVal
        vendor                = $vendor
        supportsBoostOverride = [bool]$supportsBoostOverride
        hasThermalPptCap      = [bool]$hasThermalPptCap
        thermalPptCapW        = $thermalPptCapW
        asyncEclk             = $asyncEclkObj
        memoryAndFabric       = $memoryAndFabricObj
        x3dDualCcdParking     = $x3dDualCcdObj
        zen5CurveShaper       = $zen5CsObj
        pboAndPower           = $pboPowerObj
        unlocks               = $unlocks
        biosChecklist         = $biosChecklist.ToArray()
    }
}

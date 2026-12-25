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
    $pattern = '(?i)(?:ROG\s+)?CROSSHAIR\s+[^\r\n]*(?:X670E|X870E)|(?:X670E|X870E)[^\r\n]*CROSSHAIR|(?:ROG\s+)?STRIX\s+[^\r\n]*(?:B650E-E|X670E-E|X870E-E)|(?:B650E-E|X670E-E|X870E-E)[^\r\n]*STRIX|\bTAICHI\b|AORUS\s+MASTER[^\r\n]*(?:X670E|X870E)|(?:X670E|X870E)[^\r\n]*AORUS\s+MASTER|AORUS\s+TACHYON|MEG\s+(?:X670E|X870E)\s+(?:ACE|GODLIKE)'
    return [bool]($MbName -match $pattern)
}

function Resolve-Am5BiosEntryHelpers {
    param([string]$Vendor = 'Generic AM5')
    switch ($Vendor) {
        'ASUS'     { return [ordered]@{ biosEntryKey = 'Del or F2'; biosAdvancedHint = 'Press F7 for Advanced Mode'; biosSaveKey = 'F10' } }
        'MSI'      { return [ordered]@{ biosEntryKey = 'Del';       biosAdvancedHint = 'Press F7 for Advanced Mode'; biosSaveKey = 'F10' } }
        'Gigabyte' { return [ordered]@{ biosEntryKey = 'Del';       biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
        'ASRock'   { return [ordered]@{ biosEntryKey = 'F2';        biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
        default    { return [ordered]@{ biosEntryKey = 'Del or F2'; biosAdvancedHint = '';                           biosSaveKey = 'F10' } }
    }
}

function Resolve-Am5WatchdogTimerBiosPath {
    param([string]$Vendor = 'Generic AM5')
    switch ($Vendor) {
        'ASUS'     { return 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)' }
        'MSI'      { return 'OC -> Advanced CPU Configuration -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)' }
        'Gigabyte' { return 'Settings -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)' }
        'ASRock'   { return 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)' }
        default    { return 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable (and DF Common Options -> DF Watchdog Timer Interval)' }
    }
}

function Get-Am5StockFusedFmaxCeilingMhz {
    param([string]$CpuName = '')
    if ([string]::IsNullOrWhiteSpace($CpuName)) { return 0 }
    if ($CpuName -imatch '\b([5789]\d{3}(?:X3D|X|F|G|GT)?)\b') {
        $tag = $Matches[1].ToUpperInvariant()
        switch ($tag) {
            '9950X3D' { return 5750 }
            '9950X'   { return 5750 }
            '9900X'   { return 5650 }
            '9900X3D' { return 5550 }
            '9700X'   { return 5550 }
            '7700X'   { return 5550 }
            '9600X'   { return 5450 }
            '7600X'   { return 5450 }
            '9800X3D' { return 5250 }
            '9600'    { return 5250 }
            '9500F'   { return 5050 }
            '7500F'   { return 5050 }
            '8700F'   { return 5050 }
            '8600G'   { return 5050 }
            '8500G'   { return 5050 }
            '7950X'   { return 5850 }
            '7900X'   { return 5700 }
            '7900'    { return 5500 }
            '7700'    { return 5350 }
            '7600'    { return 5150 }
            '8700G'   { return 5150 }
            '8300G'   { return 4950 }
            '8400F'   { return 4750 }
        }
    }
    return 0
}

function Test-Am5PboFmaxBoostActive {
    param(
        [string]$CpuName = '',
        [bool]$SupportsBoostOverride = $true,
        [int]$FmaxMhz = 0
    )
    if (-not $SupportsBoostOverride -or $FmaxMhz -le 0) { return $false }
    $stockCeiling = Get-Am5StockFusedFmaxCeilingMhz -CpuName $CpuName
    if ($stockCeiling -le 0) { return $false }
    return ($FmaxMhz -ge ($stockCeiling + 75))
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
        [Nullable[int]]$InitialFmaxMhz = $null,
        [Nullable[bool]]$MockVcacheServiceInstalled = $null,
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
    $cfgPptOut = if ($null -ne $cfgPptRaw -and [int]$cfgPptRaw -gt 0) {
        $ci = [int]$cfgPptRaw
        if ($ci -gt 1000) { [int][Math]::Round($ci / 1000.0) } else { $ci }
    } else {
        $null
    }

    $fusedPptRaw = if ($null -ne $FusedPowerLimitW) {
        $FusedPowerLimitW
    } else {
        $fDirect = Get-Prop $smuPbo 'fusedPowerLimitW' $null
        if ($null -ne $fDirect) {
            $fDirect
        } else {
            $fLim = Get-Prop $smuPbo 'fusedLimits' $null
            Get-Prop $fLim 'powerLimit' (Get-Prop $hw 'fusedPowerLimitW' $null)
        }
    }
    $fusedPptOut = if ($null -ne $fusedPptRaw -and [int]$fusedPptRaw -gt 0) {
        $fi = [int]$fusedPptRaw
        if ($fi -gt 1000) { [int][Math]::Round($fi / 1000.0) } else { $fi }
    } else {
        $null
    }

    $liveFmaxRaw = if ($null -ne $InitialFmaxMhz -and [int]$InitialFmaxMhz -gt 0) {
        [int]$InitialFmaxMhz
    } else {
        $sf = Get-Prop $smuPbo 'fmaxMhz' $null
        if ($null -ne $sf -and [int]$sf -gt 0) { [int]$sf }
        else {
            $hf = Get-Prop $hw 'initialFmaxMhz' $null
            if ($null -ne $hf -and [int]$hf -gt 0) { [int]$hf }
            else {
                $pf = Get-Prop $pboEnv 'fmaxMhz' $null
                if ($null -ne $pf -and [int]$pf -gt 0) { [int]$pf } else { 0 }
            }
        }
    }
    $liveFmaxMhz = if ($liveFmaxRaw -ge 2000 -and $liveFmaxRaw -le 8000) { [int]$liveFmaxRaw } else { 0 }
    $stockFmaxCeiling = Get-Am5StockFusedFmaxCeilingMhz -CpuName $cpuNameVal
    $pboFmaxBoosted = Test-Am5PboFmaxBoostActive -CpuName $cpuNameVal -SupportsBoostOverride $supportsBoostOverride -FmaxMhz $liveFmaxMhz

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
    $stateStatusVal = if ($null -ne $State) { [string](Get-Prop $State 'status' '') } else { '' }
    $stateCompleted = ($stateStatusVal -ieq 'COMPLETED')
    $biosHelpers = Resolve-Am5BiosEntryHelpers -Vendor $vendor

    # ==========================================================================
    # LEVER 1: Async eCLK / BCLK2 External Clock Generator
    # (Blissful Ignorance: ONLY added to $unlocks when $hasAsyncClockGen is true!)
    # ==========================================================================
    $boardHasAsyncEclk = Test-Am5AsyncEclkBoard -MbName $mbNameVal
    $eclkActive = ($bclkVal -ge 101.0)
    $hasAsyncClockGen = $boardHasAsyncEclk -or $eclkActive

    $eclkBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> eCLK Mode (Asynchronous) -> BCLK2 Frequency' }
        'MSI'      { 'OC -> External Clock Gen -> CPU Base Clock (BCLK2)' }
        'Gigabyte' { 'Tweaker -> CPU Clock Control (Async External Clock)' }
        'ASRock'   { 'OC Tweaker -> External Clock Generator -> BCLK2' }
        default    { 'BIOS Overclocking -> External Clock Generator (Async eCLK / BCLK2)' }
    }

    if ($eclkActive) {
        $bclkFmt = [string]::Format($invCulture, '{0:F1}', $bclkVal)
        $eclkStatus = 'Active'
        $eclkActionable = $false
        $eclkBadge = "✓ ${bclkFmt} MHz"
        $eclkSummary = "Active at ${bclkFmt} MHz; storage stays safe."
        $eclkHint = 'Save separate profiles for each clock speed.'
    }
    elseif ($boardHasAsyncEclk) {
        $eclkStatus = 'Opportunity'
        $eclkActionable = $true
        $eclkBadge = '★ Free Boost'
        $eclkSummary = 'External clock chip enables safe +3-5% boost.'
        $eclkHint = 'Try Async eCLK 102-104 MHz after tuning.'
    }
    else {
        $eclkStatus = 'SafeInfo'
        $eclkActionable = $false
        $eclkBadge = 'Standard Clock'
        $eclkSummary = 'Standard 100 MHz board clock active.'
        $eclkHint = 'Use per-core Curve Optimizer for gains.'
    }

    $asyncEclkObj = [ordered]@{
        id               = 'async_eclk'
        boardSupported   = [bool]$boardHasAsyncEclk
        hasAsyncClockGen = [bool]$hasAsyncClockGen
        isActive         = [bool]$eclkActive
        liveBclkMhz      = $bclkVal
        status           = $eclkStatus
        isActionable     = [bool]$eclkActionable
        badgeText        = $eclkBadge
        shortSummary     = $eclkSummary
        biosPath         = $eclkBiosPath
        actionHint       = $eclkHint
    }

    # ==========================================================================
    # LEVER 2: DDR5 1:1 UCLK & FCLK / VSOC Efficiency
    # ==========================================================================
    $memBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Ai Overclock Tuner (EXPO) & UCLK DIV1 MODE' }
        'MSI'      { 'OC -> EXPO / A-XMP & UCLK DIV1 MODE (UCLK=MEMCLK)' }
        'Gigabyte' { 'Tweaker -> Extreme Memory Profile & UCLK DIV1 MODE' }
        'ASRock'   { 'OC Tweaker -> DRAM Profile Configuration & UCLK=MEMCLK' }
        default    { 'BIOS Memory -> EXPO / XMP & UCLK DIV1 MODE (UCLK=MEMCLK)' }
    }

    $hasGearPenalty = ($uclkModeVal -eq '1:2')
    $hasHighVsoc = ($null -ne $socOut -and $socOut -gt 1.265)
    $socFmt = if ($null -ne $socOut) { [string]::Format($invCulture, '{0:F2}', $socOut) } else { '' }

    if ($hasHighVsoc) {
        $memStatus = 'Warning'
        $memActionable = $true
        $memBadge = "⚠ VSOC ${socFmt}V"
        $memSummary = "Memory voltage is high (${socFmt}V); cap at 1.25V."
        $memHint = 'Lower CPU SOC Voltage to 1.20-1.25V in BIOS.'
    }
    elseif ($hasGearPenalty) {
        $memStatus = 'Warning'
        $memActionable = $true
        $memBadge = '⚠ 1:2 Slow Mode'
        $memSummary = 'Memory runs in slow 1:2 mode; hurts gaming.'
        $memHint = 'Switch to 1:1 mode at 6000 in BIOS.'
    }
    elseif ($dimmCountVal -ge 4 -and $mtsVal -ge 5600) {
        $memStatus = 'Warning'
        $memActionable = $true
        $memBadge = '⚠ 4-Stick Load'
        $memSummary = "4 sticks at ${mtsVal} can cause crashes."
        $memHint = 'Lower RAM speed to 5200-5400 if unstable.'
    }
    elseif (($mtsVal -gt 0 -and $mtsVal -le 4800) -or ($expoOut -eq $false -and $mtsVal -le 4800)) {
        $memStatus = 'Warning'
        $memActionable = $true
        $memBadge = '⚠ Turn On EXPO'
        $memSummary = if ($mtsVal -gt 0) { "RAM stuck at slow ${mtsVal}; turn on EXPO." } else { 'RAM at slow stock speed; turn on EXPO.' }
        $memHint = if ($isDualRank) { 'Turn on EXPO (5400-6000) in BIOS first.' } else { 'Turn on EXPO in BIOS for free speed.' }
    }
    elseif ($uclkModeVal -eq '1:1') {
        $memStatus = 'Active'
        $memActionable = $false
        $memBadge = if ($isDualRank) { '✓ 1:1 Dual-Rank' } else { '✓ 1:1 Fast' }
        $memSummary = if ($mtsVal -gt 0) { "Running fast at ${mtsVal} in ideal 1:1 mode." } else { 'Memory running fast in ideal 1:1 mode.' }
        if ($null -ne $socOut -and $socOut -gt 1.245 -and $socOut -le 1.265) {
            $memHint = "Safe (${socFmt}V); 1.18-1.22V saves ~5W if IMC passes."
        }
        elseif ($null -ne $socOut -and $socOut -gt 0.5 -and $socOut -le 1.245) {
            $memHint = "VSOC ${socFmt}V is in the cool 1.18-1.24V sweet spot."
        }
        else {
            $memHint = 'Already optimal; no BIOS memory change needed.'
        }
    }
    elseif ($isDualRank -and $mtsVal -ge 6000) {
        $memStatus = 'SafeInfo'
        $memActionable = $false
        $memBadge = 'Dual-Rank'
        $memSummary = "Dual-Rank ${mtsVal} active; lower to 5600 if unstable."
        $memHint = 'Confirm 1:1 mode and keep SOC <= 1.25V.'
    }
    elseif ($mtsVal -gt 4800 -or $expoOut -eq $true) {
        $memStatus = 'Active'
        $memActionable = $false
        $memBadge = if ($mtsVal -gt 0) { "✓ ${mtsVal} MT/s" } else { '✓ EXPO Active' }
        $memSummary = if ($mtsVal -gt 0) { "Fast ${mtsVal} RAM active and ready to tune." } else { 'Fast EXPO memory active and ready to tune.' }
        $memHint = 'No changes needed unless stability tests fail.'
    }
    else {
        $memStatus = 'SafeInfo'
        $memActionable = $false
        $memBadge = 'Check EXPO'
        $memSummary = 'Turn on EXPO in BIOS for full speed.'
        $memHint = 'Target 6000 in 1:1 mode before tuning.'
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
        isActionable     = [bool]$memActionable
        badgeText        = $memBadge
        shortSummary     = $memSummary
        biosPath         = $memBiosPath
        actionHint       = $memHint
    }

    # ==========================================================================
    # LEVER 3: Dual-CCD 3D V-Cache Game Parking (9950X3D / 7950X3D)
    # (Blissful Ignorance: ONLY added to $unlocks when $isDualCcdX3d is true!)
    # ==========================================================================
    $x3dBiosPath = switch ($vendor) {
        'MSI'      { 'OC -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)' }
        'Gigabyte' { 'Settings -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)' }
        default    { 'Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores = Auto (or Driver)' }
    }
    $vcacheProbed = $false
    $vcacheSvcInstalled = $null
    $vcacheSvcStatus = 'NotApplicable'
    $vcacheSvcRunning = $null
    $gameModeEnabled = $null

    if ($isDualCcdX3d) {
        if ($null -ne $MockVcacheServiceInstalled -or $null -ne $MockVcacheServiceRunning) {
            $vcacheProbed = $true
            if ($MockVcacheServiceInstalled -eq $false) {
                $vcacheSvcInstalled = $false
                $vcacheSvcRunning = $false
                $vcacheSvcStatus = 'Missing'
            }
            elseif ($MockVcacheServiceRunning -eq $true) {
                $vcacheSvcInstalled = $true
                $vcacheSvcRunning = $true
                $vcacheSvcStatus = 'Running'
            }
            else {
                # Installed-but-stopped default when MockVcacheServiceRunning=$false and MockVcacheServiceInstalled=$null (or $true)
                $vcacheSvcInstalled = $true
                $vcacheSvcRunning = $false
                $vcacheSvcStatus = 'Stopped'
            }
        }
        elseif (-not $SkipLiveSystemQueries) {
            try {
                $svc = Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue
                $vcacheProbed = $true
                if ($null -eq $svc) {
                    $vcacheSvcInstalled = $false
                    $vcacheSvcStatus = 'Missing'
                    $vcacheSvcRunning = $false
                }
                elseif ([string]$svc.Status -eq 'Running') {
                    $vcacheSvcInstalled = $true
                    $vcacheSvcStatus = 'Running'
                    $vcacheSvcRunning = $true
                }
                else {
                    $vcacheSvcInstalled = $true
                    $vcacheSvcStatus = [string]$svc.Status
                    $vcacheSvcRunning = $false
                }
            }
            catch {
                $vcacheProbed = $false
                $vcacheSvcInstalled = $null
                $vcacheSvcStatus = 'Unknown'
                $vcacheSvcRunning = $null
            }
        }
        else {
            $vcacheProbed = $false
            $vcacheSvcInstalled = $null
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

        if ($vcacheProbed -and ($vcacheSvcStatus -eq 'Missing' -or $vcacheSvcInstalled -eq $false)) {
            $x3dStatus = 'Warning'
            $x3dActionable = $true
            $x3dBadge = '⚠ Install AMD Driver'
            $x3dSummary = 'AMD 3D V-Cache driver missing in Windows (BIOS Auto is fine).'
            $x3dHint = 'Install AMD Chipset Driver in Windows — no BIOS edit needed.'
        }
        elseif ($vcacheProbed -and $vcacheSvcInstalled -eq $true -and $vcacheSvcRunning -eq $false) {
            $x3dStatus = 'Warning'
            $x3dActionable = $true
            $x3dBadge = '⚠ Check CPPC Auto'
            $x3dSummary = '3D V-Cache service is installed but stopped.'
            $x3dHint = 'Keep BIOS CPPC Preferred Cores on Auto (or Driver) and reboot.'
        }
        elseif ($vcacheProbed -and $vcacheSvcRunning -eq $true -and $gameModeEnabled -eq $false) {
            $x3dStatus = 'Warning'
            $x3dActionable = $true
            $x3dBadge = '⚠ Game Mode Off'
            $x3dSummary = 'Windows Game Mode is off; turn it on for core parking.'
            $x3dHint = 'Enable Windows Settings -> Gaming -> Game Mode (no BIOS edit).'
        }
        elseif ($vcacheProbed -and $vcacheSvcRunning -eq $true) {
            $x3dStatus = 'Active'
            $x3dActionable = $false
            $x3dBadge = '✓ Active'
            $x3dSummary = '3D V-Cache gaming service active (BIOS Auto = Driver).'
            $x3dHint = 'Keep Windows Game Mode and Balanced power on.'
        }
        else {
            $x3dStatus = 'Opportunity'
            $x3dActionable = $true
            $x3dBadge = '★ X3D Parking'
            $x3dSummary = 'Keep BIOS CPPC on Auto (or Driver) + AMD Chipset Driver.'
            $x3dHint = 'BIOS Auto works automatically once AMD Chipset Driver is installed.'
        }
    }
    else {
        $x3dStatus = 'SafeInfo'
        $x3dActionable = $false
        $x3dBadge = 'Not Needed'
        $x3dSummary = 'Standard single-group CPU layout active.'
        $x3dHint = 'No extra gaming setup needed.'
    }

    $x3dDualCcdObj = [ordered]@{
        id                     = 'x3d_dual_ccd_parking'
        applicable             = [bool]$isDualCcdX3d
        vcacheServiceProbed    = [bool]$vcacheProbed
        vcacheServiceInstalled = $vcacheSvcInstalled
        vcacheServiceStatus    = $vcacheSvcStatus
        vcacheServiceRunning   = $vcacheSvcRunning
        gameModeEnabled        = $gameModeEnabled
        recommendedCppcMode    = if ($isDualCcdX3d) { 'Auto (Driver)' } else { 'Auto' }
        status                 = $x3dStatus
        isActionable           = [bool]$x3dActionable
        badgeText              = $x3dBadge
        shortSummary           = $x3dSummary
        biosPath               = $x3dBiosPath
        actionHint             = $x3dHint
    }

    # ==========================================================================
    # LEVER 4: Zen 5 Curve Shaper Companion (Ryzen 9000 / 9800X3D / 9950X3D)
    # (Blissful Ignorance: ONLY added to $unlocks when $isZen5 is true!)
    # ==========================================================================
    $csBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper' }
        'MSI'      { 'OC -> AMD Overclocking -> PBO -> Curve Shaper' }
        'Gigabyte' { 'Tweaker -> AMD Overclocking -> PBO -> Curve Shaper' }
        'ASRock'   { 'OC Tweaker -> AMD Overclocking -> PBO -> Curve Shaper' }
        default    { 'Advanced -> AMD Overclocking -> PBO -> Curve Shaper' }
    }
    $csRecipe = 'Min/Low Freq: +5 to +10 (guards idle stability); Med/High Freq (Low/Med Temp): -10 to -20; Max Freq High Temp: 0 to -5.'

    if ($isZen5) {
        if ($csHasNonZeroVal) {
            $csStatus = 'Active'
            $csActionable = $false
            $csBadge = '✓ Active'
            $csSummary = 'Zen 5 Curve Shaper active (auto-applied live in Windows).'
            $csHint = 'Undervolty auto-tunes Med/High/Max bands; Low stays at 0.'
        }
        else {
            $csStatus = 'Opportunity'
            $csActionable = $true
            $csBadge = '★ Zen 5 Bonus'
            $csSummary = 'Auto-tuned & applied live from Windows (Med/High/Max bands).'
            $csHint = 'Runs automatically after per-core CO — no BIOS edits needed.'
        }
    }
    else {
        $csStatus = 'SafeInfo'
        $csActionable = $false
        $csBadge = 'Not Applicable'
        $csSummary = 'Per-core Curve Optimizer is your tuning tool.'
        $csHint = 'Use per-core Curve Optimizer.'
    }

    $zen5CsObj = [ordered]@{
        id           = 'zen5_curve_shaper'
        applicable   = [bool]$isZen5
        supported    = [bool]$csSupportedVal
        hasNonZero   = [bool]$csHasNonZeroVal
        tiers        = @($csTiersVal)
        recipe       = $csRecipe
        status       = $csStatus
        isActionable = [bool]$csActionable
        badgeText    = $csBadge
        shortSummary = $csSummary
        biosPath     = $csBiosPath
        actionHint   = $csHint
    }

    # ==========================================================================
    # LEVER 5: PBO Boost & Power Envelope (+200 MHz Override + Thermal PPT Cap)
    # ==========================================================================
    $pboBiosPath = switch ($vendor) {
        'ASUS'     { 'Ai Tweaker -> Precision Boost Overdrive' }
        'MSI'      { 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO' }
        'Gigabyte' { 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO' }
        'ASRock'   { 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive' }
        default    { 'Advanced -> AMD Overclocking -> Precision Boost Overdrive' }
    }

    $pboExplicitMode = (-not [string]::IsNullOrWhiteSpace($pboSelVal)) -and ($pboSelVal -ine 'BIOS_Current')
    $pboPptBoosted = ($null -ne $cfgPptOut -and $cfgPptOut -gt 0 -and ($null -eq $fusedPptOut -or $fusedPptOut -le 0 -or $cfgPptOut -gt $fusedPptOut))

    if ($hasThermalPptCap) {
        $capLbl = if ($null -ne $thermalPptCapW) { "${thermalPptCapW}W" } else { 'Stepped' }
        $pboStatus = 'Warning'
        $pboActionable = $true
        $pboBadge = "⚠ ${capLbl} Cap"
        $pboSummary = "Power capped at ${capLbl}; unlock for full speed."
        $pboHint = 'Click Unlock Full Power to remove the cap.'
    }
    elseif (-not $supportsBoostOverride) {
        $pboStatus = 'SafeInfo'
        $pboActionable = $false
        $pboBadge = 'Locked FMax'
        $pboSummary = '7000X3D locks boost; undervolting still adds speed.'
        $pboHint = 'Keep Boost Auto; let Undervolty tune cores.'
    }
    elseif ($pboPptBoosted -or $pboFmaxBoosted -or $pboExplicitMode -or $stateCompleted) {
        $pboStatus = 'Active'
        $pboActionable = $false
        if ($pboFmaxBoosted) {
            $pboBadge = "✓ ${liveFmaxMhz} MHz"
            $pboSummary = "AMD PBO boost active (${liveFmaxMhz} MHz ceiling)."
        } else {
            $pboBadge = '✓ +200 Ready'
            $pboSummary = 'AMD boost and board power limits active.'
        }
        $pboHint = 'Ready for tuning; no BIOS change needed.'
    }
    else {
        $pboStatus = 'Opportunity'
        $pboActionable = $true
        $pboBadge = '★ +200 MHz'
        $pboSummary = 'Turn on AMD Boost for extra speed.'
        $pboHint = 'Set PBO Motherboard and +200 MHz Boost.'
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
        isActionable          = [bool]$pboActionable
        badgeText             = $pboBadge
        shortSummary          = $pboSummary
        biosPath              = $pboBiosPath
        actionHint            = $pboHint
    }

    # ==========================================================================
    # Unified Blissful-Ignorance Unlocks Array (1:1 parity with C# AdvisorUnlockItem)
    # ==========================================================================
    $unlocksList = [System.Collections.Generic.List[object]]::new()
    if ($hasAsyncClockGen) {
        $unlocksList.Add([ordered]@{
            id           = 'async_eclk'
            title        = 'Async eCLK / BCLK2'
            badgeText    = $eclkBadge
            status       = $eclkStatus
            isActionable = [bool]$eclkActionable
            shortSummary = $eclkSummary
            biosPath     = $eclkBiosPath
            actionHint   = $eclkHint
        })
    }
    $unlocksList.Add([ordered]@{
        id           = 'ddr5_uclk_fclk'
        title        = 'DDR5 1:1 UCLK & FCLK'
        badgeText    = $memBadge
        status       = $memStatus
        isActionable = [bool]$memActionable
        shortSummary = $memSummary
        biosPath     = $memBiosPath
        actionHint   = $memHint
    })
    if ($isDualCcdX3d) {
        $unlocksList.Add([ordered]@{
            id           = 'x3d_dual_ccd_parking'
            title        = 'Dual-CCD 3D V-Cache Parking'
            badgeText    = $x3dBadge
            status       = $x3dStatus
            isActionable = [bool]$x3dActionable
            shortSummary = $x3dSummary
            biosPath     = $x3dBiosPath
            actionHint   = $x3dHint
        })
    }
    if ($isZen5) {
        $unlocksList.Add([ordered]@{
            id           = 'zen5_curve_shaper'
            title        = 'Zen 5 Curve Shaper'
            badgeText    = $csBadge
            status       = $csStatus
            isActionable = [bool]$csActionable
            shortSummary = $csSummary
            biosPath     = $csBiosPath
            actionHint   = $csHint
        })
    }
    $unlocksList.Add([ordered]@{
        id           = 'pbo_power_envelope'
        title        = 'PBO Boost & Power Mode'
        badgeText    = $pboBadge
        status       = $pboStatus
        isActionable = [bool]$pboActionable
        shortSummary = $pboSummary
        biosPath     = $pboBiosPath
        actionHint   = $pboHint
    })
    if ((-not $stateCompleted) -and ($hasNonZeroCoVal -eq $true)) {
        $coResetBiosPath = switch ($vendor) {
            'ASUS'     { 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer' }
            'MSI'      { 'OC -> AMD Overclocking -> Curve Optimizer' }
            'Gigabyte' { 'Tweaker -> AMD Overclocking -> Curve Optimizer' }
            'ASRock'   { 'OC Tweaker -> AMD Overclocking -> Curve Optimizer' }
            default    { 'Advanced -> AMD Overclocking -> PBO -> Curve Optimizer' }
        }
        $unlocksList.Add([ordered]@{
            id           = 'bios_co_nonzero'
            title        = 'BIOS Curve Optimizer Active'
            badgeText    = '⚠ Reset CO = 0'
            status       = 'Warning'
            isActionable = $true
            shortSummary = 'Existing BIOS undervolt detected before tuning.'
            biosPath     = $coResetBiosPath
            actionHint   = 'Reset BIOS Curve Optimizer to 0 so every core tests cleanly.'
        })
    }
    $unlocks = $unlocksList.ToArray()

    # ==========================================================================
    # Pre-Flight Vendor BIOS Onboarding Checklist (3-4 steps, 1:1 parity with C#)
    # ==========================================================================
    $ramPills = switch ($vendor) {
        'ASUS'     { @('Ai Tweaker', 'Ai Overclock Tuner') }
        'MSI'      { @('OC', 'EXPO / A-XMP') }
        'Gigabyte' { @('Tweaker', 'Extreme Memory Profile') }
        'ASRock'   { @('OC Tweaker', 'DRAM Profile') }
        default    { @('BIOS Memory', 'EXPO / XMP') }
    }
    if ($hasGearPenalty) {
        $ramTarget = 'UCLK=MEMCLK (1:1)'
        $ramWhy = 'Switch memory to fast mode before tuning.'
    } elseif ($hasHighVsoc) {
        $ramTarget = 'SOC <= 1.25V'
        $ramWhy = 'Keep memory voltage cool and safe daily.'
    } elseif ($dimmCountVal -ge 4) {
        $ramTarget = 'EXPO • 5200-5400'
        $ramWhy = 'Keep 4 memory sticks stable before tuning.'
    } elseif ($isDualRank) {
        $ramTarget = 'EXPO I • 5600-6000'
        $ramWhy = 'Set your fast RAM profile before tuning.'
    } else {
        $ramTarget = 'EXPO I'
        $ramWhy = 'Turn on full RAM speed before tuning.'
    }

    if ($hasGearPenalty) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = '1:2 gear — set 1:1'
        $ramPlainStatus = 'Running in slow mode — fix in BIOS'
        $ramNeedsBios = $true
    } elseif ($hasHighVsoc) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = "VSOC ${socFmt}V — cap 1.25V"
        $ramPlainStatus = 'Memory voltage high — lower in BIOS'
        $ramNeedsBios = $true
    } elseif ($dimmCountVal -ge 4 -and $mtsVal -ge 5600) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = "4-DIMM @ ${mtsVal} — lower"
        $ramPlainStatus = '4 memory sticks — lower speed slightly'
        $ramNeedsBios = $true
    } elseif (($mtsVal -gt 0 -and $mtsVal -le 4800) -or ($expoOut -eq $false -and $mtsVal -le 4800)) {
        $ramVerifyStatus = 'ActionNeeded'
        $ramVerifyText = if ($mtsVal -gt 0) { "Stock ${mtsVal} — set EXPO" } else { 'EXPO off — enable' }
        $ramPlainStatus = if ($mtsVal -gt 0) { "Running slow (${mtsVal}) — turn on EXPO" } else { 'Running slow — turn on EXPO' }
        $ramNeedsBios = $true
    } elseif ($uclkModeVal -eq '1:1' -or $mtsVal -gt 4800 -or $expoOut -eq $true) {
        $ramVerifyStatus = 'Verified'
        if ($uclkModeVal -eq '1:1') {
            $ramVerifyText = if ($mtsVal -gt 0) { "✓ ${mtsVal} MT/s • 1:1" } else { '✓ 1:1 Active' }
        } else {
            $ramVerifyText = if ($mtsVal -gt 0) { "✓ ${mtsVal} MT/s" } else { '✓ EXPO Active' }
        }
        $ramPlainStatus = if ($mtsVal -gt 0) { "Full speed active (${mtsVal})" } else { 'Full speed active' }
        $ramNeedsBios = $false
    } else {
        $ramVerifyStatus = 'Info'
        $ramVerifyText = 'Set in BIOS'
        $ramPlainStatus = 'Turn on EXPO in BIOS'
        $ramNeedsBios = $true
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
        default    { @('Advanced', 'PBO', 'Curve Optimizer') }
    }
    $cppcPills = switch ($vendor) {
        'MSI'      { @('OC', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
        'Gigabyte' { @('Settings', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
        default    { @('Advanced', 'AMD CBS', 'SMU', 'CPPC Preferred Cores') }
    }

    if ($null -ne $cfgPptOut -and $null -ne $fusedPptOut -and $cfgPptOut -gt $fusedPptOut) {
        $pboVerifyStatus = 'Verified'
        $pboVerifyText = "✓ PBO (${cfgPptOut}W)"
        $pboPlainStatus = 'Ready'
        $pboNeedsBios = $false
    } elseif ($pboFmaxBoosted) {
        $pboVerifyStatus = 'Verified'
        $pboVerifyText = "✓ ${liveFmaxMhz} MHz (+$($liveFmaxMhz - $stockFmaxCeiling))"
        $pboPlainStatus = 'Ready'
        $pboNeedsBios = $false
    } elseif ($stateCompleted) {
        $pboVerifyStatus = 'Verified'
        $pboVerifyText = '✓ PBO Ready'
        $pboPlainStatus = 'Ready'
        $pboNeedsBios = $false
    } elseif (-not $supportsBoostOverride) {
        $pboVerifyStatus = 'Verified'
        $pboVerifyText = '✓ Auto Boost'
        $pboPlainStatus = 'Ready (auto boost active)'
        $pboNeedsBios = $false
    } else {
        $pboVerifyStatus = 'ActionNeeded'
        $pboVerifyText = 'Enable in BIOS'
        $pboPlainStatus = 'Turn on in BIOS for extra boost'
        $pboNeedsBios = $true
    }

    if ($stateCompleted) {
        $coVerifyStatus = 'Verified'
        $coVerifyText = '✓ Active Curve'
        $coPlainStatus = 'Managed by Undervolty'
        $coNeedsBios = $false
    } elseif ($hasNonZeroCoVal -eq $true) {
        $coVerifyStatus = 'ActionNeeded'
        $coVerifyText = 'Non-zero CO — reset'
        $coPlainStatus = 'Reset old undervolt to 0 first'
        $coNeedsBios = $true
    } elseif ($hasNonZeroCoVal -eq $false) {
        $coVerifyStatus = 'Verified'
        $coVerifyText = '✓ Verified CO = 0'
        $coPlainStatus = 'Clean (at stock 0)'
        $coNeedsBios = $false
    } else {
        $coVerifyStatus = 'Info'
        $coVerifyText = 'Keep CO = 0'
        $coPlainStatus = 'Clean (stock default)'
        $coNeedsBios = $false
    }

    $biosChecklist = [System.Collections.Generic.List[object]]::new()
    $biosChecklist.Add([ordered]@{
        stepNumber       = 1
        id               = 'ram_expo'
        title            = 'Enable EXPO / RAM Speed'
        plainTitle       = 'Memory Speed'
        plainStatusText  = $ramPlainStatus
        needsBiosChange  = [bool]$ramNeedsBios
        breadcrumbPills  = $ramPills
        targetValuePill  = $ramTarget
        whyShort         = $ramWhy
        liveVerifyStatus = $ramVerifyStatus
        liveVerifyText   = $ramVerifyText
    })
    $biosChecklist.Add([ordered]@{
        stepNumber       = 2
        id               = 'pbo_boost'
        title            = if ($supportsBoostOverride) { 'Enable PBO & Boost' } else { 'Enable PBO (Motherboard)' }
        plainTitle       = 'AMD Boost'
        plainStatusText  = $pboPlainStatus
        needsBiosChange  = [bool]$pboNeedsBios
        breadcrumbPills  = $pboPills
        targetValuePill  = if ($supportsBoostOverride) { 'Enabled • +200 MHz' } else { 'Motherboard Limits' }
        whyShort         = if ($supportsBoostOverride) { 'Lets your CPU boost higher before undervolting.' } else { '7000X3D locks max boost; undervolting still helps.' }
        liveVerifyStatus = $pboVerifyStatus
        liveVerifyText   = $pboVerifyText
    })
    $biosChecklist.Add([ordered]@{
        stepNumber       = 3
        id               = 'reset_co'
        title            = 'Reset Curve Optimizer to 0'
        plainTitle       = 'Starting Curve'
        plainStatusText  = $coPlainStatus
        needsBiosChange  = [bool]$coNeedsBios
        breadcrumbPills  = $coPills
        targetValuePill  = 'Disabled / 0'
        whyShort         = 'Starts from zero so each core tests cleanly.'
        liveVerifyStatus = $coVerifyStatus
        liveVerifyText   = $coVerifyText
    })
    if ($isDualCcdX3d) {
        $cppcStepTitle = '3D V-Cache Game Parking'
        $cppcStepPlainTitle = '3D V-Cache Gaming'
        $cppcStepPills = $cppcPills
        $cppcTargetPill = 'Auto / Driver'
        $cppcWhyShort = 'Keeps games running on your fast V-Cache cores.'

        if ($vcacheProbed -and ($vcacheSvcStatus -eq 'Missing' -or $vcacheSvcInstalled -eq $false)) {
            $cppcStepTitle = '3D V-Cache Chipset Driver'
            $cppcStepPlainTitle = '3D V-Cache Gaming'
            $cppcStepPills = @('Windows', 'AMD Chipset Driver')
            $cppcTargetPill = 'AMD Chipset Driver'
            $cppcWhyShort = 'Installs AMD 3D V-Cache service (BIOS Auto works automatically).'
            $cppcVerifyStatus = 'Info'
            $cppcVerifyText = 'Install in Windows'
            $cppcPlainStatus = 'Install AMD Chipset Driver in Windows'
            $cppcNeedsBios = $false
        } elseif ($vcacheProbed -and $vcacheSvcInstalled -eq $true -and $vcacheSvcRunning -eq $false) {
            $cppcStepTitle = '3D V-Cache Game Parking'
            $cppcTargetPill = 'Auto (or Driver)'
            $cppcVerifyStatus = 'ActionNeeded'
            $cppcVerifyText = 'Set Auto / Driver'
            $cppcPlainStatus = 'Set CPPC to Auto (or Driver) in BIOS'
            $cppcNeedsBios = $true
        } elseif ($vcacheProbed -and $vcacheSvcRunning -eq $true -and $gameModeEnabled -eq $false) {
            $cppcStepPills = @('Windows Settings', 'Gaming', 'Game Mode')
            $cppcTargetPill = 'Game Mode On'
            $cppcVerifyStatus = 'Info'
            $cppcVerifyText = 'Enable Game Mode'
            $cppcPlainStatus = 'Turn on Windows Game Mode'
            $cppcNeedsBios = $false
        } elseif ($vcacheProbed -and $vcacheSvcRunning -eq $true) {
            $cppcTargetPill = 'Auto / Driver'
            $cppcVerifyStatus = 'Verified'
            $cppcVerifyText = '✓ V-Cache Active'
            $cppcPlainStatus = 'Active'
            $cppcNeedsBios = $false
        } else {
            $cppcTargetPill = 'Auto / Driver'
            $cppcVerifyStatus = if ($stateCompleted) { 'Verified' } else { 'Info' }
            $cppcVerifyText = if ($stateCompleted) { '✓ V-Cache Ready' } else { 'Auto + AMD Driver' }
            $cppcPlainStatus = if ($stateCompleted) { 'Active' } else { 'Keep BIOS Auto + AMD Chipset Driver' }
            $cppcNeedsBios = $false
        }
        $biosChecklist.Add([ordered]@{
            stepNumber       = 4
            id               = 'cppc_driver'
            title            = $cppcStepTitle
            plainTitle       = $cppcStepPlainTitle
            plainStatusText  = $cppcPlainStatus
            needsBiosChange  = [bool]$cppcNeedsBios
            breadcrumbPills  = $cppcStepPills
            targetValuePill  = $cppcTargetPill
            whyShort         = $cppcWhyShort
            liveVerifyStatus = $cppcVerifyStatus
            liveVerifyText   = $cppcVerifyText
        })
    }

    $readyCount = 0
    $actionCount = 0
    $needsBiosCount = 0
    foreach ($stItem in $biosChecklist) {
        if ($stItem.needsBiosChange) { $needsBiosCount++ }
        if ($stItem.liveVerifyStatus -ieq 'Verified') { $readyCount++ }
        elseif ($stItem.liveVerifyStatus -ieq 'ActionNeeded') { $actionCount++ }
    }
    $totalSteps = $biosChecklist.Count
    $readinessBadge = if ($totalSteps -gt 0 -and $readyCount -eq $totalSteps) {
        '✓ Ready'
    } elseif ($actionCount -gt 0 -or $readyCount -gt 0) {
        "${readyCount}/${totalSteps} Ready"
    } else {
        "${totalSteps} Quick BIOS Steps"
    }

    $watchdogPath = Resolve-Am5WatchdogTimerBiosPath -Vendor $vendor
    $watchdogGuidanceObj = [ordered]@{
        recommendedSetting = 'Core Watchdog Timer Enable = Enabled (~1.3s-2.7s) & DF Watchdog Timer Interval = Auto/Short'
        biosPath           = $watchdogPath
        summary            = 'Optional unattended crash-recovery tip: enabling AMD CBS Core/DF Watchdog Timers turns silent hard-hangs (black screen / frozen fans) into automatic hardware resets so Undervolty-Resume recovers unattended.'
    }

    return [ordered]@{
        schemaVersion         = 1
        cpuName               = $cpuNameVal
        archGeneration        = $archVal
        isZen5                = [bool]$isZen5
        isX3d                 = [bool]$isX3dVal
        isDualCcdX3d          = [bool]$isDualCcdX3d
        ccds                  = [int]$ccdsVal
        mbVendor              = $mbVendorVal
        mbName                = $mbNameVal
        vendor                = $vendor
        supportsBoostOverride = [bool]$supportsBoostOverride
        hasAsyncEclk          = [bool]$hasAsyncClockGen
        isEclkActive          = [bool]$eclkActive
        hasThermalPptCap      = [bool]$hasThermalPptCap
        thermalPptCapW        = $thermalPptCapW
        biosEntryKey          = $biosHelpers.biosEntryKey
        biosAdvancedHint      = $biosHelpers.biosAdvancedHint
        biosSaveKey           = $biosHelpers.biosSaveKey
        needsAnyBiosChange    = [bool]($needsBiosCount -gt 0)
        needsBiosChangeCount  = [int]$needsBiosCount
        readyStepCount        = [int]$readyCount
        actionNeededStepCount = [int]$actionCount
        totalStepCount        = [int]$totalSteps
        readinessBadgeText    = $readinessBadge
        asyncEclk             = $asyncEclkObj
        memoryAndFabric       = $memoryAndFabricObj
        x3dDualCcdParking     = $x3dDualCcdObj
        zen5CurveShaper       = $zen5CsObj
        pboAndPower           = $pboPowerObj
        watchdogTimerGuidance = $watchdogGuidanceObj
        unlocks               = $unlocks
        biosChecklist         = $biosChecklist.ToArray()
    }
}

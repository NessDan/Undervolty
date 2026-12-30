#Requires -Version 7.0
<#
.SYNOPSIS
    Automated 5-Phase Windows GPU Undervolt Finder CLI wrapper (Zero MSI Afterburner).
.DESCRIPTION
    Drives Undervolty's native NVML v1 (0x01000018) + NVAPI core voltage (0x465F9BCF) +
    built-in CUDA PTX JIT & D3D11 3D Raster/Shader discovery engine across 5 phases:
      Phase 0: Stock Baseline (warm 3D + Compute + GDDR7 bandwidth reference)
      Phase 1: Core V/F Curve Sweep ("Shift + Cap", +45 -> +30 -> +15 MHz, zero-reboot TDR recovery)
      Phase 2: Idle <-> Boost Transient Cliff-Drop Gate (P8 <-> P0 pulses + clock stretch detection)
      Phase 3: GDDR7 Memory Bandwidth-Knee Sweep (+250 MHz steps, stops on checksum error or ECC dip)
      Phase 4: Safety Margin (-15 MHz Core / -250 MHz Mem), Combined Soak, Stock-vs-Tuned A/B & .uvgpu.json save
.EXAMPLE
    .\scripts\Start-GpuUndervoltFinder.ps1 -Goal SweetSpot -Profile Standard
    .\scripts\Start-GpuUndervoltFinder.ps1 -Goal Quiet -Profile Quick -Simulate
    .\scripts\Start-GpuUndervoltFinder.ps1 -ProbeOnly
    .\scripts\Start-GpuUndervoltFinder.ps1 -ResetToStock
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('SweetSpot', 'Quiet', 'MaxFps')]
    [string]$Goal = 'SweetSpot',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('Quick', 'Standard', 'Overnight')]
    [string]$Profile = 'Standard',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(-60, 0)]
    [int]$SafetyMarginCoreMhz = -15,

    [Parameter(ParameterSetName = 'Run')]
    [ValidateRange(-1000, 0)]
    [int]$SafetyMarginMemMhz = -250,

    [Parameter(ParameterSetName = 'Run')]
    [switch]$Simulate,

    [Parameter(ParameterSetName = 'Probe', Mandatory)]
    [switch]$ProbeOnly,

    [Parameter(ParameterSetName = 'Status', Mandatory)]
    [switch]$Status,

    [Parameter(ParameterSetName = 'Reset', Mandatory)]
    [switch]$ResetToStock,

    [string]$RuntimeRootOverride = '',
    [int]$DeviceIndex = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\GpuTuner.ps1')

$cfg = Get-UndervoltConfig -RuntimeRootOverride $RuntimeRootOverride

if ($ProbeOnly) {
    $caps = Get-GpuCapabilities -DeviceIndex $DeviceIndex
    $caps | ConvertTo-Json -Depth 6
    exit $(if ($caps.ok) { 0 } else { 1 })
}

if ($Status) {
    $payload = [ordered]@{
        capabilities = Get-GpuCapabilities -DeviceIndex $DeviceIndex
        discovery    = Get-GpuDiscoveryState -Config $cfg
        bootStartup  = Get-GpuBootAutoApplyStatus -Config $cfg
        profiles     = @(Get-SavedGpuProfiles -Config $cfg)
    }
    $payload | ConvertTo-Json -Depth 8
    exit 0
}

$exePath = Resolve-UndervoltyGpuExePath -RepoRoot $cfg.RepoRoot
if ([string]::IsNullOrWhiteSpace($exePath)) {
    throw "Undervolty.exe not found. Build it first via .\scripts\Build-UndervoltyApp.ps1."
}

$stateDir = $cfg.Paths.StateDir
$profilesDir = $cfg.Paths.ProfilesDir
$logsDir = $cfg.Paths.LogsDir

if ($ResetToStock) {
    $out = (& $exePath --gpu-reset --device $DeviceIndex --state-dir $stateDir 2>&1 | Out-String).Trim()
    if ($out) { Write-Host $out }
    exit $LASTEXITCODE
}

$cliArgs = @(
    '--gpu-finder',
    '--goal', $Goal,
    '--profile', $Profile,
    '--safety-core', $SafetyMarginCoreMhz,
    '--safety-mem', $SafetyMarginMemMhz,
    '--device', $DeviceIndex,
    '--state-dir', $stateDir,
    '--profiles-dir', $profilesDir,
    '--logs-dir', $logsDir
)
if ($Simulate) {
    $cliArgs += '--simulate'
}

$jsonOut = (& $exePath @cliArgs 2>&1 | Out-String).Trim()
if ($jsonOut) {
    Write-Output $jsonOut
}
exit $LASTEXITCODE

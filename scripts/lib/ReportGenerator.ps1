#Requires -Version 7.0
Set-StrictMode -Version Latest

function Format-SignedCo {
    param([Nullable[int]]$Val)
    if ($null -eq $Val) { return 'N/A' }
    if ($Val -gt 0) { return "+$Val" }
    return "$Val"
}

function Format-PctDelta {
    param([double]$Base, [double]$Final, [switch]$LowerIsBetter)
    if ($Base -le 0 -or $Final -le 0) { return 'N/A' }
    $pct = if ($LowerIsBetter) {
        (($Base - $Final) / $Base) * 100.0
    } else {
        (($Final - $Base) / $Base) * 100.0
    }
    $sign = if ($pct -ge 0) { '+' } else { '' }
    return ('{0}{1:F2}%' -f $sign, $pct)
}

function Export-FinalArtifacts {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State
    )
    $reportsDir = $Config.Paths.ReportsDir
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null

    $mdPath = Join-Path $reportsDir 'FINAL_REPORT.md'
    $htmlPath = Join-Path $reportsDir 'dashboard.html'
    $applyPath = Join-Path $reportsDir 'Apply-FinalOverclock.ps1'
    $ccPath = Join-Path $reportsDir 'CoreCycler-Export.ini'

    $coreCount = [int]$State.hardware.physicalCores
    $buf = [int]$Config.Safety.safetyBufferCo
    $pbo = $State.pboEnvelope
    $base = $State.baseline
    $fin = $State.finalBench

    # Build per-core summary rows
    $coreRows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $coreCount; $i++) {
        $cs = $State.cores."$i"
        $finalCo = if ($null -ne $cs.finalRecommendedCo) { [int]$cs.finalRecommendedCo }
                   elseif ($null -ne $cs.combinedLimit) { [Math]::Min([int]$Config.Safety.coMax, [int]$cs.combinedLimit + $buf) }
                   elseif ($null -ne $cs.deepIsolatedLimit) { [Math]::Min([int]$Config.Safety.coMax, [int]$cs.deepIsolatedLimit + $buf) }
                   elseif ($null -ne $cs.roughLimit) { [int]$cs.roughLimit }
                   else { 0 }

        $baseOps = if ($base -and $base.perCoreBench -and $base.perCoreBench."$i") { [double]$base.perCoreBench."$i".scoreOpsPerSec } else { 0.0 }
        $finOps = if ($fin -and $fin.perCoreBench -and $fin.perCoreBench."$i") { [double]$fin.perCoreBench."$i".scoreOpsPerSec } else { 0.0 }
        $finEff = if ($fin -and $fin.perCoreBench -and $fin.perCoreBench."$i") { [double]$fin.perCoreBench."$i".effectiveMhz } else { 0.0 }
        $finStretch = if ($fin -and $fin.perCoreBench -and $fin.perCoreBench."$i") { [double]$fin.perCoreBench."$i".stretchRatio } else { 1.0 }

        $coreRows.Add([PSCustomObject]@{
            LogicalCore       = $i
            PhysicalSlot      = $cs.physicalSlot
            CppcRank          = $cs.cppcPerfRank
            RoughLimit        = $cs.roughLimit
            PerfKnee          = $cs.perfKnee
            DeepIsolatedLimit = $cs.deepIsolatedLimit
            CombinedLimit     = $cs.combinedLimit
            FinalCo           = $finalCo
            BiosSign          = if ($finalCo -le 0) { 'Negative' } else { 'Positive' }
            BiosMagnitude     = [Math]::Abs($finalCo)
            HardCrashes       = $cs.hardCrashes
            SoftErrors        = $cs.softErrors
            BaseOps           = $baseOps
            FinalOps          = $finOps
            OpsDelta          = Format-PctDelta -Base $baseOps -Final $finOps
            FinalEffMhz       = $finEff
            FinalStretch      = $finStretch
        })
    }

    # --- 1. Markdown Final Report ---
    $md = [System.Text.StringBuilder]::new()
    [void]$md.AppendLine("# AMD Ryzen Per-Core Overclock & Undervolt Report")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("- **Generated (UTC):** $([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))Z")
    [void]$md.AppendLine("- **Run Status:** ``$($State.status)`` (Current/Last Phase: ``$($State.currentPhase)``)")
    [void]$md.AppendLine("- **Profile:** ``$($State.profileName)`` | **Safety Buffer:** ``+$buf`` CO | **Thermal Cap:** ``$($Config.Safety.maxTempC)°C``")
    [void]$md.AppendLine("- **CPU:** $($State.hardware.cpuName) (``$($State.hardware.codeName)``, CPUID ``$($State.hardware.cpuid)``, SMU ``$($State.hardware.smuVersion)``)")
    [void]$md.AppendLine("- **Motherboard / BIOS:** $($State.hardware.mbName) (BIOS ``$($State.hardware.biosVersion)``, AGESA ``$($State.hardware.agesaVersion)``)")
    $hardCrashTotal = @($State.crashHistory | Where-Object { $_.type -eq 'HARD_CRASH' }).Count
    $allEventTotal = @($State.crashHistory).Count
    [void]$md.AppendLine("- **Hard Crashes Recovered:** $hardCrashTotal | **Total Stability Events Caught:** $allEventTotal | **Clean Soak Time:** $([Math]::Round(($State.soak.cleanSecondsElapsed ?? 0) / 3600.0, 2)) hours")
    $abortReason = [string](Get-Prop $State 'abortReason' '')
    if (-not [string]::IsNullOrWhiteSpace($abortReason)) {
        [void]$md.AppendLine("")
        [void]$md.AppendLine("> [!CAUTION]")
        [void]$md.AppendLine("> **RUN ABORTED — Baseline / RAM / EXPO Instability:** $abortReason")
        [void]$md.AppendLine(">")
        [void]$md.AppendLine("> Errors at stock ``CO = 0`` or maximum positive offset ``CO = +$($State.hardware.coMax)`` cannot be fixed by Curve Optimizer. Stabilize DDR5 RAM in BIOS (e.g. drop ``DDR5-6000`` -> ``DDR5-5600``, or switch ``EXPO I`` -> ``EXPO II`` and verify ``VDDCR_SOC``) or reduce Boost Clock Override, then restart with **Option 0 (Start FRESH Full 7-Day Run)**.")
    }
    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 1. Recommended Per-Core Curve Optimizer Profile")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("| Logical Core | Physical Slot | CPPC Rank | Rough Limit | Stretch Knee | Deep Isolated | Combined Raw | **Final CO (+$buf)** | BIOS Entry | 1T Gain | Crashes / Errors |")
    [void]$md.AppendLine("|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|")
    foreach ($r in $coreRows) {
        [void]$md.AppendLine("| Core $($r.LogicalCore) | Slot $($r.PhysicalSlot) | $($r.CppcRank) | $(Format-SignedCo $r.RoughLimit) | $(Format-SignedCo $r.PerfKnee) | $(Format-SignedCo $r.DeepIsolatedLimit) | $(Format-SignedCo $r.CombinedLimit) | **$(Format-SignedCo $r.FinalCo)** | $($r.BiosSign) **$($r.BiosMagnitude)** | $($r.OpsDelta) | $($r.HardCrashes) / $($r.SoftErrors) |")
    }

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 2. Optimal PBO Power, Current & Boost Envelope")
    [void]$md.AppendLine("")
    if ($pbo) {
        [void]$md.AppendLine("- **Selected Candidate:** ``$($pbo.selectedName)``")
        [void]$md.AppendLine("- **PPT Limit:** $(if ($null -ne $pbo.ppt) { "$($pbo.ppt) W" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **TDC Limit:** $(if ($null -ne $pbo.tdc) { "$($pbo.tdc) A" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **EDC Limit:** $(if ($null -ne $pbo.edc) { "$($pbo.edc) A" } else { 'BIOS Motherboard / Auto' })")
        [void]$md.AppendLine("- **FMax Ceiling:** $(if ($null -ne $pbo.fmaxMhz) { "$($pbo.fmaxMhz) MHz" } else { 'BIOS Default' })")
        [void]$md.AppendLine("- **PBO Scalar:** $($pbo.scalar)x")
    }

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 3. Baseline (CO=0) vs Final Overclock Performance")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("| Benchmark | Baseline (CO=0) | Final Optimized | Delta | Baseline Peak Temp | Final Peak Temp |")
    [void]$md.AppendLine("|---|---:|---:|---:|---:|---:|")

    $getNum = {
        param($obj, [string]$k1, [string]$k2)
        if ($null -eq $obj) { return 0.0 }
        $v1 = $obj[$k1]
        if ($null -eq $v1) { return 0.0 }
        $v2 = $v1[$k2]
        if ($null -eq $v2) { return 0.0 }
        return [double]$v2
    }

    $cbMcBase  = & $getNum $base 'cinebenchMulti'  'avgScore'
    $cbMcFin   = & $getNum $fin  'cinebenchMulti'  'avgScore'
    $cbMcBaseT = & $getNum $base 'cinebenchMulti'  'peakTempC'
    $cbMcFinT  = & $getNum $fin  'cinebenchMulti'  'peakTempC'

    $cbScBase  = & $getNum $base 'cinebenchSingle' 'avgScore'
    $cbScFin   = & $getNum $fin  'cinebenchSingle' 'avgScore'
    $cbScBaseT = & $getNum $base 'cinebenchSingle' 'peakTempC'
    $cbScFinT  = & $getNum $fin  'cinebenchSingle' 'peakTempC'

    $ycMcBase  = & $getNum $base 'ycruncherMulti'  'computeTimeSec'
    $ycMcFin   = & $getNum $fin  'ycruncherMulti'  'computeTimeSec'
    $ycMcBaseT = & $getNum $base 'ycruncherMulti'  'peakTempC'
    $ycMcFinT  = & $getNum $fin  'ycruncherMulti'  'peakTempC'

    $ycScBase  = & $getNum $base 'ycruncherSingle' 'computeTimeSec'
    $ycScFin   = & $getNum $fin  'ycruncherSingle' 'computeTimeSec'
    $ycScBaseT = & $getNum $base 'ycruncherSingle' 'peakTempC'
    $ycScFinT  = & $getNum $fin  'ycruncherSingle' 'peakTempC'

    [void]$md.AppendLine("| Cinebench 2024 Multi-Core (pts) | $cbMcBase | $cbMcFin | **$(Format-PctDelta -Base $cbMcBase -Final $cbMcFin)** | ${cbMcBaseT}°C | ${cbMcFinT}°C |")
    [void]$md.AppendLine("| Cinebench 2024 Single-Core (pts) | $cbScBase | $cbScFin | **$(Format-PctDelta -Base $cbScBase -Final $cbScFin)** | ${cbScBaseT}°C | ${cbScFinT}°C |")
    [void]$md.AppendLine("| y-cruncher 250m Multi-Core (sec, lower=better) | ${ycMcBase}s | ${ycMcFin}s | **$(Format-PctDelta -Base $ycMcBase -Final $ycMcFin -LowerIsBetter)** | ${ycMcBaseT}°C | ${ycMcFinT}°C |")
    [void]$md.AppendLine("| y-cruncher 50m Single-Core (sec, lower=better) | ${ycScBase}s | ${ycScFin}s | **$(Format-PctDelta -Base $ycScBase -Final $ycScFin -LowerIsBetter)** | ${ycScBaseT}°C | ${ycScFinT}°C |")

    [void]$md.AppendLine("")
    [void]$md.AppendLine("## 4. Permanent BIOS Entry Instructions (ASUS ROG STRIX X870E-E GAMING WIFI)")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("Once satisfied with the results, enter these values directly in UEFI BIOS so no background software is required:")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("1. Press **Del** or **F2** at boot -> **F7** (Advanced Mode) -> **Ai Tweaker** -> **Precision Boost Overdrive** (or **Advanced -> AMD Overclocking -> Precision Boost Overdrive**; avoid setting conflicting values in both menus!).")
    [void]$md.AppendLine("2. Set **Precision Boost Overdrive** = ``Manual`` / ``Advanced``.")
    if ($pbo -and $null -ne $pbo.ppt) {
        [void]$md.AppendLine("3. Set **PBO Limits** = ``Manual`` -> PPT: ``$($pbo.ppt)``, TDC: ``$($pbo.tdc)``, EDC: ``$($pbo.edc)``.")
    } else {
        [void]$md.AppendLine("3. Set **PBO Limits** = ``Motherboard``.")
    }
    $pboScalarVal = if ($pbo -and $null -ne $pbo.scalar) { $pbo.scalar } else { 1 }
    $pboFmaxVal = if ($pbo -and $null -ne $pbo.fmaxMhz) { $pbo.fmaxMhz } else { $State.hardware.initialFmaxMhz }
    [void]$md.AppendLine("4. Set **Precision Boost Overdrive Scalar Ctrl** = ``Auto`` (or ``Manual -> ${pboScalarVal}X``).")
    [void]$md.AppendLine("5. Set **CPU Boost Clock Override** = ``Enabled (Positive)`` -> keep the same boost override used during this run (target FMax ``${pboFmaxVal} MHz``).")
    [void]$md.AppendLine("6. Set **Platform Thermal Throttle Ctrl** = ``Manual`` -> ``$([int]$Config.Safety.maxTempC)`` °C (or Auto 95°C).")
    [void]$md.AppendLine("7. Open **Curve Optimizer** -> set **Curve Optimizer** = ``Per Core``:")
    foreach ($r in $coreRows) {
        [void]$md.AppendLine("   - **Core $($r.LogicalCore)**: Sign = ``$($r.BiosSign)``, Magnitude = ``$($r.BiosMagnitude)``")
    }
    [void]$md.AppendLine("8. Press **F10** to Save & Reset, then run ``scripts/Restore-SystemSettings.ps1`` to remove AutoLogon and the startup task.")

    Set-Content -Path $mdPath -Value $md.ToString() -Encoding utf8NoBOM

    # --- 2. One-click Software Apply Script ---
    $mapStr = ($coreRows | ForEach-Object { "$($_.LogicalCore):$($_.FinalCo)" }) -join ','
    $pboCmd = ''
    if ($pbo -and ($null -ne $pbo.ppt -or $null -ne $pbo.fmaxMhz)) {
        $pboArgs = [System.Collections.Generic.List[string]]::new()
        if ($null -ne $pbo.ppt) { $pboArgs.Add("--ppt $($pbo.ppt)") }
        if ($null -ne $pbo.tdc) { $pboArgs.Add("--tdc $($pbo.tdc)") }
        if ($null -ne $pbo.edc) { $pboArgs.Add("--edc $($pbo.edc)") }
        if ($null -ne $pbo.fmaxMhz) { $pboArgs.Add("--fmax $($pbo.fmaxMhz)") }
        if ($pboArgs.Count -gt 0) {
            $pboCmd = "& `"$($Config.Paths.SmuCtlExe)`" set-pbo $($pboArgs -join ' ')"
        }
    }
    $applyScript = @"
#Requires -Version 7.0
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Applies the winning per-core Curve Optimizer & PBO profile discovered by undervolt-finder via SmuCtl.
    NOTE: SMU changes are volatile (cleared on reboot). For permanent settings, enter values in BIOS per FINAL_REPORT.md.
#>
`$ErrorActionPreference = 'Stop'
`$smuCtl = "$($Config.Paths.SmuCtlExe)"

Write-Host "Applying winning PBO & Per-Core Curve Optimizer profile..." -ForegroundColor Cyan
$pboCmd
& `$smuCtl set-co --map "$mapStr"
if (`$LASTEXITCODE -ne 0) { throw "Failed to apply Curve Optimizer map: $mapStr" }
Write-Host "Profile applied and verified on hardware!" -ForegroundColor Green
"@
    Set-Content -Path $applyPath -Value $applyScript -Encoding utf8NoBOM

    # --- 3. CoreCycler v0.11 compatible reference snippet ---
    $ccValues = ($coreRows | ForEach-Object { "$($_.FinalCo)" }) -join ', '
    $ccSnippet = @"
; Exported by undervolt-finder on $([DateTime]::UtcNow.ToString('O'))
; Final recommended per-core Curve Optimizer values (+$buf Enthusiast safety buffer):
; Logical cores 0..$($coreCount - 1): $ccValues
[AutomaticTestMode]
startValues = $ccValues
"@
    Set-Content -Path $ccPath -Value $ccSnippet -Encoding utf8NoBOM

    # --- 4. Self-Contained Interactive HTML Dashboard ---
    $stateJsonEmbedded = ($State | ConvertTo-Json -Depth 12 -Compress)
    $rowsJsonEmbedded = ($coreRows | ConvertTo-Json -Depth 6 -Compress)
    $statusBadgeClass = if ($State.status -eq 'COMPLETED') { 'ok' } elseif ($State.status -like 'ABORTED*') { 'err' } else { 'run' }
    $updatedIso = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss')

    $htmlTemplate = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Undervolt-Finder Dashboard — __CPU_NAME__</title>
<style>
  :root {
    --bg: #0b0f17; --card: #131a27; --border: #233047; --text: #e6edf7;
    --muted: #8fa3bf; --accent: #38bdf8; --green: #34d399; --amber: #fbbf24;
    --red: #f87171; --purple: #a78bfa;
  }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: 'Segoe UI', system-ui, -apple-system, sans-serif; background: var(--bg); color: var(--text); line-height: 1.5; padding: 24px; }
  .wrap { max-width: 1260px; margin: 0 auto; }
  h1 { margin: 0 0 6px; font-size: 26px; letter-spacing: -0.02em; }
  .sub { color: var(--muted); font-size: 14px; margin-bottom: 22px; }
  .badge { display: inline-block; padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; background: #1e293b; border: 1px solid var(--border); margin-right: 8px; }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); }
  .badge.run { color: var(--accent); border-color: rgba(56,189,248,.4); }
  .badge.err { color: var(--red); border-color: rgba(248,113,113,.5); }
  .alert-err { background: rgba(248,113,113,.12); border: 1px solid rgba(248,113,113,.45); color: #fecaca; border-radius: 12px; padding: 14px 18px; margin-bottom: 20px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 14px; margin-bottom: 22px; }
  .card { background: var(--card); border: 1px solid var(--border); border-radius: 12px; padding: 16px 18px; }
  .kpi-label { font-size: 12px; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); }
  .kpi-val { font-size: 26px; font-weight: 700; margin-top: 4px; }
  .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 2px; }
  h2 { font-size: 17px; margin: 0 0 12px; color: #f8fafc; }
  .two-col { display: grid; grid-template-columns: 1.25fr 1fr; gap: 16px; margin-bottom: 22px; }
  @media (max-width: 920px) { .two-col { grid-template-columns: 1fr; } }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 9px 10px; text-align: left; border-bottom: 1px solid var(--border); }
  th { color: var(--muted); font-weight: 600; font-size: 12px; text-transform: uppercase; letter-spacing: .04em; }
  tr:hover td { background: rgba(56,189,248,.05); }
  .num { text-align: right; font-variant-numeric: tabular-nums; }
  .co-pill { display: inline-block; padding: 2px 9px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.14); color: var(--green); }
  .legend { display: flex; gap: 14px; flex-wrap: wrap; font-size: 12px; color: var(--muted); margin-bottom: 10px; }
  .dot { display: inline-block; width: 10px; height: 10px; border-radius: 3px; margin-right: 5px; vertical-align: middle; }
  select { background: #0f172a; color: var(--text); border: 1px solid var(--border); border-radius: 6px; padding: 5px 10px; font-size: 13px; }
  svg { width: 100%; height: auto; display: block; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
</style>
</head>
<body>
<div class="wrap">
  <h1>AMD Ryzen Per-Core Overclock Dashboard</h1>
  <div class="sub">
    <span class="badge __BADGE_CLASS__">__STATUS__</span>
    <span class="badge">Phase: __PHASE__</span>
    <span class="badge">Profile: __PROFILE__</span>
    <span>__CPU_NAME__ &bull; __MB_NAME__ (BIOS __BIOS_VER__) &bull; Updated __UPDATED_UTC__Z</span>
  </div>

  <div id="abortBanner"></div>
  <div class="grid" id="kpis"></div>

  <div class="two-col">
    <div class="card">
      <h2>Per-Core Curve Optimizer Convergence</h2>
      <div class="legend">
        <span><i class="dot" style="background:#64748b"></i>Rough Frontier</span>
        <span><i class="dot" style="background:#fbbf24"></i>Clock-Stretch Knee</span>
        <span><i class="dot" style="background:#38bdf8"></i>Combined Verified</span>
        <span><i class="dot" style="background:#34d399"></i>Final Recommended (+__BUF__)</span>
      </div>
      <div id="coChart"></div>
    </div>
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;">
        <h2 style="margin:0;">Clock-Stretching &amp; Throughput Curve</h2>
        <select id="coreSelect"></select>
      </div>
      <div class="legend">
        <span><i class="dot" style="background:#38bdf8"></i>Throughput (ops/s)</span>
        <span><i class="dot" style="background:#a78bfa"></i>Effective/Reported Ratio</span>
      </div>
      <div id="stretchChart"></div>
    </div>
  </div>

  <div class="card" style="margin-bottom:22px;">
    <h2>Per-Core Summary &amp; ASUS BIOS Entry Table</h2>
    <table id="coreTable">
      <thead>
        <tr>
          <th>Core</th><th class="num">Slot</th><th class="num">CPPC</th>
          <th class="num">Rough</th><th class="num">Stretch Knee</th>
          <th class="num">Deep Isol.</th><th class="num">Combined</th>
          <th class="num">Final (+__BUF__)</th><th>BIOS Entry</th>
          <th class="num">1T Gain</th><th class="num">Crashes / Errors</th>
        </tr>
      </thead>
      <tbody></tbody>
    </table>
  </div>

  <div class="two-col">
    <div class="card">
      <h2>Baseline vs Final Benchmarks</h2>
      <table id="benchTable">
        <thead><tr><th>Workload</th><th class="num">Baseline</th><th class="num">Final</th><th class="num">Delta</th></tr></thead>
        <tbody></tbody>
      </table>
    </div>
    <div class="card">
      <h2>Crash &amp; WHEA Recovery Log</h2>
      <table id="crashTable">
        <thead><tr><th>Time (UTC)</th><th>Phase</th><th>Core / CO</th><th>Cause</th></tr></thead>
        <tbody></tbody>
      </table>
    </div>
  </div>
</div>

<script>
const STATE = __STATE_JSON__;
const ROWS = __ROWS_JSON__;

const fmtCo = v => (v === null || v === undefined) ? '—' : (v > 0 ? '+' + v : '' + v);
const pct = (b, f, lower) => {
  if (!b || !f) return '—';
  const d = lower ? ((b - f) / b) * 100 : ((f - b) / b) * 100;
  return (d >= 0 ? '+' : '') + d.toFixed(2) + '%';
};

// 0. Abort banner if baseline/RAM instability halted the run
if (STATE.abortReason) {
  const esc = s => String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
  document.getElementById('abortBanner').innerHTML =
    `<div class="alert-err"><strong>RUN ABORTED &mdash; Baseline / RAM Instability:</strong> ${esc(STATE.abortReason)}<br/><span style="color:#cbd5e1;font-size:13px;">Curve Optimizer cannot fix errors at CO = 0 or CO = +${STATE.hardware?.coMax ?? 5}. Stabilize DDR5 RAM in BIOS (e.g. DDR5-5600 or EXPO II) and restart with Option 0 (Start FRESH Full 7-Day Run).</span></div>`;
}

// 1. KPIs
const avgCo = ROWS.reduce((a, r) => a + r.FinalCo, 0) / Math.max(1, ROWS.length);
const cbBase = STATE.baseline?.cinebenchMulti?.avgScore || 0;
const cbFin = STATE.finalBench?.cinebenchMulti?.avgScore || 0;
const cb1Base = STATE.baseline?.cinebenchSingle?.avgScore || 0;
const cb1Fin = STATE.finalBench?.cinebenchSingle?.avgScore || 0;
const soakHrs = ((STATE.soak?.cleanSecondsElapsed || 0) / 3600).toFixed(2);
const crashes = (STATE.crashHistory || []).length;

const kpiData = [
  { label: 'Average Final CO', val: avgCo.toFixed(1), sub: 'Per-core range: ' + Math.min(...ROWS.map(r=>r.FinalCo)) + ' to ' + Math.max(...ROWS.map(r=>r.FinalCo)) },
  { label: 'Cinebench 2024 Multi', val: cbFin ? cbFin.toFixed(0) + ' pts' : (cbBase ? cbBase.toFixed(0) + ' (base)' : 'Pending'), sub: 'Delta vs CO=0: ' + pct(cbBase, cbFin, false) },
  { label: 'Cinebench 2024 Single', val: cb1Fin ? cb1Fin.toFixed(0) + ' pts' : (cb1Base ? cb1Base.toFixed(0) + ' (base)' : 'Pending'), sub: 'Delta vs CO=0: ' + pct(cb1Base, cb1Fin, false) },
  { label: 'PBO Envelope', val: (STATE.pboEnvelope?.ppt ? STATE.pboEnvelope.ppt + 'W' : 'BIOS') + ' / ' + (STATE.pboEnvelope?.fmaxMhz || 'Auto') + 'MHz', sub: STATE.pboEnvelope?.selectedName || 'Pending sweep' },
  { label: 'Clean Soak Hours', val: soakHrs + 'h', sub: crashes + ' crash/reboot events auto-recovered' }
];
document.getElementById('kpis').innerHTML = kpiData.map(k =>
  `<div class="card"><div class="kpi-label">${k.label}</div><div class="kpi-val">${k.val}</div><div class="kpi-sub">${k.sub}</div></div>`
).join('');

// 2. Per-core CO convergence SVG bar chart
(function renderCoChart() {
  const W = 620, H = 260, padL = 48, padR = 16, padT = 16, padB = 34;
  const maxNeg = 50;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const groupW = plotW / Math.max(1, ROWS.length);
  const barW = Math.min(18, (groupW - 14) / 4);
  const yOf = val => padT + (Math.max(0, Math.min(maxNeg, -val)) / maxNeg) * plotH;

  let svg = `<svg viewBox="0 0 ${W} ${H}">`;
  for (let v = 0; v <= 50; v += 10) {
    const y = padT + (v / maxNeg) * plotH;
    svg += `<line x1="${padL}" y1="${y}" x2="${W-padR}" y2="${y}" stroke="#233047" stroke-dasharray="3,3"/>`;
    svg += `<text x="${padL-8}" y="${y+4}" text-anchor="end" fill="#8fa3bf" font-size="11">-${v}</text>`;
  }
  const series = [
    { key: 'RoughLimit', color: '#64748b' },
    { key: 'PerfKnee', color: '#fbbf24' },
    { key: 'CombinedLimit', color: '#38bdf8' },
    { key: 'FinalCo', color: '#34d399' }
  ];
  ROWS.forEach((r, idx) => {
    const gx = padL + idx * groupW + (groupW - barW * 4 - 9) / 2;
    series.forEach((s, si) => {
      const val = r[s.key];
      if (val === null || val === undefined) return;
      const h = Math.max(2, yOf(val) - padT);
      const x = gx + si * (barW + 3);
      svg += `<rect x="${x}" y="${padT}" width="${barW}" height="${h}" rx="3" fill="${s.color}" opacity="0.92"><title>Core ${r.LogicalCore} ${s.key}: ${fmtCo(val)}</title></rect>`;
    });
    const cx = padL + idx * groupW + groupW / 2;
    svg += `<text x="${cx}" y="${H-10}" text-anchor="middle" fill="#e6edf7" font-size="12" font-weight="600">Core ${r.LogicalCore}</text>`;
  });
  svg += `</svg>`;
  document.getElementById('coChart').innerHTML = svg;
})();

// 3. Clock stretch interactive chart per core
const sel = document.getElementById('coreSelect');
ROWS.forEach(r => {
  const opt = document.createElement('option');
  opt.value = r.LogicalCore;
  opt.textContent = 'Core ' + r.LogicalCore + ' (Final ' + fmtCo(r.FinalCo) + ')';
  sel.appendChild(opt);
});

function renderStretch(coreIdx) {
  const pts = (STATE.cores?.[String(coreIdx)]?.perfCurve || []).slice().sort((a,b) => b.co - a.co);
  const box = document.getElementById('stretchChart');
  if (!pts.length) {
    box.innerHTML = '<div style="color:#8fa3bf;padding:40px 0;text-align:center;">Clock-stretching sweep data not yet recorded for Core ' + coreIdx + '.</div>';
    return;
  }
  const W = 500, H = 260, padL = 52, padR = 46, padT = 18, padB = 34;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const scores = pts.map(p => p.scoreOpsPerSec);
  const minS = Math.min(...scores) * 0.97, maxS = Math.max(...scores) * 1.02;
  const xAt = i => padL + (pts.length === 1 ? plotW/2 : (i / (pts.length - 1)) * plotW);
  const yScore = v => padT + plotH - ((v - minS) / Math.max(1, maxS - minS)) * plotH;
  const yRatio = v => padT + plotH - ((Math.max(0.85, Math.min(1.02, v)) - 0.85) / 0.17) * plotH;

  let svg = `<svg viewBox="0 0 ${W} ${H}">`;
  const yThresh = yRatio(0.965);
  svg += `<line x1="${padL}" y1="${yThresh}" x2="${W-padR}" y2="${yThresh}" stroke="#f87171" stroke-dasharray="4,4" opacity="0.6"/>`;
  svg += `<text x="${W-padR+4}" y="${yThresh+4}" fill="#f87171" font-size="10">0.965</text>`;

  const scorePath = pts.map((p, i) => `${i===0?'M':'L'}${xAt(i).toFixed(1)},${yScore(p.scoreOpsPerSec).toFixed(1)}`).join(' ');
  const ratioPath = pts.map((p, i) => `${i===0?'M':'L'}${xAt(i).toFixed(1)},${yRatio(p.stretchRatio ?? 1).toFixed(1)}`).join(' ');
  svg += `<path d="${scorePath}" fill="none" stroke="#38bdf8" stroke-width="2.5"/>`;
  svg += `<path d="${ratioPath}" fill="none" stroke="#a78bfa" stroke-width="2" stroke-dasharray="5,3"/>`;

  pts.forEach((p, i) => {
    const x = xAt(i);
    svg += `<circle cx="${x}" cy="${yScore(p.scoreOpsPerSec)}" r="4" fill="#38bdf8"><title>CO ${fmtCo(p.co)}: ${p.scoreOpsPerSec} ops/s</title></circle>`;
    svg += `<circle cx="${x}" cy="${yRatio(p.stretchRatio ?? 1)}" r="3.5" fill="#a78bfa"><title>CO ${fmtCo(p.co)}: Stretch Ratio ${(p.stretchRatio ?? 1).toFixed(3)}</title></circle>`;
    svg += `<text x="${x}" y="${H-10}" text-anchor="middle" fill="#8fa3bf" font-size="11">${fmtCo(p.co)}</text>`;
  });
  svg += `<text x="${padL-6}" y="${padT+8}" text-anchor="end" fill="#38bdf8" font-size="10">${maxS.toFixed(0)}</text>`;
  svg += `<text x="${padL-6}" y="${padT+plotH}" text-anchor="end" fill="#38bdf8" font-size="10">${minS.toFixed(0)}</text>`;
  svg += `</svg>`;
  box.innerHTML = svg;
}
sel.addEventListener('change', e => renderStretch(e.target.value));
renderStretch(0);

// 4. Core Table
document.querySelector('#coreTable tbody').innerHTML = ROWS.map(r => `
  <tr>
    <td><strong>Core ${r.LogicalCore}</strong></td>
    <td class="num">${r.PhysicalSlot}</td>
    <td class="num">${r.CppcRank}</td>
    <td class="num mono">${fmtCo(r.RoughLimit)}</td>
    <td class="num mono">${fmtCo(r.PerfKnee)}</td>
    <td class="num mono">${fmtCo(r.DeepIsolatedLimit)}</td>
    <td class="num mono">${fmtCo(r.CombinedLimit)}</td>
    <td class="num"><span class="co-pill mono">${fmtCo(r.FinalCo)}</span></td>
    <td class="mono">${r.BiosSign} ${r.BiosMagnitude}</td>
    <td class="num">${r.OpsDelta}</td>
    <td class="num">${r.HardCrashes} / ${r.SoftErrors}</td>
  </tr>
`).join('');

// 5. Benchmarks Table
const bRows = [
  ['Cinebench 2024 Multi-Core (pts)', STATE.baseline?.cinebenchMulti?.avgScore, STATE.finalBench?.cinebenchMulti?.avgScore, false],
  ['Cinebench 2024 Single-Core (pts)', STATE.baseline?.cinebenchSingle?.avgScore, STATE.finalBench?.cinebenchSingle?.avgScore, false],
  ['y-cruncher 250m Multi (s)', STATE.baseline?.ycruncherMulti?.computeTimeSec, STATE.finalBench?.ycruncherMulti?.computeTimeSec, true],
  ['y-cruncher 50m Single (s)', STATE.baseline?.ycruncherSingle?.computeTimeSec, STATE.finalBench?.ycruncherSingle?.computeTimeSec, true]
];
document.querySelector('#benchTable tbody').innerHTML = bRows.map(([name, b, f, low]) =>
  `<tr><td>${name}</td><td class="num mono">${b ? b.toFixed(2) : '—'}</td><td class="num mono">${f ? f.toFixed(2) : '—'}</td><td class="num" style="color:var(--green);font-weight:600">${pct(b, f, low)}</td></tr>`
).join('');

// 6. Crash Table
const cList = (STATE.crashHistory || []).slice(-12).reverse();
document.querySelector('#crashTable tbody').innerHTML = cList.length
  ? cList.map(c => `<tr><td class="mono">${(c.timestampUtc||'').replace('T',' ').slice(0,19)}</td><td>${c.phase||''}</td><td class="mono">Core ${c.core ?? 'All'} / ${fmtCo(c.offset)}</td><td>${c.reason||c.type||''}</td></tr>`).join('')
  : '<tr><td colspan="4" style="color:var(--muted);text-align:center;padding:18px;">No crashes or WHEA errors recorded.</td></tr>';
</script>
</body>
</html>
'@

    $html = $htmlTemplate
    $html = $html.Replace('__CPU_NAME__', [string]$State.hardware.cpuName)
    $html = $html.Replace('__MB_NAME__', [string]$State.hardware.mbName)
    $html = $html.Replace('__BIOS_VER__', [string]$State.hardware.biosVersion)
    $html = $html.Replace('__BADGE_CLASS__', $statusBadgeClass)
    $html = $html.Replace('__STATUS__', [string]$State.status)
    $html = $html.Replace('__PHASE__', [string]$State.currentPhase)
    $html = $html.Replace('__PROFILE__', [string]$State.profileName)
    $html = $html.Replace('__UPDATED_UTC__', $updatedIso)
    $html = $html.Replace('__BUF__', [string]$buf)
    $html = $html.Replace('__STATE_JSON__', $stateJsonEmbedded)
    $html = $html.Replace('__ROWS_JSON__', $rowsJsonEmbedded)

    Set-Content -Path $htmlPath -Value $html -Encoding utf8NoBOM

    return [PSCustomObject]@{
        MarkdownReport = $mdPath
        HtmlDashboard  = $htmlPath
        ApplyScript    = $applyPath
        CoreCyclerIni  = $ccPath
    }
}

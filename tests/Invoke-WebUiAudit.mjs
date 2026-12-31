#!/usr/bin/env node
/**
 * Shift-Left Headless Browser UI & Mobile Layout Regression Audit for Undervolty.
 *
 * Zero external dependencies — uses Node 24 built-in WebSocket + fetch + system Edge/Chrome via CDP.
 * Renders the real SPA HTML extracted from scripts/Start-WebDashboard.ps1 (and optional static report
 * from ReportGenerator.ps1) across mobile (360, 390, 412) and desktop (1280) viewports and asserts:
 *   1. Zero horizontal page overflow (scrollWidth <= innerWidth)
 *   2. Zero visible elements clipped past viewport edge (outside intentional .table-scroll / logs)
 *   3. Zero 1-char vertical text crushes anywhere on the page
 *   4. Zero cramped multi-line pill/badge wrapping (including table CCD & Tune History Rank badges)
 *   5. Zero cramped table headers or runaway vertical table cells
 *   6. Zero layout shift (bounding-box delta <= 1.5px) across live polling / Pull / failure transitions
 *   7. Single transient fetch failure never flashes amber/yellow warning; Pause button stays on 1 row
 *   8. Authentic Undervolty SVG logo present (not legacy "AM5" square) & unambiguous Pause Run UX
 *   9. Zero uncaught JS exceptions or console errors
 *
 * Usage:
 *   node tests/Invoke-WebUiAudit.mjs
 *   node tests/Invoke-WebUiAudit.mjs --screenshots <dir>
 *   node tests/Invoke-WebUiAudit.mjs --static-report <path-to-dashboard.html>
 */

import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const repoRoot = path.resolve(__dirname, '..');

function parseArgs(argv) {
  const out = { screenshotsDir: '', staticReportPath: '', ssrBiosPath: '', verbose: false, requireBrowser: false };
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--screenshots' && argv[i + 1]) { out.screenshotsDir = path.resolve(argv[++i]); }
    else if (a === '--static-report' && argv[i + 1]) { out.staticReportPath = path.resolve(argv[++i]); }
    else if (a === '--ssr-bios' && argv[i + 1]) { out.ssrBiosPath = path.resolve(argv[++i]); }
    else if (a === '--require-browser') { out.requireBrowser = true; }
    else if (a === '--verbose' || a === '-v') { out.verbose = true; }
  }
  return out;
}

function findBrowserExecutable() {
  const candidates = [
    process.env.UNDERVOLTY_AUDIT_BROWSER,
    'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
    'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
    'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
    'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
  ].filter(Boolean);
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  for (const bin of ['msedge.exe', 'chrome.exe', 'msedge', 'google-chrome', 'chromium']) {
    try {
      const r = spawnSync(process.platform === 'win32' ? 'where' : 'which', [bin], { encoding: 'utf8', timeout: 3000 });
      if (r.status === 0 && r.stdout) {
        const hit = r.stdout.split(/\r?\n/).map((s) => s.trim()).find((s) => s && fs.existsSync(s));
        if (hit) return hit;
      }
    } catch {}
  }
  return null;
}

function extractSpaHtml() {
  const psPath = path.join(repoRoot, 'scripts', 'Start-WebDashboard.ps1');
  const src = fs.readFileSync(psPath, 'utf8');
  const m = src.match(/\$script:SpaHtml\s*=\s*@'\r?\n([\s\S]*?)\r?\n'@/);
  if (!m) throw new Error('Could not locate $script:SpaHtml here-string in scripts/Start-WebDashboard.ps1');
  return m[1];
}

function make16CoreX3dCores(completed) {
  const cores = [];
  for (let i = 0; i < 16; i++) {
    const isCcd0 = i < 8;
    const rough = isCcd0 ? -40 : -31;
    const knee = rough;
    const deep = isCcd0 ? -38 : -28;
    const comb = isCcd0 ? -38 : -27;
    const fin = completed ? (comb + 2) : (i === 0 ? null : comb + 2);
    cores.push({
      logicalCore: i,
      ccd: isCcd0 ? 0 : 1,
      ccdLabel: isCcd0 ? 'CCD 0 (V-Cache)' : 'CCD 1 (Freq)',
      physicalSlot: i % 8,
      cppcPerfRank: isCcd0 ? (166 + ((i * 11) % 36)) : (210 + ((i * 7) % 30)),
      roughLimit: rough,
      roughCandidate: rough,
      perfKnee: knee,
      deepIsolatedLimit: deep,
      deepCandidate: deep,
      combinedLimit: i === 0 && !completed ? null : comb,
      combinedCandidate: i === 0 && !completed ? -40 : comb,
      discoveredFinalCo: fin,
      userAdjustCo: 0,
      finalCo: fin,
      biosSign: fin === null ? 'Unverified' : (fin <= 0 ? 'Negative' : 'Positive'),
      biosMagnitude: fin === null ? null : Math.abs(fin),
      hardCrashes: i === 0 ? 1 : 0,
      softErrors: i === 3 ? 2 : 0,
    });
  }
  return cores;
}

function makeFixtureStatus(mode) {
  const nowIso = new Date().toISOString();
  const startedIso = new Date(Date.now() - (9 * 3600 + 3 * 60) * 1000).toISOString();
  const isRunning = mode === 'RUNNING';
  const isCompleted = mode === 'COMPLETED';
  const isPaused = mode === 'PAUSED';
  const isIdle = mode === 'IDLE';
  const isExtreme = mode === 'EXTREME_STRESS';

  const cores = isIdle ? [] : make16CoreX3dCores(isCompleted);
  const coMap16NoSpaces = cores.length
    ? cores.map((c, idx) => `${idx}:${c.finalCo ?? -34}`).join(',')
    : '0:-38,1:-38,2:-38,3:-38,4:-38,5:-38,6:-38,7:-38,8:-29,9:-27,10:-25,11:-29,12:-28,13:-26,14:-27,15:-25';
  const coMap24NoSpaces = Array.from({ length: 24 }, (_, idx) => `${idx}:${idx < 12 ? -38 : -24}`).join(',');

  const runHistory = [
    {
      completedUtc: '2026-12-22T23:33:52Z',
      cpuName: 'AMD Ryzen 9 9950X3D 16-Core Processor',
      profileName: 'Overnight',
      upgradedFromProfile: 'Standard',
      soakHours: 3.0,
      avgFinalCo: -26.5,
      coMap: isExtreme ? coMap24NoSpaces : coMap16NoSpaces,
      siliconTier: 'eCLK Overclock (104.0 MHz)',
      siliconTopPercent: 3,
      allCoreOpsPerSec: 35932,
      yc250mSec: 6.35,
      hardCrashes: 5,
      softErrors: 9,
    },
    {
      completedUtc: '2026-12-20T15:19:45Z',
      cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
      profileName: 'Standard',
      upgradedFromProfile: 'Express',
      soakHours: 0.5,
      avgFinalCo: -33.2,
      coMap: '0:-33,1:-38,2:-35,3:-38,4:-37,5:-35',
      siliconTier: 'Gold Silicon',
      siliconTopPercent: 12,
      allCoreOpsPerSec: 18420,
      yc250mSec: 11.42,
      hardCrashes: 1,
      softErrors: 2,
    },
  ];

  const advisor = {
    vendor: 'ASUS',
    mbName: 'ROG STRIX X870E-E GAMING WIFI',
    cpuName: 'AMD Ryzen 9 9950X3D 16-Core Processor',
    isX3d: true,
    isDualCcdX3d: true,
    ccds: 2,
    isZen5: true,
    hasAsyncEclk: true,
    isEclkActive: false,
    biosEntryKey: 'Del or F2',
    biosAdvancedHint: 'Press F7 for Advanced Mode',
    biosSaveKey: 'F10',
    unlocks: [
      { id: 'x3d_dual_ccd_parking', title: 'Dual-CCD 3D V-Cache Parking', badgeText: 'Set CPPC Driver', status: 'Warning', isActionable: true, shortSummary: 'Set BIOS CPPC = Driver for 3D V-Cache games.' },
      { id: 'async_eclk', title: 'Async eCLK / BCLK2', badgeText: 'Free Boost', status: 'Opportunity', isActionable: true, shortSummary: 'Board supports safe +2-5% external clock boost.' },
      { id: 'zen5_curve_shaper', title: 'Zen 5 Curve Shaper', badgeText: 'Zen 5 Bonus', status: 'Opportunity', isActionable: true, shortSummary: 'Zen 5 bonus for extra voltage headroom.' },
      { id: 'ddr5_uclk_fclk', title: 'DDR5 1:1 UCLK & FCLK', badgeText: 'Active (6000)', status: 'Active', isActionable: false, shortSummary: 'Memory running fast in 1:1 sweet spot.' },
    ],
    biosChecklist: [
      { stepNumber: 1, id: 'ram_expo', title: 'Enable EXPO / RAM Speed', plainTitle: 'Memory Speed', plainStatusText: 'Full speed active', needsBiosChange: false, breadcrumbPills: ['Ai Tweaker', 'Ai Overclock Tuner'], targetValuePill: 'EXPO Active • 6000 MT/s', whyShort: 'Memory speed is in the AM5 1:1 sweet spot.', liveVerifyStatus: 'Verified', liveVerifyText: 'Ready' },
      { stepNumber: 2, id: 'pbo_boost', title: 'Enable PBO & Boost', plainTitle: 'AMD Boost', plainStatusText: 'Turn on in BIOS for extra boost', needsBiosChange: true, breadcrumbPills: ['Ai Tweaker', 'Precision Boost Overdrive'], targetValuePill: 'Enabled • +200 MHz', whyShort: 'Lets your CPU boost higher before undervolting.', liveVerifyStatus: 'ActionNeeded', liveVerifyText: 'Enable in BIOS' },
      { stepNumber: 3, id: 'reset_co', title: 'Reset Curve Optimizer to 0', plainTitle: 'Starting Curve', plainStatusText: 'Clean (at stock 0)', needsBiosChange: false, breadcrumbPills: ['Ai Tweaker', 'Precision Boost Overdrive', 'Curve Optimizer'], targetValuePill: 'Disabled / 0', whyShort: 'Starts from zero so each core tests cleanly.', liveVerifyStatus: 'Verified', liveVerifyText: 'Ready (CO = 0)' },
      { stepNumber: 4, id: 'cppc_driver', title: '3D V-Cache Game Parking', plainTitle: '3D V-Cache Gaming', plainStatusText: 'Set to Driver in BIOS', needsBiosChange: true, breadcrumbPills: ['Advanced', 'AMD CBS', 'SMU', 'CPPC Preferred Cores'], targetValuePill: 'Driver', whyShort: 'Keeps games running on your fast V-Cache cores.', liveVerifyStatus: 'ActionNeeded', liveVerifyText: 'Set in BIOS' },
    ],
  };

  const siliconIntelligence = {
    hasHistory: true,
    knotCount: 2,
    runCount: 2,
    sourceBclks: [100.0, 104.0],
    liveBclkMhz: 100.0,
    targetBclkMhz: 100.0,
    confidence: 'High',
    uncertaintyCo: 2,
    effectiveCoMax: 5,
    sweetSpotZeroWeakestBclk: 103.5,
    sweetSpotZeroMeanBclk: 104.2,
    ceilingLimitBclk: 105.8,
    strongestCores: [0, 1],
    bottleneckCores: [10, 15],
    predictedAvgFinalCo: -31.2,
    predictedPeakFmaxMhz: 5750,
    exceedsCeilingCores: 0,
    predictedCores: Array.from({ length: 16 }, (_, i) => ({
      logicalCore: i,
      predRough: i < 8 ? -40 : -31,
      predDeep: i < 8 ? -38 : -28,
      predComb: i < 8 ? -38 : -27,
      predFinal: i < 8 ? -36 : -25,
      unclampedFinal: i < 8 ? -36 : -25,
      relDelta: i < 8 ? -4.2 : 3.8,
    })),
  };

  return {
    ok: true,
    hasState: !isIdle,
    status: isExtreme ? 'ABORTED_BASELINE_UNSTABLE' : mode,
    currentPhase: isRunning ? 'Phase5_CombinedValidation' : (isCompleted ? 'Phase7_FinalBenchmarkAndReport' : (isPaused ? 'Phase5_CombinedValidation' : (isExtreme ? 'Phase0_Baseline' : 'Idle'))),
    profileName: isIdle ? '' : (isExtreme ? 'Overnight' : 'Express'),
    upgradedFromProfile: '',
    upgradableTargets: isCompleted ? ['Standard', 'Overnight', 'FullWeek'] : [],
    completedSourceProfile: isCompleted ? 'Express' : '',
    liveCpuName: 'AMD Ryzen 9 9950X3D 16-Core Processor',
    livePhysicalCores: 16,
    liveLogicalThreads: 32,
    liveMbName: isExtreme ? 'ROG CROSSHAIR X870E EXTREME APEX GAMING WIFI 7' : 'ROG STRIX X870E-E GAMING WIFI',
    liveBiosVersion: isExtreme ? '2604-BETA-AGESA1203A' : '2604',
    cpuMismatchWithSavedState: isExtreme,
    cpuMismatchReason: isExtreme ? 'Installed CPU differs from saved state' : '',
    startedUtc: startedIso,
    attemptStartedUtc: startedIso,
    updatedUtc: nowIso,
    abortReason: isExtreme ? 'Baseline CO=0 failed prime95 AVX-512 small FFTs at 104.50 MHz eCLK — verify RAM EXPO and SoC voltage before undervolting.' : '',
    abortCategory: isExtreme ? 'ECLK_FREQUENCY_CEILING' : '',
    pauseReason: '',
    safetyBufferCo: 2,
    userSafetyAddCo: 0,
    lanBound: true,
    lanUrl: 'http://192.168.1.66:8484',
    activeProcessRunning: isRunning,
    activePids: isRunning ? [12345] : [],
    activeRunStage: isRunning ? 'Phase 5: Stage 4/5 Rotation Core 0/15' : '',
    activeRunSessionId: 1,
    activeRunPrincipal: 'Administrator',
    activeRunUpdatedUtc: nowIso,
    staticReportAvailable: !isIdle,
    finalReportAvailable: isCompleted,
    applyScriptAvailable: isCompleted,
    bootAutoApplyEnabled: isCompleted,
    bootAutoApplyStatus: isExtreme
      ? { isActive: false, installed: true, effectiveState: 'POST_CRASH_HOLD', severity: 'err', statusLabel: 'POST-CRASH HOLD', detail: 'Holding safely at stock CO=0 after crash.' }
      : { isActive: isCompleted, installed: isCompleted, severity: isCompleted ? 'ok' : 'muted', statusLabel: isCompleted ? 'ACTIVE ON EVERY BOOT' : 'Not Installed', detail: isCompleted ? 'Armed with 3-minute anti-bootloop guard.' : '' },
    bootAutoApplyMeta: null,
    postCrashAlert: isExtreme
      ? { active: true, acknowledged: false, attributedCore: 11, recommendedSafetyAddCo: 4, reason: 'WHEA-Logger Event 18 APIC ID 22 triggered spontaneous reboot during boot verification.' }
      : null,
    runHistory,
    telemetryConsent: { hasDecision: true, optedIn: true, decidedUtc: nowIso },
    siliconLottery: isCompleted ? {
      isEclkOverclock: true,
      bclkMhz: 104.0,
      tier: 'eCLK Overclock (104.0 MHz)',
      vfTier: 'Platinum Silicon',
      percentile: 97,
      topPercent: 3,
      yourAvgCo: -8.5,
      equiv100AvgCo: -35.2,
      cohortMeanCo: -23.5,
      liveSampleCount: 42,
      truePeakFmaxMhz: 5980,
      summary: 'Top 3% V/F efficiency among AM5 9950X3D chips.',
    } : null,
    siliconIntelligence,
    canSubmitTelemetry: isCompleted,
    publicStatsUrl: 'https://undervolty-api.undervolty.workers.dev/stats',
    ramAdvisory: { dimmCount: 2, totalGb: 64, perStickGb: 32, configuredMts: 6000, isDualRank: true, vendor: 'ASUS', ramLevel: 'OK', ramHeadline: '64 GB DDR5-6000 (1:1)', ramAdvice: 'Memory running cleanly in AM5 1:1 sweet spot.' },
    advisor,
    biosGuide: {
      vendor: 'ASUS',
      entryKey: 'Del or F2 -> F7 (Advanced Mode)',
      pboPath: 'Ai Tweaker -> Precision Boost Overdrive',
      curveOptimizerPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer',
      menuNote: 'Or use Advanced -> AMD Overclocking -> Precision Boost Overdrive; never set conflicting values in both menus!',
      saveKey: 'F10',
    },
    biosCheatSheetText: isCompleted ? 'C0:-36 C1:-36 C2:-36 C3:-36 C4:-36 C5:-36 C6:-36 C7:-36 C8:-25 C9:-25 C10:-25 C11:-25 C12:-25 C13:-25 C14:-25 C15:-25' : '',
    biosCheatSheetQrUrl: isCompleted ? 'https://undervolty-api.undervolty.workers.dev/bios' : '',
    biosCheatSheetQrSvg: isCompleted ? '<svg viewBox="0 0 21 21" width="112" height="112"><rect width="21" height="21" fill="#fff"/><rect x="2" y="2" width="5" height="5" fill="#000"/><rect x="14" y="2" width="5" height="5" fill="#000"/><rect x="2" y="14" width="5" height="5" fill="#000"/></svg>' : '',
    timestampUtc: nowIso,
    progress: {
      phaseIndex: isRunning ? 5 : (isCompleted ? 7 : (isPaused ? 5 : 0)),
      totalPhases: 8,
      percentComplete: isRunning ? 85.3 : (isCompleted ? 100 : (isPaused ? 64.2 : 0)),
      estimatedRemainingMin: isRunning ? 10 : (isCompleted ? 0 : null),
      etaText: isRunning ? '~10m' : (isCompleted ? 'Done' : (isPaused ? 'Paused' : 'Ready')),
      activeStageLabel: isRunning ? 'Phase 5: Stage 4/5 Rotation Core 0/15' : (isCompleted ? 'Run Complete — Verified Undervolt Ready' : (isPaused ? 'Paused by user request' : 'Ready to start')),
    },
    hardware: isIdle ? null : {
      cpuName: isExtreme ? 'AMD Ryzen 7 9800X3D 8-Core Processor' : 'AMD Ryzen 9 9950X3D 16-Core Processor',
      codeName: 'Granite Ridge',
      archGeneration: 'Zen5',
      isX3d: true,
      bclkMhz: isExtreme ? 104.5 : 100.0,
      truePeakFmaxMhz: isExtreme ? 5980 : 5750,
      ccds: isExtreme ? 1 : 2,
      physicalCores: isExtreme ? 8 : 16,
      logicalThreads: isExtreme ? 16 : 32,
      mbVendor: 'ASUSTeK COMPUTER INC.',
      mbName: isExtreme ? 'ROG CROSSHAIR X870E EXTREME APEX GAMING WIFI 7' : 'ROG STRIX X870E-E GAMING WIFI',
      biosVersion: isExtreme ? '2604-BETA-AGESA1203A' : '2604',
      agesaVersion: 'ComboAM5PI 1.2.0.3a',
      effectiveMaxTempC: 90,
      biosGuideVendor: 'ASUS',
      biosGuidePath: 'Ai Tweaker -> Precision Boost Overdrive',
    },
    cores,
    activeTest: isRunning ? { coreIndex: 0, candidateCo: -40, testName: 'Combined-Core0-Rotation' } : null,
    hardCrashes: isIdle ? 0 : 1,
    softErrors: isIdle ? 0 : 2,
    totalStabilityEvents: isIdle ? 0 : 3,
    pboEnvelope: isIdle ? null : { selectedName: 'BIOS_Current', ppt: null, tdc: null, edc: null },
    soak: isIdle ? null : { cleanSecondsElapsed: isCompleted ? 1800 : 0 },
    baseline: isIdle ? null : { allCoreBench: { totalScoreOpsPerSec: 34210 }, ycruncherMulti: { computeTimeSec: 6.52 } },
    finalBench: isCompleted ? { allCoreBench: { totalScoreOpsPerSec: 36180 }, ycruncherMulti: { computeTimeSec: 6.21 } } : null,
    crashHistory: isIdle ? [] : [{ timestampUtc: nowIso, type: 'HARD_CRASH', phase: 'Phase4_DeepIsolated', core: 0, offset: -42, reason: 'Simulated reboot recovery' }],
  };
}

function makeFixtureTelemetry() {
  const rows = [];
  for (let i = 0; i < 24; i++) {
    rows.push({
      TimestampUtc: new Date(Date.now() - (24 - i) * 2500).toISOString(),
      TctlC: (58.2 + Math.sin(i / 3) * 4.5).toFixed(1),
      EffectiveMhz: (5480 + Math.cos(i / 2) * 55).toFixed(0),
      ReportedMhz: (5540 + Math.cos(i / 2) * 35).toFixed(0),
    });
  }
  return { ok: true, count: rows.length, rows };
}

function makeFixtureEvents() {
  const nowIso = new Date().toISOString();
  return {
    ok: true,
    count: 3,
    events: [
      { timestampUtc: nowIso, level: 'INFO', phase: 'Phase5_CombinedValidation', message: 'Stage 4/5 Rotation Core 0/15 at CO=-40' },
      { timestampUtc: nowIso, level: 'SUCCESS', phase: 'Phase4_DeepIsolated', message: 'Core 15 deep isolated gauntlet passed at CO=-28' },
      { timestampUtc: nowIso, level: 'WARN', phase: 'Phase4_DeepIsolated', message: 'Core 0 backed off after transient error; promoted killer stage first' },
    ],
  };
}

function makeFixtureDoctor() {
  return {
    ok: true,
    elevated: true,
    score: 96,
    checks: [
      { status: 'PASS', name: 'PowerShell & OS', detail: 'PowerShell 7.5 on Windows 11 Pro (Build 26100)' },
      { status: 'PASS', name: 'PawnIO Driver', detail: 'PawnIO signed kernel driver is installed and running.' },
      { status: 'PASS', name: 'DDR5 Memory & IMC', detail: '64 GB Dual-Rank DDR5 (2x32 GB @ 6000 MT/s) — 1:1 Sweet Spot' },
      { status: 'WARN', name: '3D V-Cache Parking', detail: 'Verify BIOS CPPC Preferred Cores = Driver on dual-CCD X3D.', fix: 'Set Advanced -> AMD CBS -> SMU -> CPPC Preferred Cores = Driver.' },
    ],
  };
}

function makeFixtureGpuStatus() {
  return {
    ok: true,
    canMutate: true,
    capabilities: {
      ok: true,
      detected: true,
      gpuVendor: 'NVIDIA',
      gpuName: 'NVIDIA GeForce RTX 5080',
      pciDeviceId: '0x2C0210DE',
      pciVendorDevice: '10DE:2C02',
      driverVersion: '616.56',
      nvmlClockOffsetV1Supported: true,
      vfUndervoltSupported: true,
      nvapiVoltageSupported: true,
      method: 'nvml_clock_offset_v1_locked_cap',
      currentCoreClockMhz: 2820,
      maxCoreClockMhz: 3090,
      currentMemClockMhz: 15001,
      maxMemClockMhz: 15001,
      coreVoltageMv: 918.0,
      temperatureC: 58,
      powerDrawWatts: 285.0,
      powerLimitWatts: 360.0,
      powerLimitDefaultW: 360.0,
      powerLimitMinW: 250.0,
      powerLimitMaxW: 400.0,
      coreClockOffsetMhz: 255,
      coreOffsetMinMhz: -1000,
      coreOffsetMaxMhz: 1000,
      memClockOffsetMhz: 1500,
      memOffsetMinMhz: -2000,
      memOffsetMaxMhz: 6000,
    },
    discovery: {
      schemaVersion: 1,
      status: 'COMPLETED',
      goalPreset: 'SweetSpot',
      tuneProfile: 'Standard',
      phaseIndex: 4,
      totalPhases: 5,
      percentComplete: 100,
      stageLabel: 'Complete — Core +255 MHz · Cap 2820 MHz · Mem +1500 MHz · -107 mV · -63 W · +1.4% Perf',
      tdrRecoveryCount: 2,
      safetyMarginCoreMhz: -15,
      safetyMarginMemMhz: -250,
      baseline: { coreClockMhz: 2820, voltageMv: 1025.0, powerWatts: 348.0, tempC: 64.0, vramBandwidthGbs: 860.0 },
      tuned: { coreClockMhz: 2820, voltageMv: 918.0, powerWatts: 285.0, tempC: 58.0, vramBandwidthGbs: 934.0 },
      discovered: { coreClockOffsetMhz: 270, maxLockedClockMhz: 2820, memClockOffsetMhz: 1750, powerLimitWatts: 360.0 },
      recommended: { coreClockOffsetMhz: 255, maxLockedClockMhz: 2820, memClockOffsetMhz: 1500, powerLimitWatts: 360.0 },
      delta: { voltageDeltaMv: -107.0, powerDeltaWatts: -63.0, powerDeltaPct: -18.1, tempDeltaC: -6.0, perfDeltaPct: 1.4, clockDeltaMhz: 0, vramBandwidthDeltaPct: 8.6 },
      steps: [
        { phaseIndex: 0, outcome: 'PASS', detail: 'Stock Baseline: 2820 MHz @ 1025 mV · 348 W · 64°C · 860 GB/s' },
        { phaseIndex: 1, outcome: 'TDR_RECOVERED', detail: 'Core +315 MHz TDR_RECOVERED: zero-reboot recovery cleanly backed off' },
        { phaseIndex: 2, outcome: 'PASS', detail: 'Transient Cliff Gate PASS (16 pulses) at Core +270 MHz @ 911 mV' },
        { phaseIndex: 3, outcome: 'KNEE_DETECTED', detail: 'GDDR7 ECC-retry bandwidth dip at +2000 MHz — locked +1750 MHz knee' },
        { phaseIndex: 4, outcome: 'PASS', detail: 'Combined Soak & A/B PASS: 2820 MHz @ 918 mV · 285 W · 58°C' },
      ],
    },
    bootStartup: { exists: true, enabled: true, status: 'ACTIVE', profileName: 'RTX 5080 Sweet-Spot Undervolt (+255MHz)' },
    smartSwitcher: {
      schemaVersion: 1,
      enabled: true,
      taskInstalled: true,
      daemonAlive: true,
      status: 'ACTIVE',
      activeTier: 'SweetSpot',
      activeProfileId: 'rtx-5080-sweet-spot-255mhz',
      activeProfileName: 'RTX 5080 Sweet-Spot (+255MHz)',
      regimeReason: 'Local AI Bandwidth Mode: ollama_llama_server.exe (GDDR7 optimal)',
      foregroundExe: 'ollama_llama_server.exe',
      detectedAiExe: 'ollama_llama_server.exe',
      gpuUtilPct: 68,
      memUtilPct: 84,
      normalizedGpuDemandPct: 61.9,
      cpuTotalPct: 14.2,
      cpuTop4Pct: 38.5,
      liveCoreClockMhz: 2805,
      livePowerWatts: 192.9,
      liveTempC: 46,
      pstate: 0,
      switchCount: 5,
      quietProfileId: 'rtx-5080-quiet-660mhz',
      sweetSpotProfileId: 'rtx-5080-sweet-spot-255mhz',
      maxFpsProfileId: 'rtx-5080-max-fps-435mhz',
      appRules: [{ exeName: 'cs2.exe', targetTier: 'Quiet' }],
      recentEvents: ['[03:15:02] Quiet -> SweetSpot (Local AI Bandwidth Mode)'],
    },
    profiles: [{
      id: 'rtx-5080-sweet-spot-255mhz',
      name: 'RTX 5080 Sweet-Spot (+255MHz)',
      goalPreset: 'SweetSpot',
      coreClockOffsetMhz: 255,
      maxLockedClockMhz: 2820,
      memClockOffsetMhz: 1500,
      powerLimitWatts: 360.0,
    }, {
      id: 'rtx-5080-quiet-660mhz',
      name: 'RTX 5080 Quiet (+660MHz)',
      goalPreset: 'Quiet',
      coreClockOffsetMhz: 660,
      maxLockedClockMhz: 2535,
      memClockOffsetMhz: 500,
      powerLimitWatts: 288.0,
    }],
  };
}

function startFixtureServer(spaHtml, staticReportHtml, ssrBiosHtml) {
  const control = {
    mode: 'RUNNING',
    statusDelayMs: 0,
    failStatusCount: 0,
  };

  const server = http.createServer((req, res) => {
    const urlObj = new URL(req.url, 'http://127.0.0.1');
    const pathname = urlObj.pathname;

    if (pathname === '/') {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'X-Frame-Options': 'DENY',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      });
      res.end(spaHtml);
      return;
    }
    if (pathname === '/ssr-bios') {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'X-Frame-Options': 'DENY',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      });
      res.end(ssrBiosHtml || '<html><body>No SSR BIOS HTML provided</body></html>');
      return;
    }
    if (pathname === '/report') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(staticReportHtml || '<html><body>No static report provided</body></html>');
      return;
    }
    if (pathname === '/api/status') {
      const send = () => {
        if (control.failStatusCount > 0) {
          control.failStatusCount--;
          res.writeHead(503, { 'Content-Type': 'application/json; charset=utf-8' });
          res.end(JSON.stringify({ ok: false, error: 'Simulated host busy / rebooting' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify(makeFixtureStatus(control.mode)));
      };
      if (control.statusDelayMs > 0) setTimeout(send, control.statusDelayMs);
      else send();
      return;
    }
    if (pathname === '/api/telemetry') {
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(makeFixtureTelemetry()));
      return;
    }
    if (pathname === '/api/events') {
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(makeFixtureEvents()));
      return;
    }
    if (pathname === '/api/doctor') {
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(makeFixtureDoctor()));
      return;
    }
    if (pathname === '/api/gpu/status') {
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(makeFixtureGpuStatus()));
      return;
    }
    if (pathname === '/api/predict') {
      const st = makeFixtureStatus('COMPLETED');
      const bclk = Number(urlObj.searchParams.get('bclk') || 100);
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, ...st.siliconIntelligence, targetBclkMhz: bclk }));
      return;
    }
    res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({ ok: false, error: 'Not found' }));
  });

  return new Promise((resolve, reject) => {
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port, control });
    });
  });
}

function startLanSimServer(spaHtml, staticReportHtml, control) {
  const server = http.createServer((req, res) => {
    const urlObj = new URL(req.url, 'http://127.0.0.2');
    const pathname = urlObj.pathname;
    if (pathname === '/') {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'X-Frame-Options': 'DENY',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      });
      res.end(spaHtml);
      return;
    }
    if (pathname === '/api/status') { res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' }); res.end(JSON.stringify(makeFixtureStatus(control.mode))); return; }
    if (pathname === '/api/telemetry') { res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' }); res.end(JSON.stringify(makeFixtureTelemetry())); return; }
    if (pathname === '/api/events') { res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' }); res.end(JSON.stringify(makeFixtureEvents())); return; }
    if (pathname === '/api/doctor') { res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' }); res.end(JSON.stringify(makeFixtureDoctor())); return; }
    if (pathname === '/report') { res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }); res.end(staticReportHtml || ''); return; }
    res.writeHead(404, { 'Content-Type': 'application/json' }); res.end('{"ok":false}');
  });
  return new Promise((resolve) => {
    server.on('error', () => resolve(null));
    server.listen(0, '127.0.0.2', () => resolve({ server, port: server.address().port }));
  });
}

class CdpClient {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    this.ws = null;
  }

  async connect() {
    await new Promise((resolve, reject) => {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      ws.addEventListener('open', () => resolve());
      ws.addEventListener('error', (err) => reject(err));
      ws.addEventListener('message', (ev) => {
        const msg = JSON.parse(String(ev.data));
        if (msg.id) {
          const p = this.pending.get(msg.id);
          if (p) {
            this.pending.delete(msg.id);
            if (msg.error) p.reject(new Error(`CDP ${p.method}: ${msg.error.message}`));
            else p.resolve(msg.result);
          }
        } else if (msg.method) {
          const fns = this.listeners.get(msg.method);
          if (fns) fns.forEach((fn) => fn(msg.params));
        }
      });
    });
  }

  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, []);
    this.listeners.get(method).push(fn);
    return () => {
      const arr = this.listeners.get(method);
      if (!arr) return;
      const idx = arr.indexOf(fn);
      if (idx >= 0) arr.splice(idx, 1);
    };
  }

  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  async evalJs(expression) {
    const res = await this.send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      throw new Error(`Page JS error: ${res.exceptionDetails.text} ${res.exceptionDetails.exception?.description || ''}`);
    }
    return res.result?.value;
  }

  close() {
    try { this.ws?.close(); } catch {}
  }
}

async function launchHeadlessBrowser(browserExe) {
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'undervolty-ui-audit-'));
  const args = [
    '--headless=new',
    '--disable-gpu',
    '--window-size=1280,1000',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-extensions',
    '--disable-background-networking',
    '--remote-debugging-port=0',
    `--user-data-dir=${userDataDir}`,
    'about:blank',
  ];
  const proc = spawn(browserExe, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  let stderrBuf = '';
  const wsUrl = await new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error(`Browser DevTools startup timed out. stderr:\n${stderrBuf}`)), 15000);
    const onData = (chunk) => {
      stderrBuf += chunk.toString('utf8');
      const m = stderrBuf.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m) {
        clearTimeout(timeout);
        resolve(m[1]);
      }
    };
    proc.stderr.on('data', onData);
    proc.stdout.on('data', onData);
    proc.on('exit', (code) => {
      clearTimeout(timeout);
      reject(new Error(`Browser exited early (code=${code}). stderr:\n${stderrBuf}`));
    });
  });

  // Discover page target WebSocket URL
  const httpBase = wsUrl.replace(/^ws:\/\//, 'http://').replace(/\/devtools\/browser\/.*$/, '');
  const listRes = await fetch(`${httpBase}/json/list`);
  const targets = await listRes.json();
  const pageTarget = targets.find((t) => t.type === 'page' && t.webSocketDebuggerUrl) || targets[0];
  if (!pageTarget?.webSocketDebuggerUrl) {
    throw new Error('Could not find CDP page target');
  }

  return {
    pageWsUrl: pageTarget.webSocketDebuggerUrl,
    async dispose() {
      try { proc.kill(); } catch {}
      await new Promise((r) => setTimeout(r, 250));
      try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
    },
  };
}

const AUDIT_PAGE_FN = `(() => {
  const issues = [];
  const vw = window.innerWidth;
  const docSw = document.documentElement.scrollWidth;
  if (docSw > vw + 1) {
    issues.push({ code: 'HORIZONTAL_OVERFLOW', detail: 'documentElement.scrollWidth=' + docSw + ' > innerWidth=' + vw });
  }

  const isVisible = (el) => {
    if (!el || el.nodeType !== 1) return false;
    const cs = getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden' || Number(cs.opacity) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0.5 && r.height > 0.5;
  };

  // 1. Check for elements extending past the viewport outside scrollable containers
  const allEls = Array.from(document.querySelectorAll('body *'));
  for (const el of allEls) {
    if (!isVisible(el)) continue;
    if (el.closest('.table-scroll, .event-log, .json-preview')) continue;
    const r = el.getBoundingClientRect();
    if (r.right > vw + 2) {
      issues.push({
        code: 'VIEWPORT_CLIP',
        detail: el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + (el.className && typeof el.className === 'string' ? '.' + el.className.trim().split(/\\s+/).join('.') : '')
          + ' right=' + r.right.toFixed(1) + ' > vw=' + vw + ' text=' + JSON.stringify((el.textContent || '').trim().slice(0, 40)),
      });
      if (issues.length > 40) break;
    }
  }

  // 2. Check ALL pills / badges for vertical crush or multi-line pill bloat
  const pillSelector = '.badge, .sync-pill, .co-pill, .bp-status, .vf-tag, .core-status-pill, .pull-ring-btn, .hw-tag';
  for (const el of Array.from(document.querySelectorAll(pillSelector))) {
    if (!isVisible(el)) continue;
    const txt = (el.textContent || '').trim();
    if (!txt) continue;
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    const lh = parseFloat(cs.lineHeight) || (parseFloat(cs.fontSize) * 1.3) || 16;
    const inTable = !!el.closest('table');
    const maxSingleLineH = Math.max(36, lh * 1.9);
    const maxPillH = inTable ? maxSingleLineH : Math.max(44, lh * 2.2);
    if (r.height > maxPillH) {
      issues.push({
        code: inTable ? 'TABLE_PILL_WRAP' : 'PILL_MULTILINE_BLOAT',
        detail: el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + '.' + String(el.className || '').trim().replace(/\\s+/g, '.')
          + ' w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) + ' (max ' + maxPillH.toFixed(1) + ') text=' + JSON.stringify(txt.slice(0, 60)),
      });
    }
    if (txt.length >= 6 && r.width < 46 && r.height > 40) {
      issues.push({
        code: 'PILL_VERTICAL_CRUSH',
        detail: 'w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) + ' text=' + JSON.stringify(txt.slice(0, 60)),
      });
    }
  }

  // 3. Check ALL table cells & headers for 1-char vertical crushes or runaway row heights
  for (const tbl of Array.from(document.querySelectorAll('table'))) {
    if (!isVisible(tbl)) continue;
    const tblId = tbl.id || 'table';
    const scrollWrap = tbl.closest('.table-scroll');
    const card = tbl.closest('.card');
    if (scrollWrap && card) {
      const sr = scrollWrap.getBoundingClientRect();
      const cr = card.getBoundingClientRect();
      if (sr.right > cr.right + 2) {
        issues.push({ code: 'TABLE_SCROLL_OVERFLOW', detail: tblId + ' .table-scroll right=' + sr.right.toFixed(1) + ' > card.right=' + cr.right.toFixed(1) });
      }
    }
    for (const th of Array.from(tbl.querySelectorAll('thead th'))) {
      if (!isVisible(th)) continue;
      const r = th.getBoundingClientRect();
      if (r.height > 48) {
        issues.push({ code: 'TABLE_HEADER_CRUSH', detail: tblId + ' th ' + JSON.stringify(th.textContent.trim()) + ' w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) });
      }
    }
    for (const td of Array.from(tbl.querySelectorAll('tbody td'))) {
      if (!isVisible(td)) continue;
      const r = td.getBoundingClientRect();
      const txt = (td.textContent || '').trim();
      if (txt.length >= 8 && r.width < 48 && r.height > 54) {
        issues.push({ code: 'TABLE_CELL_VERTICAL_CRUSH', detail: tblId + ' td w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) + ' text=' + JSON.stringify(txt.slice(0, 60)) });
      }
      if (r.height > 88) {
        issues.push({ code: 'TABLE_CELL_TOO_TALL', detail: tblId + ' td w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) + ' text=' + JSON.stringify(txt.slice(0, 60)) });
      }
    }
    // Core table column 1 ("Core 0") and CCD column 2 must stay clean single-line
    if (tblId === 'coreTable') {
      for (const tr of Array.from(tbl.querySelectorAll('tbody tr'))) {
        const tds = tr.querySelectorAll('td');
        if (tds.length >= 2) {
          const r0 = tds[0].getBoundingClientRect();
          const r1 = tds[1].getBoundingClientRect();
          if (r0.height > 44) issues.push({ code: 'CORE_COL_WRAP', detail: 'Core col wrapped: h=' + r0.height.toFixed(1) + ' text=' + JSON.stringify(tds[0].textContent.trim()) });
          if (r1.height > 44) issues.push({ code: 'CCD_COL_WRAP', detail: 'CCD col wrapped: h=' + r1.height.toFixed(1) + ' text=' + JSON.stringify(tds[1].textContent.trim()) });
        }
      }
    }
  }

  // 4. General 1-character vertical text crush detector across entire DOM
  const textEls = Array.from(document.querySelectorAll('p, div, span, strong, li, button, a, h1, h2, h3'));
  for (const el of textEls) {
    if (!isVisible(el)) continue;
    // Check leaf-ish text elements (direct text content)
    const directText = Array.from(el.childNodes).filter(n => n.nodeType === 3).map(n => n.textContent).join('').trim();
    if (directText.length < 10) continue;
    const r = el.getBoundingClientRect();
    if (r.width < 46 && r.height > 64) {
      issues.push({
        code: 'VERTICAL_TEXT_CRUSH',
        detail: el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + ' w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) + ' text=' + JSON.stringify(directText.slice(0, 50)),
      });
    }
  }

  return { vw, docSw, issueCount: issues.length, issues: issues.slice(0, 25) };
})()`;

async function setViewport(cdp, width, height) {
  await cdp.send('Emulation.clearDeviceMetricsOverride').catch(() => {});
  await cdp.send('Emulation.setDeviceMetricsOverride', {
    width,
    height,
    deviceScaleFactor: 2,
    mobile: width < 768,
    screenWidth: width,
    screenHeight: height,
    screenOrientation: height >= width
      ? { type: 'portraitPrimary', angle: 0 }
      : { type: 'landscapePrimary', angle: 90 },
  });
}

async function waitMs(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

async function navigateAndSettle(cdp, url) {
  const curHref = await cdp.evalJs(`(() => { window.__auditStaleDoc = true; return location.href; })()`).catch(() => '');
  let resolveLoad;
  const loadPromise = new Promise((r) => { resolveLoad = r; });
  const offLoad = cdp.on('Page.loadEventFired', () => resolveLoad(true));
  try {
    if (curHref === url) {
      await cdp.send('Page.reload', { ignoreCache: true });
    } else {
      await cdp.send('Page.navigate', { url });
    }
    await Promise.race([loadPromise, waitMs(5000)]);
  } finally {
    offLoad();
  }
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    const ready = await cdp.evalJs(`(() => {
      if (window.__auditStaleDoc) return false;
      if (document.readyState !== 'complete') return false;
      if (document.getElementById('syncPill')) {
        return typeof lastPullOkMs !== 'undefined' && lastPullOkMs > 0;
      }
      return true;
    })()`).catch(() => false);
    if (ready) break;
    await waitMs(30);
  }
  await cdp.evalJs(`(() => {
    try { if ('scrollRestoration' in history) history.scrollRestoration = 'manual'; } catch {}
    window.scrollTo(0, 0);
    return new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
  })()`);
}

async function captureScreenshot(cdp, outPath, fullPage = false) {
  const metrics = await cdp.evalJs(`(() => {
    try {
      for (const anim of document.getAnimations()) {
        const timing = anim.effect && anim.effect.getTiming ? anim.effect.getTiming() : null;
        if (timing && timing.iterations !== Infinity && Number.isFinite(Number(timing.duration))) {
          anim.finish();
        }
      }
    } catch {}
    return new Promise((resolve) => {
      requestAnimationFrame(() => requestAnimationFrame(() => {
        resolve({
          x: Math.max(0, window.scrollX || 0),
          y: Math.max(0, window.scrollY || 0),
          width: window.innerWidth,
          height: window.innerHeight,
        });
      }));
    });
  })()`);
  await waitMs(40);
  const params = {
    format: 'png',
    captureBeyondViewport: true,
    fromSurface: true,
  };
  if (!fullPage && metrics && metrics.width > 0 && metrics.height > 0) {
    params.clip = {
      x: metrics.x,
      y: metrics.y,
      width: metrics.width,
      height: metrics.height,
      scale: 1,
    };
  }
  const res = await cdp.send('Page.captureScreenshot', params);
  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  fs.writeFileSync(outPath, Buffer.from(res.data, 'base64'));
}

async function main() {
  const args = parseArgs(process.argv);
  const browserExe = findBrowserExecutable();
  const mustHaveBrowser = args.requireBrowser || /^(1|true)$/i.test(String(process.env.CI || ''));
  if (!browserExe) {
    if (mustHaveBrowser) {
      console.error('[FAIL] No Microsoft Edge or Google Chrome executable found (required by --require-browser / CI).');
      process.exit(2);
    }
    console.log('[SKIP] No Microsoft Edge or Google Chrome executable found for headless UI audit.');
    process.exit(0);
  }

  const spaHtml = extractSpaHtml();
  const staticReportHtml = args.staticReportPath && fs.existsSync(args.staticReportPath)
    ? fs.readFileSync(args.staticReportPath, 'utf8')
    : '';
  const ssrBiosHtml = args.ssrBiosPath && fs.existsSync(args.ssrBiosPath)
    ? fs.readFileSync(args.ssrBiosPath, 'utf8')
    : '';

  const { server, port, control } = await startFixtureServer(spaHtml, staticReportHtml, ssrBiosHtml);
  const lanSim = await startLanSimServer(spaHtml, staticReportHtml, control);
  const browser = await launchHeadlessBrowser(browserExe);
  const cdp = new CdpClient(browser.pageWsUrl);
  const failures = [];
  const consoleErrors = [];
  let checksRun = 0;

  const record = (ok, label, detail = '') => {
    checksRun++;
    if (ok) {
      console.log(`  [PASS] ${label}`);
    } else {
      failures.push({ label, detail });
      console.log(`  [FAIL] ${label}${detail ? ' — ' + detail : ''}`);
    }
  };

  try {
    await cdp.connect();
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    await cdp.send('Console.enable');

    cdp.on('Runtime.exceptionThrown', (p) => {
      consoleErrors.push(p.exceptionDetails?.text || 'Uncaught exception');
    });
    cdp.on('Console.messageAdded', (p) => {
      if (p.message?.level === 'error') {
        consoleErrors.push(p.message.text || 'Console error');
      }
    });

    const baseUrl = `http://127.0.0.1:${port}`;
    const viewports = [
      { name: 'mobile-360', w: 360, h: 800 },
      { name: 'mobile-390', w: 390, h: 844 },
      { name: 'mobile-412', w: 412, h: 915 },
      { name: 'desktop-1280', w: 1280, h: 900 },
    ];

    // ------------------------------------------------------------------
    // Suite 1: Brand logo, hardware display, and unambiguous Pause Run UX
    // ------------------------------------------------------------------
    console.log('=== Web UI Audit 1: Brand Logo, Hardware Bar & Pause Clarity ===');
    control.mode = 'RUNNING';
    await setViewport(cdp, 412, 915);
    await navigateAndSettle(cdp, `${baseUrl}/`);

    const brandCheck = await cdp.evalJs(`(() => {
      const logo = document.querySelector('.logo');
      const logoSvg = logo ? logo.querySelector('svg') : null;
      const logoRect = logoSvg ? logoSvg.getBoundingClientRect() : null;
      const logoTxt = logo ? logo.textContent.trim() : '';
      const heroStop = document.getElementById('heroStopBtn');
      const ctrlStop = document.getElementById('stopBtn');
      const hwLine = document.getElementById('hwLine');
      return {
        hasLogoSvg: !!logoSvg,
        logoW: logoRect ? logoRect.width : 0,
        logoH: logoRect ? logoRect.height : 0,
        logoTxt,
        heroStopTxt: heroStop ? heroStop.textContent.trim() : '',
        ctrlStopTxt: ctrlStop ? ctrlStop.textContent.trim() : '',
        hwLineText: hwLine ? hwLine.textContent.trim() : '',
        hwStructuredItems: hwLine ? hwLine.querySelectorAll('.hw-item').length : 0,
      };
    })()`);

    record(
      brandCheck.hasLogoSvg && brandCheck.logoW >= 32 && brandCheck.logoH >= 32 && !/\bAM5\b/.test(brandCheck.logoTxt),
      'Top-left brand uses Undervolty SVG logo (not legacy AM5 text square)',
      `hasSvg=${brandCheck.hasLogoSvg}, size=${brandCheck.logoW}x${brandCheck.logoH}, text=${JSON.stringify(brandCheck.logoTxt)}`
    );
    record(
      brandCheck.hwStructuredItems >= 2 && brandCheck.hwLineText.includes('9950X3D') && brandCheck.hwLineText.includes('ROG STRIX X870E-E'),
      'Processor and motherboard info displayed in structured hardware strip',
      `items=${brandCheck.hwStructuredItems}, text=${JSON.stringify(brandCheck.hwLineText.slice(0, 100))}`
    );
    record(
      /pause/i.test(brandCheck.heroStopTxt) && !/pause\s*\/\s*stop/i.test(brandCheck.heroStopTxt) && !/stop/i.test(brandCheck.heroStopTxt) && /pause/i.test(brandCheck.ctrlStopTxt) && !/stop/i.test(brandCheck.ctrlStopTxt),
      'Run pause buttons unambiguously say Pause (not Pause / Stop)',
      `heroStop=${JSON.stringify(brandCheck.heroStopTxt)}, ctrlStop=${JSON.stringify(brandCheck.ctrlStopTxt)}`
    );

    const heroToastCheck = await cdp.evalJs(`(() => {
      showToast('Pause signal written to state\\\\stop.requested', true, true);
      const ht = document.getElementById('heroToast');
      const r = ht ? ht.getBoundingClientRect() : null;
      return { visible: !!(r && r.width > 100 && r.height > 20), w: r ? r.width : 0, h: r ? r.height : 0, txt: ht ? ht.textContent.trim() : '' };
    })()`);
    record(
      heroToastCheck.visible && heroToastCheck.txt.includes('Pause signal'),
      'Tapping Pause Run during active run displays visible feedback in hero card (not hidden in collapsed launch panel)',
      `visible=${heroToastCheck.visible}, size=${heroToastCheck.w.toFixed(1)}x${heroToastCheck.h.toFixed(1)}`
    );

    control.mode = 'PAUSED';
    await navigateAndSettle(cdp, `${baseUrl}/`);
    const pausedStopBtn = await cdp.evalJs(`({
      heroStopDisplay: getComputedStyle(document.getElementById('heroStopBtn')).display,
      ctrlStopDisplay: getComputedStyle(document.getElementById('stopBtn')).display,
      heroResumeY: document.getElementById('heroResumeBtn').getBoundingClientRect().y,
      pullY: document.getElementById('pullNowBtn').getBoundingClientRect().y
    })`);
    record(
      pausedStopBtn.heroStopDisplay === 'none' && pausedStopBtn.ctrlStopDisplay === 'none',
      'Pause Run buttons are hidden when no run is active (PAUSED state)',
      `heroStop=${pausedStopBtn.heroStopDisplay}, ctrlStop=${pausedStopBtn.ctrlStopDisplay}`
    );

    // ------------------------------------------------------------------
    // Suite 2: Zero Layout Shift & Anti-Flicker across live sync states
    // ------------------------------------------------------------------
    console.log('=== Web UI Audit 2: Zero Layout Shift & Anti-Flicker Sync Transitions ===');
    for (const vp of [
      { name: 'mobile-360', w: 360, h: 800 },
      { name: 'mobile-390', w: 390, h: 844 },
      { name: 'mobile-412', w: 412, h: 915 },
    ]) {
      control.mode = 'RUNNING';
      control.statusDelayMs = 0;
      control.failStatusCount = 0;
      await setViewport(cdp, vp.w, vp.h);
      await navigateAndSettle(cdp, `${baseUrl}/`);
      // Stop background auto-poll timer inside test so we drive deterministic transitions
      await cdp.evalJs(`pollAutoScheduled = false; if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }`);
      await waitMs(30);

      const snapRects = async () => cdp.evalJs(`(() => {
        const g = (id) => {
          const el = document.getElementById(id);
          if (!el) return null;
          const r = el.getBoundingClientRect();
          return { x: r.x, y: r.y, w: r.width, h: r.height, cls: el.className, txt: (el.textContent || '').trim() };
        };
        const syncTxt = document.getElementById('syncText');
        const prg = document.getElementById('pullRingProg');
        return {
          syncPill: g('syncPill'),
          pullBtn: g('pullNowBtn'),
          heroStop: g('heroStopBtn'),
          progressFill: g('progressFill'),
          pullRingCls: prg ? (prg.getAttribute('class') || '') : '',
          syncTextTruncated: syncTxt ? (syncTxt.scrollWidth > syncTxt.clientWidth + 1) : false,
        };
      })()`);

      const rLive = await snapRects();

      // Transition 1: Manual Pull with 220ms delay -> capture DURING Syncing...
      // Use `void manualPullNow()` so CDP does not await the async promise before capturing mid-flight state!
      // Also verify that calling updateSyncUi(false) mid-flight (like the 1s timer) does NOT clobber Syncing...
      control.statusDelayMs = 220;
      await cdp.evalJs(`(() => { void manualPullNow(); return true; })()`);
      await waitMs(60);
      await cdp.evalJs(`updateSyncUi(false);`);
      const rSyncing = await snapRects();
      await waitMs(240);
      control.statusDelayMs = 0;
      const rAfterPull = await snapRects();

      // Transition 2: Single transient poll failure after entering fetching mode (must NOT flash yellow AND must recover pull ring to active!)
      control.failStatusCount = 1;
      await cdp.evalJs(`setPullRingMode('fetching'); refreshAll(false)`);
      const rFail1 = await snapRects();

      // Transition 3: Second consecutive failure -> amber Reconnecting... (strict ZERO layout shift!)
      control.failStatusCount = 1;
      await cdp.evalJs(`refreshAll(false)`);
      const rFail2 = await snapRects();

      // Transition 4: Recover back to Live
      control.failStatusCount = 0;
      await cdp.evalJs(`refreshAll(false)`);
      const rRecovered = await snapRects();

      // Transition 5: Toggle Pause Live Refresh
      await cdp.evalJs(`togglePolling();`);
      const rPausedPoll = await snapRects();
      await cdp.evalJs(`togglePolling();`);

      const states = [
        ['Live', rLive],
        ['Syncing', rSyncing],
        ['AfterPull', rAfterPull],
        ['Fail1', rFail1],
        ['Fail2-Warn', rFail2],
        ['Recovered', rRecovered],
        ['PausedPoll', rPausedPoll],
      ];

      // Assert heroStop stays on the same single line as pullBtn in ALL states
      const wrapIssues = [];
      const shiftIssues = [];
      const truncIssues = [];
      for (const [stName, s] of states) {
        if (!s.syncPill || !s.pullBtn || !s.heroStop) {
          wrapIssues.push(`${stName}: missing hero controls`);
          continue;
        }
        if (Math.abs(s.heroStop.y - s.pullBtn.y) > 4) {
          wrapIssues.push(`${stName}: heroStop.y=${s.heroStop.y.toFixed(1)} != pullBtn.y=${s.pullBtn.y.toFixed(1)} (wrapped to line 2!)`);
        }
        if (s.syncTextTruncated) {
          truncIssues.push(`${stName}: syncText truncated (${JSON.stringify(s.syncPill.txt)})`);
        }
        for (const k of ['syncPill', 'pullBtn', 'heroStop', 'progressFill']) {
          const base = rLive[k];
          const cur = s[k];
          if (!base || !cur) continue;
          const dx = Math.abs(cur.x - base.x);
          const dy = Math.abs(cur.y - base.y);
          const dw = Math.abs(cur.w - base.w);
          const dh = Math.abs(cur.h - base.h);
          const maxShift = (k === 'progressFill') ? Math.max(dx, dy) : Math.max(dx, dy, dw, dh);
          if (maxShift > 1.5) {
            shiftIssues.push(`${stName}.${k} shifted (dx=${dx.toFixed(1)}, dy=${dy.toFixed(1)}, dw=${dw.toFixed(1)}, dh=${dh.toFixed(1)}) txt=${JSON.stringify(cur.txt)}`);
          }
        }
      }

      record(wrapIssues.length === 0, `[${vp.name}] Pause Run stays on same row as Pull across all sync states`, wrapIssues.join('; '));
      record(shiftIssues.length === 0, `[${vp.name}] Strict zero layout shift (<= 1.5px) across Live/Syncing/Failure/Paused transitions`, shiftIssues.join('; '));
      record(truncIssues.length === 0, `[${vp.name}] Sync pill text never clips/truncates`, truncIssues.join('; '));
      record(
        String(rSyncing.syncPill?.cls || '').includes('syncing') && rSyncing.syncPill?.txt === 'Syncing...',
        `[${vp.name}] 1-second timer does not clobber Syncing... pill mid-flight`,
        `syncing cls=${JSON.stringify(rSyncing.syncPill?.cls)} txt=${JSON.stringify(rSyncing.syncPill?.txt)}`
      );
      record(
        !String(rFail1.syncPill?.cls || '').includes('warn') && rFail1.pullRingCls.includes('active'),
        `[${vp.name}] Single transient poll failure does NOT flash yellow warning pill and restores Pull ring sweep`,
        `fail1 cls=${JSON.stringify(rFail1.syncPill?.cls)} ring=${JSON.stringify(rFail1.pullRingCls)}`
      );
      record(
        String(rFail2.syncPill?.cls || '').includes('warn') && rFail2.syncPill.h <= 36,
        `[${vp.name}] Sustained poll failure shows compact single-line amber warning pill`,
        `fail2 cls=${JSON.stringify(rFail2.syncPill?.cls)} h=${rFail2.syncPill?.h} txt=${JSON.stringify(rFail2.syncPill?.txt)}`
      );
    }

    // Suite 2b: Wider Android-like font metrics + PAUSED/IDLE single-row hero controls at 360px
    // Also verify tapping Pull while an auto-poll is already in flight cleanly awaits completion
    control.mode = 'RUNNING';
    control.statusDelayMs = 240;
    control.failStatusCount = 0;
    await setViewport(cdp, 360, 800);
    await navigateAndSettle(cdp, `${baseUrl}/`);
    await cdp.evalJs(`pollAutoScheduled = false; if (pollTimer) { clearTimeout(pollTimer); pollTimer = null; }`);
    await cdp.evalJs(`(() => { void refreshAll(false); return true; })()`);
    await waitMs(40);
    await cdp.evalJs(`(() => { void manualPullNow(); return true; })()`);
    await waitMs(50);
    const midConcurrent = await cdp.evalJs(`({
      btnDisabled: !!document.getElementById('pullNowBtn')?.disabled,
      btnLbl: document.getElementById('pullNowLabel')?.textContent?.trim() || '',
      pillCls: document.getElementById('syncPill')?.className || '',
      pillTxt: document.getElementById('syncText')?.textContent?.trim() || ''
    })`);
    await waitMs(280);
    control.statusDelayMs = 0;
    const afterConcurrent = await cdp.evalJs(`({
      btnDisabled: !!document.getElementById('pullNowBtn')?.disabled,
      btnLbl: document.getElementById('pullNowLabel')?.textContent?.trim() || '',
      pillCls: document.getElementById('syncPill')?.className || ''
    })`);
    record(
      midConcurrent.btnDisabled && midConcurrent.btnLbl === '...' && midConcurrent.pillCls.includes('syncing') && midConcurrent.pillTxt === 'Syncing...'
        && !afterConcurrent.btnDisabled && afterConcurrent.btnLbl === 'Pull' && afterConcurrent.pillCls.includes('ok'),
      '[mobile-360] Tapping Pull during an in-flight auto-poll cleanly awaits completion without premature reset',
      `mid=${JSON.stringify(midConcurrent)}, after=${JSON.stringify(afterConcurrent)}`
    );

    const fontCheck = await cdp.evalJs(`(() => {
      document.body.style.fontFamily = 'Arial, Helvetica, sans-serif';
      const txt = document.getElementById('syncText');
      const samples = ['Live • 23:59:59', 'Syncing...', 'Reconnecting...', 'Connecting...', 'Paused • 23:59', 'Host Offline'];
      const truncated = samples.filter(s => { txt.textContent = s; return txt.scrollWidth > txt.clientWidth + 1; });
      const pullY = document.getElementById('pullNowBtn').getBoundingClientRect().y;
      const checkBtn = (id) => {
        for (const bid of ['heroStopBtn', 'heroResumeBtn', 'heroBiosGuideBtn']) {
          document.getElementById(bid).style.display = (bid === id) ? 'inline-flex' : 'none';
        }
        return Math.abs(document.getElementById(id).getBoundingClientRect().y - pullY) <= 4;
      };
      return {
        truncated,
        stopOneRow: checkBtn('heroStopBtn'),
        resumeOneRow: checkBtn('heroResumeBtn'),
        biosOneRow: checkBtn('heroBiosGuideBtn'),
      };
    })()`);
    record(
      fontCheck.truncated.length === 0 && fontCheck.stopOneRow && fontCheck.resumeOneRow && fontCheck.biosOneRow,
      '[mobile-360 Arial/Android font] Zero sync-pill truncation and single-row Pause/Resume/BIOS buttons',
      `truncated=${JSON.stringify(fontCheck.truncated)}, stop=${fontCheck.stopOneRow}, resume=${fontCheck.resumeOneRow}, bios=${fontCheck.biosOneRow}`
    );

    // ------------------------------------------------------------------
    // Suite 3: Full DOM Layout & Text-Wrap Matrix across Modes & Viewports
    // ------------------------------------------------------------------
    console.log('=== Web UI Audit 3: Full Layout & Text-Wrapping Matrix ===');
    const scenarios = [
      { name: 'RUNNING', url: `${baseUrl}/`, mode: 'RUNNING', vps: viewports },
      { name: 'PAUSED', url: `${baseUrl}/`, mode: 'PAUSED', vps: [viewports[0], viewports[2]] },
      { name: 'COMPLETED', url: `${baseUrl}/`, mode: 'COMPLETED', vps: [viewports[0], viewports[2], viewports[3]] },
      { name: 'IDLE', url: `${baseUrl}/`, mode: 'IDLE', vps: [viewports[0], viewports[2]] },
      { name: 'EXTREME_STRESS', url: `${baseUrl}/`, mode: 'EXTREME_STRESS', vps: [viewports[0], viewports[2]] },
      { name: 'BIOS_PREP', url: `${baseUrl}/?view=bios`, mode: 'IDLE', vps: [viewports[0], viewports[2]] },
      { name: 'BIOS_FINAL', url: `${baseUrl}/?view=bios`, mode: 'COMPLETED', vps: [viewports[0], viewports[2]] },
      { name: 'BIOS_CPU_SWAP', url: `${baseUrl}/?view=bios`, mode: 'EXTREME_STRESS', vps: [viewports[0]] },
    ];

    for (const sc of scenarios) {
      control.mode = sc.mode;
      control.statusDelayMs = 0;
      control.failStatusCount = 0;
      for (const vp of sc.vps) {
        await setViewport(cdp, vp.w, vp.h);
        await navigateAndSettle(cdp, sc.url);
        const res = await cdp.evalJs(AUDIT_PAGE_FN);
        const label = `[${sc.name} @ ${vp.name}] Zero overflow, zero pill/table/vertical text crushes`;
        const summary = res.issues.slice(0, 6).map((x) => `${x.code}: ${x.detail}`).join(' | ');
        record(res.issueCount === 0, label, summary);

        if (sc.name === 'BIOS_CPU_SWAP') {
          const bpCpu = await cdp.evalJs(`document.getElementById('biosPocketHardware')?.textContent || ''`);
          record(
            bpCpu.includes('9950X3D') && !bpCpu.includes('9800X3D'),
            '[BIOS_CPU_SWAP @ mobile-360] BIOS Pocket Guide displays LIVE swapped-in CPU (not stale saved CPU)',
            `biosPocketHardware=${JSON.stringify(bpCpu)}`
          );
        }

        if (args.screenshotsDir && vp.w === 412 && (sc.name === 'RUNNING' || sc.name === 'COMPLETED' || sc.name === 'BIOS_FINAL')) {
          await captureScreenshot(cdp, path.join(args.screenshotsDir, `${sc.name.toLowerCase()}-top-${vp.w}.png`), false);
          if (sc.name === 'RUNNING') {
            await cdp.evalJs(`document.getElementById('coreMatrixCard')?.scrollIntoView({ behavior: 'instant', block: 'start' })`);
            await waitMs(80);
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `running-core-matrix-${vp.w}.png`), false);
            await cdp.evalJs(`document.getElementById('historyCard')?.scrollIntoView({ behavior: 'instant', block: 'start' })`);
            await waitMs(80);
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `running-history-${vp.w}.png`), false);
            await cdp.evalJs(`(() => { const s = document.querySelector('#historyCard .table-scroll'); if (s) s.scrollLeft = s.scrollWidth; })()`);
            await waitMs(80);
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `running-history-rank-${vp.w}.png`), false);
          }
        }
        if (args.screenshotsDir && vp.w === 1280 && sc.name === 'RUNNING') {
          await captureScreenshot(cdp, path.join(args.screenshotsDir, `running-desktop-1280.png`), false);
        }
      }
    }

    // ------------------------------------------------------------------
    // Suite 3b: Simulated LAN Mobile Client (non-localhost hostname 127.0.0.2)
    // ------------------------------------------------------------------
    if (lanSim) {
      control.mode = 'RUNNING';
      for (const lanVp of [{ name: '360', w: 360, h: 800 }, { name: '390', w: 390, h: 844 }]) {
        await setViewport(cdp, lanVp.w, lanVp.h);
        await navigateAndSettle(cdp, `http://127.0.0.2:${lanSim.port}/`);
        const lanAudit = await cdp.evalJs(AUDIT_PAGE_FN);
        const lanMeta = await cdp.evalJs(`({ isHost: isHostBrowser, heroStopVisible: getComputedStyle(document.getElementById('heroStopBtn')).display !== 'none' })`);
        record(
          lanAudit.issueCount === 0 && lanMeta.isHost === false && lanMeta.heroStopVisible === true,
          `[LAN_MOBILE 127.0.0.2 @ ${lanVp.name}] Non-localhost phone view has zero layout issues and shows Pause Run`,
          `issues=${lanAudit.issueCount}, isHost=${lanMeta.isHost}, heroStopVisible=${lanMeta.heroStopVisible}`
        );
      }
      control.mode = 'PAUSED';
      await setViewport(cdp, 360, 800);
      await navigateAndSettle(cdp, `http://127.0.0.2:${lanSim.port}/`);
      const lanPausedAudit = await cdp.evalJs(AUDIT_PAGE_FN);
      const lanPausedMeta = await cdp.evalJs(`({
        isHost: isHostBrowser,
        heroStopVisible: getComputedStyle(document.getElementById('heroStopBtn')).display !== 'none',
        heroResumeVisible: getComputedStyle(document.getElementById('heroResumeBtn')).display !== 'none'
      })`);
      record(
        lanPausedAudit.issueCount === 0 && !lanPausedMeta.isHost && !lanPausedMeta.heroStopVisible && !lanPausedMeta.heroResumeVisible,
        '[LAN_MOBILE 127.0.0.2 PAUSED @ 360] Non-localhost paused phone view hides Pause/Resume buttons cleanly with zero layout issues',
        `issues=${lanPausedAudit.issueCount}, meta=${JSON.stringify(lanPausedMeta)}`
      );
    }

    // ------------------------------------------------------------------
    // Suite 3c: GPU Undervolt Tab Mobile & Desktop Parity Audit
    // ------------------------------------------------------------------
    console.log('=== Web UI Audit 3c: GPU Undervolt Tab (360/412/1280) ===');
    for (const vp of [viewports[0], viewports[2], viewports[3]]) {
      await setViewport(cdp, vp.w, vp.h);
      await navigateAndSettle(cdp, `${baseUrl}/?view=gpu`);
      const gpuAudit = await cdp.evalJs(AUDIT_PAGE_FN);
      const gpuMeta = await cdp.evalJs(`({
        gpuVisible: getComputedStyle(document.getElementById('gpuView')).display !== 'none',
        heroCore: (document.getElementById('gpuHeroCore')?.textContent || '').trim(),
        heroVolt: (document.getElementById('gpuHeroVolt')?.textContent || '').trim(),
        heroMem: (document.getElementById('gpuHeroMem')?.textContent || '').trim(),
        heroAb: (document.getElementById('gpuHeroAb')?.textContent || '').trim(),
        goalBtns: document.querySelectorAll('#gpuGoalSweetSpot, #gpuGoalQuiet, #gpuGoalMaxFps').length,
        smartCardVisible: getComputedStyle(document.getElementById('gpuSmartCard')).display !== 'none',
        smartBadge: (document.getElementById('gpuSmartBadge')?.textContent || '').trim(),
        smartChips: document.querySelectorAll('#gpuSmartRuleChips .gpu-rule-chip').length,
        smartSelectsValid: ['gpuSmartQuietSel', 'gpuSmartSweetSel', 'gpuSmartMaxSel'].every(id => (document.getElementById(id)?.selectedIndex ?? -1) >= 0)
      })`);
      const summary = gpuAudit.issues.slice(0, 6).map((x) => `${x.code}: ${x.detail}`).join(' | ');
      record(
        gpuAudit.issueCount === 0 && gpuMeta.gpuVisible && gpuMeta.goalBtns === 3 && gpuMeta.heroCore.includes('255') && gpuMeta.smartCardVisible && gpuMeta.smartBadge.includes('SweetSpot') && gpuMeta.smartChips === 1 && gpuMeta.smartSelectsValid,
        `[GPU_TAB @ ${vp.name}] Zero overflow/clipping/pill-wrap and renders 4 Hero KPIs, 3 Goal Presets, & Smart Auto-Pilot card`,
        `${summary} meta=${JSON.stringify(gpuMeta)}`
      );
      if (args.screenshotsDir && (vp.w === 412 || vp.w === 1280)) {
        await captureScreenshot(cdp, path.join(args.screenshotsDir, `gpu-${vp.w === 1280 ? 'desktop' : 'top'}-${vp.w}.png`), false);
      }
    }

    // Verify Goal Preset / Profile selection survives periodic loadGpuStatus() poll without snapping back
    const gpuPollPersist = await cdp.evalJs(`(async () => {
      setGpuGoal('Quiet');
      setGpuProfile('Quick');
      setGpuMargin(-30, false);
      await loadGpuStatus();
      return {
        goalActive: document.getElementById('gpuGoalQuiet')?.classList.contains('active') === true,
        profActive: document.getElementById('gpuProfQuick')?.classList.contains('active') === true,
        marginActive: document.getElementById('gpuMargin30')?.classList.contains('active') === true,
        profSelectCount: document.getElementById('gpuProfileSelect')?.options?.length || 0,
      };
    })()`);
    record(
      gpuPollPersist.goalActive && gpuPollPersist.profActive && gpuPollPersist.marginActive && gpuPollPersist.profSelectCount >= 2,
      '[GPU_TAB] Goal preset, tune profile, and safety margin survive periodic /api/gpu/status polls without snapping back',
      JSON.stringify(gpuPollPersist)
    );

    // Verify Stock 0 (Pause) safety parity: blocks Save & Startup-enable (both button disabled AND click handlers
    // without ReferenceError), keeps Startup-disable enabled when ON, and keeps Stock 0 guard after Pause/Reset
    const gpuStockZeroGuard = await cdp.evalJs(`(() => {
      const prevBoot = !!(gpuState.latest && gpuState.latest.bootStartup && gpuState.latest.bootStartup.enabled);
      if (gpuState.latest && gpuState.latest.bootStartup) gpuState.latest.bootStartup.enabled = false;
      setGpuGoal('SweetSpot');
      setGpuMargin(-15, false);
      const tunedCore = gpuState.core;
      const tunedMem = gpuState.mem;

      setGpuMargin(0, true);
      let saveCallRet = null, saveErr = null, saveStatus = '';
      try {
        saveCallRet = onGpuSave();
        saveStatus = (document.getElementById('gpuFooterStatus')?.textContent || '').trim();
      } catch (e) { saveErr = String(e); }

      let startupCallRet = null, startupErr = null, startupStatus = '';
      try {
        startupCallRet = onGpuStartupToggle();
        startupStatus = (document.getElementById('gpuFooterStatus')?.textContent || '').trim();
      } catch (e) { startupErr = String(e); }

      const offState = {
        saveDisabled: document.getElementById('gpuSaveBtn')?.disabled === true,
        startupDisabled: document.getElementById('gpuStartupBtn')?.disabled === true,
        applyEnabled: document.getElementById('gpuApplyBtn')?.disabled === false,
        resetEnabled: document.getElementById('gpuResetBtn')?.disabled === false,
        saveGuardOk: saveErr === null && saveCallRet === false && /tuned margin/i.test(saveStatus),
        startupGuardOk: startupErr === null && startupCallRet === false && /Startup/i.test(startupStatus),
      };

      // Stock 0 -> Apply (pause): preserves stockZero=true + tuned offsets, keeps Save/Startup-enable guarded
      applyGpuResetUiState(true);
      const pauseState = {
        stockZeroKept: gpuState.stockZero === true,
        tunedOffsetsKept: gpuState.core === tunedCore && gpuState.mem === tunedMem,
        saveStillDisabled: document.getElementById('gpuSaveBtn')?.disabled === true,
        startupStillDisabled: document.getElementById('gpuStartupBtn')?.disabled === true,
      };

      // Reset to Stock: zeroes manual offsets AND keeps stockZero=true so Save/Startup-enable stay guarded
      applyGpuResetUiState(false);
      const resetState = {
        stockZeroKept: gpuState.stockZero === true,
        manualZeroed: gpuState.core === 0 && gpuState.cap === null && gpuState.mem === 0,
        saveStillDisabled: document.getElementById('gpuSaveBtn')?.disabled === true,
        startupStillDisabled: document.getElementById('gpuStartupBtn')?.disabled === true,
      };

      if (gpuState.latest && gpuState.latest.bootStartup) gpuState.latest.bootStartup.enabled = true;
      renderGpuUi();
      const onState = {
        saveDisabled: document.getElementById('gpuSaveBtn')?.disabled === true,
        startupEnabledToTurnOff: document.getElementById('gpuStartupBtn')?.disabled === false,
      };
      if (gpuState.latest && gpuState.latest.bootStartup) gpuState.latest.bootStartup.enabled = prevBoot;
      setGpuMargin(-15, false);
      const restored = {
        stockZeroCleared: gpuState.stockZero === false,
        offsetsRestored: gpuState.core === tunedCore && gpuState.mem === tunedMem,
        saveEnabled: document.getElementById('gpuSaveBtn')?.disabled === false,
        startupEnabled: document.getElementById('gpuStartupBtn')?.disabled === false,
      };
      return { offState, pauseState, resetState, onState, restored };
    })()`);
    record(
      gpuStockZeroGuard.offState.saveDisabled &&
      gpuStockZeroGuard.offState.startupDisabled &&
      gpuStockZeroGuard.offState.applyEnabled &&
      gpuStockZeroGuard.offState.resetEnabled &&
      gpuStockZeroGuard.offState.saveGuardOk &&
      gpuStockZeroGuard.offState.startupGuardOk &&
      gpuStockZeroGuard.pauseState.stockZeroKept &&
      gpuStockZeroGuard.pauseState.tunedOffsetsKept &&
      gpuStockZeroGuard.pauseState.saveStillDisabled &&
      gpuStockZeroGuard.pauseState.startupStillDisabled &&
      gpuStockZeroGuard.resetState.stockZeroKept &&
      gpuStockZeroGuard.resetState.manualZeroed &&
      gpuStockZeroGuard.resetState.saveStillDisabled &&
      gpuStockZeroGuard.resetState.startupStillDisabled &&
      gpuStockZeroGuard.onState.saveDisabled &&
      gpuStockZeroGuard.onState.startupEnabledToTurnOff &&
      gpuStockZeroGuard.restored.stockZeroCleared &&
      gpuStockZeroGuard.restored.offsetsRestored &&
      gpuStockZeroGuard.restored.saveEnabled &&
      gpuStockZeroGuard.restored.startupEnabled,
      '[GPU_TAB] Stock 0 (Pause) & Reset guard Save/Startup-enable (UI + click handlers), allow Startup-disable when ON, and preserve/restore tuned state cleanly',
      JSON.stringify(gpuStockZeroGuard)
    );

    // ------------------------------------------------------------------
    // Suite 4: Optional Static Report (ReportGenerator.ps1) Mobile Audit
    // ------------------------------------------------------------------
    if (staticReportHtml) {
      console.log('=== Web UI Audit 4: Static Offline Report Mobile Layout ===');
      for (const vp of [viewports[0], viewports[2], viewports[3]]) {
        await setViewport(cdp, vp.w, vp.h);
        await navigateAndSettle(cdp, `${baseUrl}/report`);
        const res = await cdp.evalJs(AUDIT_PAGE_FN);
        const summary = res.issues.slice(0, 6).map((x) => `${x.code}: ${x.detail}`).join(' | ');
        record(res.issueCount === 0, `[STATIC_REPORT @ ${vp.name}] Zero overflow, zero pill/table/vertical text crushes`, summary);
      }
      const repMeta = await cdp.evalJs(`(() => {
        const svg = document.querySelector('.rep-logo svg');
        const hwItems = document.querySelectorAll('.hw-spec-bar .hw-item').length;
        const emptyBios = Array.from(document.querySelectorAll('.hw-tag')).some(el => /^BIOS\s*$/i.test((el.textContent || '').trim()));
        return { hasLogoSvg: !!svg, hwItems, emptyBios };
      })()`);
      record(
        repMeta.hasLogoSvg && repMeta.hwItems >= 2 && !repMeta.emptyBios,
        '[STATIC_REPORT] Renders Undervolty SVG logo, structured hardware strip, and zero empty BIOS pills',
        JSON.stringify(repMeta)
      );
    }

    if (ssrBiosHtml) {
      console.log('=== Web UI Audit 4b: Server-Side Rendered BIOS Pocket Guide ===');
      control.mode = 'COMPLETED';
      for (const vp of [viewports[0], viewports[2]]) {
        await setViewport(cdp, vp.w, vp.h);
        await navigateAndSettle(cdp, `${baseUrl}/ssr-bios`);
        const res = await cdp.evalJs(AUDIT_PAGE_FN);
        const summary = res.issues.slice(0, 6).map((x) => `${x.code}: ${x.detail}`).join(' | ');
        record(res.issueCount === 0, `[SSR_BIOS_POCKET @ ${vp.name}] Zero overflow, zero pill/table/vertical text crushes`, summary);
      }
    }

    // ------------------------------------------------------------------
    // Suite 5: Zero Console / Runtime Errors
    // ------------------------------------------------------------------
    record(consoleErrors.length === 0, 'Zero uncaught JavaScript or console errors during audit', consoleErrors.slice(0, 5).join('; '));
  } finally {
    cdp.close();
    await browser.dispose();
    await new Promise((r) => server.close(r));
    if (lanSim) await new Promise((r) => lanSim.server.close(r));
  }

  console.log(`\nWeb UI Audit summary: ${checksRun - failures.length}/${checksRun} passed, ${failures.length} failed.`);
  if (failures.length > 0) {
    process.exit(1);
  }
}

main().catch((err) => {
  console.error('[FATAL] Web UI Audit crashed:', err);
  process.exit(2);
});

#!/usr/bin/env node
/**
 * Shift-Left Headless Browser UI & Mobile Layout Regression Audit for Undervolty USB Phone Control Center.
 *
 * Zero external dependencies — uses Node 24 built-in WebSocket + fetch + system Edge/Chrome via CDP.
 * Renders the REAL SPA HTML & SSR BIOS HTML from usb-os/app/undervolty_web.py across mobile (360, 390, 412)
 * and desktop (1280) viewports and across ALL bare-metal appliance states:
 *   IDLE, RUNNING, PAUSED, AUTO_RESUMING, LOCKDOWN, RO_USB, COMPLETED, ABORTED_BOOTLOOP, ABORTED_THERMAL, SSR_BIOS.
 *
 * Asserts:
 *   1. Zero horizontal overflow (scrollWidth <= innerWidth) — including long 16-core coMap abort reasons at 360px
 *   2. Zero visible elements clipped past viewport right edge (outside .scroll)
 *   3. Zero 1-char vertical text crushes or multi-line pill bloat
 *   4. Zero uncaught JS exceptions or console errors
 *   5. Zero layout shift (<= 1.5px) across Live -> transient failure -> sustained failure -> recovered polling;
 *      single transient failure never flashes amber "Reconnecting..."
 *   6. Exact functional visibility of #abortBanner (red, with category + abortReason), #lockdownBanner,
 *      #autoResumeBanner, #roWarnBanner, #completeHeroCard (16-core grid + engineering matrix toggle),
 *      core-scaled profile estimates, runtime/ETA, and SSR /?view=bios QR & table.
 *
 * Usage:
 *   node tests/Invoke-UsbWebUiAudit.mjs
 *   node tests/Invoke-UsbWebUiAudit.mjs --screenshots <dir> --require-browser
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
  const out = { screenshotsDir: '', requireBrowser: false, verbose: false, wslDistro: 'Ubuntu' };
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--screenshots' && argv[i + 1]) { out.screenshotsDir = path.resolve(argv[++i]); }
    else if (a === '--wsl-distro' && argv[i + 1]) { out.wslDistro = argv[++i]; }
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

function toWslPath(winPath) {
  const norm = winPath.replace(/\\/g, '/');
  const m = norm.match(/^([A-Za-z]):\/(.*)$/);
  if (!m) return norm;
  return `/mnt/${m[1].toLowerCase()}/${m[2]}`;
}

function renderRealUsbHtmlBundle(wslDistro) {
  const pyCode = [
    'import json, os, sys, tempfile',
    'sys.path.insert(0, sys.argv[1])',
    'from undervolty_web import ControlCenterContext, render_spa_html, render_ssr_bios_html',
    'from undervolty_transfer import save_atomic_fsync',
    'with tempfile.TemporaryDirectory(prefix="uv-web-audit-") as td:',
    '    cores = {}',
    '    for i in range(16):',
    '        fin = -38 if i < 8 else -26',
    '        cores[str(i)] = {"logicalCore": i, "physicalSlot": i % 8, "ccd": 0 if i < 8 else 1, "cppcPerfRank": 236 - (i % 8) * 5, "finalRecommendedCo": fin, "hardCrashes": 0}',
    '    st = {',
    '        "schemaVersion": 2, "status": "COMPLETED", "profileName": "Overnight", "bclkMhz": 100.0,',
    '        "hardware": {"cpuName": "AMD Ryzen 9 9950X3D 16-Core Processor", "mbVendor": "ASUSTeK COMPUTER INC.", "mbName": "ROG STRIX X870E-E GAMING WIFI", "physicalCores": 16, "ccds": 2, "effectiveMaxTempC": 95.0},',
    '        "pboEnvelope": {"selectedName": "BIOS_Current", "ppt": None, "fmaxMhz": 5950},',
    '        "curveShaper": {"supported": True, "tuned": True, "spec": "med:0,-6,-6"},',
    '        "cores": cores,',
    '    }',
    '    save_atomic_fsync(os.path.join(td, "state", "state.json"), json.dumps(st).encode("utf-8"))',
    '    ctx = ControlCenterContext(data_root=td, simulate=True)',
    '    spa = render_spa_html(ctx)',
    '    bios = render_ssr_bios_html(ctx)',
    '    qr_svg = (ctx.get_bios_qr_svg() or b"").decode("utf-8")',
    '    co_long = ",".join(f"{i}:{-35 if i < 8 else -24}" for i in range(16))',
    '    st_ab = dict(st, status="ABORTED_BASELINE_UNSTABLE", abortCategory="BOOTLOOP_GUARD", abortReason=f"Anti-bootloop guard stopped repeated hard crash (Phase6_LongSoak, core=None, co=-35, workload=soak_block, coMap={co_long}).")',
    '    save_atomic_fsync(os.path.join(td, "state", "state.json"), json.dumps(st_ab).encode("utf-8"))',
    '    bios_aborted = render_ssr_bios_html(ctx)',
    '    print(json.dumps({"spaHtml": spa, "ssrBiosHtml": bios, "ssrBiosAbortedHtml": bios_aborted, "qrSvg": qr_svg, "csrfToken": ctx.csrf_token}))',
  ].join('\n');

  const appDirWin = path.join(repoRoot, 'usb-os', 'app');
  const attempts = [];
  if (process.platform === 'win32') {
    attempts.push(['wsl.exe', ['-d', wslDistro, '--', 'python3', '-c', pyCode, toWslPath(appDirWin)]]);
    attempts.push(['python3', ['-c', pyCode, appDirWin]]);
    attempts.push(['python', ['-c', pyCode, appDirWin]]);
  } else {
    attempts.push(['python3', ['-c', pyCode, appDirWin]]);
    attempts.push(['python', ['-c', pyCode, appDirWin]]);
  }

  let lastErr = '';
  for (const [cmd, cmdArgs] of attempts) {
    try {
      const r = spawnSync(cmd, cmdArgs, { encoding: 'utf8', timeout: 20000, maxBuffer: 10 * 1024 * 1024 });
      if (r.status === 0 && r.stdout && r.stdout.trim().startsWith('{')) {
        return JSON.parse(r.stdout.trim());
      }
      lastErr = `${cmd}: rc=${r.status} stderr=${(r.stderr || '').slice(0, 400)}`;
    } catch (e) {
      lastErr = `${cmd}: ${e.message}`;
    }
  }
  throw new Error(`Unable to render HTML from usb-os/app/undervolty_web.py (${lastErr})`);
}

function make16CoreMap(completed) {
  const cores = {};
  for (let i = 0; i < 16; i++) {
    const isCcd0 = i < 8;
    const rough = isCcd0 ? -40 : -28;
    const knee = rough;
    const deep = isCcd0 ? -40 : -26;
    const comb = isCcd0 ? -38 : -26;
    const fin = completed ? (comb + 2) : (i < 8 ? -36 : -24);
    cores[String(i)] = {
      logicalCore: i,
      physicalSlot: i % 8,
      ccd: isCcd0 ? 0 : 1,
      ccx: isCcd0 ? 0 : 1,
      cppcPerfRank: isCcd0 ? (166 + (i * 5)) : (236 - ((i - 8) * 4)),
      roughLimit: rough,
      perfKnee: knee,
      deepIsolatedLimit: deep,
      combinedLimit: comb,
      discoveredFinalCo: fin,
      finalRecommendedCo: fin,
      hardCrashes: i === 9 ? 1 : 0,
      softErrors: i === 12 ? 1 : 0,
      smcaErrors: 0,
      lastStretchPpm: isCcd0 ? 1000000 : 999350,
      lastEffectiveMhz: isCcd0 ? 5584.2 : 5696.4,
    };
  }
  return cores;
}

function makeUsbFixtureStatus(mode, csrfToken) {
  const cores = mode === 'IDLE' ? {} : make16CoreMap(mode === 'COMPLETED' || mode === 'BENCH_AB_RUNNING');
  const isBenchAb = mode === 'BENCH_AB_RUNNING';
  const hasDiscoveredCo = ['COMPLETED', 'PAUSED', 'BENCH_AB_RUNNING'].includes(mode);
  const sampleAbSummary = ['COMPLETED', 'PAUSED', 'BENCH_AB_RUNNING'].includes(mode) ? {
    baseAllCoreOps: 1600000.0,
    finalAllCoreOps: 1673920.0,
    allCoreDeltaPct: 4.62,
    baseTempC: 79.0,
    finalTempC: 73.7,
    tempDeltaC: -5.3,
    baseEffMhz: 5350.0,
    finalEffMhz: 5508.0,
    effMhzDelta: 158.0,
    hasSingleCore: true,
    singleCoreIndex: 8,
    singleCoreCcd: 1,
    singleCoreCppc: 236,
    baseSingleCoreOps: 120000.0,
    finalSingleCoreOps: 123024.0,
    singleCoreDeltaPct: 2.52,
    baseSingleEffMhz: 5810.0,
    finalSingleEffMhz: 5920.0,
    singleEffMhzDelta: 110.0,
    baseSingleTempC: 62.0,
    finalSingleTempC: 58.6,
    singleTempDeltaC: -3.4,
    peakSingleCoreMhz: 5948.4,
    peakSingleCoreReportedMhz: 5950.0,
    peakSingleCoreIndex: 12,
    peakSingleCoreCcd: 1,
    basePeakSingleCoreMhz: 5810.0,
    peakSingleCoreDeltaMhz: 138.4,
    curveShaperSpec: 'med:0,-6,-6',
    benchmarkedUtc: '2026-12-27T08:00:00.000000Z',
  } : null;
  const base = {
    ok: true,
    timestampUtc: '2026-12-27T08:00:00.000000Z',
    appliance: 'Undervolty-USB',
    csrfToken,
    lanIp: '192.168.1.42',
    interfaces: [{ iface: 'eth0', ip: '192.168.1.42' }],
    runnerAlive: mode === 'RUNNING' || isBenchAb,
    autoResume: mode === 'AUTO_RESUMING' ? {
      active: true,
      remainingSec: 4.0,
      totalDelaySec: 5.0,
      profileName: 'Overnight',
      currentPhase: 'Phase6_LongSoak',
      percentComplete: 86.1,
      crashMarkerPresent: true,
    } : null,
    benchAb: isBenchAb ? {
      active: true,
      state: 'running',
      step: 3,
      totalSteps: 4,
      percent: 65,
      stageLabel: 'Step 3/4: Benchmarking Tuned CO + CS All-Core...',
      topCore: 8,
      csSpec: 'med:0,-6,-6',
    } : null,
    canRunBenchAb: hasDiscoveredCo && !isBenchAb,
    benchAbBlockedReason: isBenchAb
      ? 'A tuning run or benchmark is currently active.'
      : (hasDiscoveredCo ? '' : 'No verified per-core CO values yet — complete a tuning run first.'),
    abSummary: sampleAbSummary,
    usbWritable: mode !== 'RO_USB',
    uefiBiosRebootSupported: true,
    nvmeMountedCount: 0,
    kernelLockdown: mode === 'LOCKDOWN' ? 'integrity' : 'none',
    smuDevicePresent: mode !== 'LOCKDOWN',
    telemetry: { tctlC: 71.4, ccd0C: 68.0, ccd1C: 70.2, prochot: false, smcaEvents: 0 },
    hardware: {
      cpuName: 'AMD Ryzen 9 9950X3D 16-Core Processor',
      mbVendor: 'ASUSTeK COMPUTER INC.',
      mbName: 'ROG STRIX X870E-E GAMING WIFI',
      physicalCores: 16,
      ccds: 2,
      effectiveMaxTempC: 95.0,
    },
    platform: {
      scalingDriver: 'amd-pstate-epp',
      governor: 'powersave',
      epp: 'performance',
      cppcBoostUnlocked: true,
      amd3dVcacheMode: 'frequency',
      nohzFullCpus: '1-31',
      isolatedCpus: '',
    },
    physicalCores: 16,
    profileEstimates: {
      Express: { minutes: 58.0, label: '~1h' },
      Standard: { minutes: 148.0, label: '~2.5h' },
      Overnight: { minutes: 540.0, label: '~9h' },
      FullWeek: { minutes: 2160.0, label: '~1.5d' },
    },
    crashSummary: {
      totalHardCrashes: mode === 'ABORTED_BOOTLOOP' ? 2 : (mode === 'IDLE' ? 0 : 1),
      perCoreHardCrashes: mode === 'IDLE' ? 0 : (mode === 'ABORTED_BOOTLOOP' ? 0 : 1),
      allCoreHardCrashes: mode === 'ABORTED_BOOTLOOP' ? 2 : 0,
    },
    runTiming: {
      elapsedSeconds: mode === 'IDLE' ? 0 : 36034.8,
      elapsedText: mode === 'IDLE' ? '' : '10h 00m',
      estimatedRemainingMin: mode === 'COMPLETED' ? 0 : 125.0,
      etaText: mode === 'COMPLETED' ? 'Completed' : '~2h',
    },
    biosGuide: {
      vendor: 'ASUS',
      entryKey: 'Del or F2 -> F7 (Advanced Mode)',
      pboPath: 'Ai Tweaker -> Precision Boost Overdrive',
      coPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer',
      csPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper',
      expoPath: 'Ai Tweaker -> Ai Overclock Tuner -> EXPO I',
      watchdogPath: 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog -> 2.68s',
      saveKey: 'F10',
    },
    telemetryConsent: {
      hasDecision: mode === 'COMPLETED',
      optedIn: mode === 'COMPLETED',
      decidedUtc: mode === 'COMPLETED' ? '2026-12-27T07:55:00.000000Z' : '',
      source: 'USB_Appliance',
    },
    siliconLottery: mode === 'COMPLETED' ? {
      percentile: 94,
      topPercent: 6,
      tier: 'Diamond Silicon',
      sampleSize: 42,
      liveSampleCount: 42,
      cohortLabel: 'AMD Ryzen 9 9950X3D 16-Core Processor',
      source: 'live-d1-cohort',
      telemetrySyncedUtc: '2026-12-27T08:00:00.000000Z',
    } : null,
    showPreflightWizard: mode === 'IDLE',
    preflight: {
      vendor: 'ASUS',
      entryKey: 'Del or F2 -> F7 (Advanced Mode)',
      saveKey: 'F10',
      allReady: true,
      hasWarnings: false,
      hasNonZeroInitialCo: false,
      curveShaperHasNonZero: false,
      telemetryOptedIn: mode === 'COMPLETED',
      matchingSeedProfilesCount: mode === 'IDLE' ? 1 : 0,
      items: [
        {
          id: 'stock_baseline',
          title: 'Stock Curve Baseline (CO = 0, CS = 0)',
          status: 'ok',
          ready: true,
          badge: 'Ready',
          detail: 'Stock 0 baseline verified (CO = 0, CS = 0 at boot).',
          biosPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer',
        },
        {
          id: 'ddr5_expo',
          title: 'DDR5 EXPO / XMP Enabled',
          status: 'ok',
          ready: true,
          badge: 'EXPO Active',
          detail: 'EXPO / XMP detected; Phase 0 validates real gaming DDR5 stability first.',
          biosPath: 'Ai Tweaker -> Ai Overclock Tuner -> EXPO I',
        },
        {
          id: 'pbo_boost',
          title: 'PBO & +200 MHz Boost Override',
          status: 'ok',
          ready: true,
          badge: '+200 MHz (5950 MHz)',
          detail: 'Active FMax: 5950 MHz • PPT: BIOS Auto.',
          biosPath: 'Ai Tweaker -> Precision Boost Overdrive',
        },
        {
          id: 'core_watchdog',
          title: 'UEFI Core Watchdog Timer = 2.68s (Recommended Unattended Guard)',
          status: 'tip',
          ready: true,
          badge: 'Recommended',
          detail: 'Turns rare deep-CO hangs into instant unattended crash-reboot recovery.',
          biosPath: 'Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog -> 2.68s',
        },
        {
          id: 'telemetry_leaderboard',
          title: 'Anonymous Silicon Lottery Leaderboard Auto-Rank',
          status: mode === 'COMPLETED' ? 'ok' : 'info',
          ready: true,
          badge: mode === 'COMPLETED' ? 'Opted In' : 'Optional',
          detail: 'Auto-rank my CPU globally when Wi-Fi is connected (zero PII, hardware-salted SHA-256 hash only).',
          biosPath: '',
          interactive: true,
          optedIn: mode === 'COMPLETED',
        },
      ],
    },
    matchingProfiles: mode === 'IDLE' ? [
      {
        id: 'undervolty-usb-express-avg-co-31-2',
        name: 'Undervolty USB: Express (Avg CO -31.2)',
        tuningProfile: 'Express',
        bclkMhz: 100.0,
        sameBclk: true,
        recommendedSeedMode: 'deepen',
        vfShiftCo: 0,
      },
    ] : [],
    gpuStatus: {
      ok: true,
      experimental: true,
      gpuCount: 1,
      gpuRuntimeMounted: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
      gpuRunnerAlive: mode === 'GPU_RUNNING' || mode === 'GPU_COLD_INIT',
      gpuFinderAlive: mode === 'GPU_RUNNING' || mode === 'GPU_COLD_INIT',
      gpuStressInFlight: false,
      bootDiag: {
        kver: '7.0.0-56-generic',
        simMode: false,
        hasNvidiaPci: true,
        gpuRuntimeMounted: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        loadedNvidiaMods: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode) ? ['nvidia', 'nvidia_uvm', 'nvidia_modeset', 'nvidia_drm'] : [],
        kernelLockdown: 'none',
        mountError: '',
        kmodError: '',
      },
      stressCapabilities: {
        ok: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        cudaAvailable: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        tensorCoresSupported: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        vulkan3dSupported: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        rtCoresSupported: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
      },
      primaryGpu: {
        pciDeviceId: '10de:2c02',
        gpuVendor: 'NVIDIA',
        gpuName: 'NVIDIA GeForce RTX 5080',
        activeDriver: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode) ? 'nvidia' : 'nouveau',
        method: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode) ? 'nvml_clock_offset_v1_locked_cap' : 'probe_only',
        nvmlAvailable: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        liveTuningAvailable: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode),
        liveTelemetry: mode === 'GPU_RUNNING' ? {
          coreClockMhz: 2820,
          memClockMhz: 16501,
          powerDrawWatts: 294.6,
          powerLimitWatts: 360,
          tempC: 54,
          fanSpeedPct: 42,
          pstate: 0,
          gpuUtilizationPct: 99,
          coreClockOffsetMhz: 0,
          memClockOffsetMhz: 3000,
        } : (mode === 'GPU_COMPLETED' ? {
          coreClockMhz: 210,
          memClockMhz: 405,
          powerDrawWatts: 24.5,
          powerLimitWatts: 360,
          tempC: 31,
          fanSpeedPct: 30,
          pstate: 8,
          gpuUtilizationPct: 0,
          coreClockOffsetMhz: 285,
          memClockOffsetMhz: 2750,
          maxLockedClockMhz: 2820,
        } : {}),
        explanation: ['GPU_RUNNING', 'GPU_COLD_INIT', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode)
          ? 'Live NVIDIA NVML V/F offset & locked-clock API active via libnvidia-ml.so.1 — 5-Phase USB GPU Undervolt Finder ready.'
          : 'Detected NVIDIA GeForce RTX 5080 (10de:2c02, driver: nouveau) on lightweight RAM-boot image. Add gpu-runtime.sqfs for live tuning or export .uvgpu.json for 1-click Windows import.',
      },
      gpuLive: mode === 'GPU_RUNNING' ? {
        active: true,
        mode: 'finder',
        op: 'vram',
        phaseIndex: 3,
        currentPhase: 'Phase3_Gddr7BandwidthKnee',
        percentComplete: 74.5,
        stageLabel: 'Phase 3/4: Testing GDDR7 +3000 MHz (peak so far 956.9 GB/s)...',
        stepElapsedSec: 4.2,
        stepTargetSec: 6.0,
        runElapsedSec: 312.0,
        coreClockMhz: 2820,
        memClockMhz: 16501,
        powerWatts: 294.6,
        powerLimitWatts: 360,
        tempC: 54,
        fanPct: 42,
        pstate: 0,
        gpuUtilPct: 99,
        coreOffsetMhz: 0,
        memOffsetMhz: 3000,
        maxLockedClockMhz: null,
      } : null,
      gpuDiscoveryState: mode === 'GPU_RUNNING' ? {
        schemaVersion: 1,
        status: 'RUNNING',
        goalPreset: 'SweetSpot',
        tuneProfile: 'Standard',
        phaseIndex: 3,
        totalPhases: 5,
        currentPhase: 'Phase3_Gddr7BandwidthKnee',
        percentComplete: 74.5,
        stageLabel: 'Phase 3/4: Testing GDDR7 +3000 MHz (peak so far 956.9 GB/s)...',
        steps: [
          { phaseIndex: 0, coreOffsetMhz: 0, memOffsetMhz: 0, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 315.0, tempC: 58.0, vramBandwidthGbs: 910.0 },
          { phaseIndex: 1, coreOffsetMhz: 300, memOffsetMhz: 0, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 255.0, tempC: 51.0, vramBandwidthGbs: 0.0 },
          { phaseIndex: 3, coreOffsetMhz: 0, memOffsetMhz: 3000, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 295.0, tempC: 54.0, vramBandwidthGbs: 956.9 },
        ],
      } : (mode === 'GPU_ABORTED' ? {
        schemaVersion: 1,
        status: 'ABORTED',
        goalPreset: 'SweetSpot',
        tuneProfile: 'Standard',
        phaseIndex: 1,
        totalPhases: 5,
        currentPhase: 'Phase1_CoreVfSweep',
        percentComplete: 35.0,
        abortReason: 'GPU Finder terminated unexpectedly while pre-commit guard was ARMED (phase1_core_sweep: Core +330 MHz, Mem +0 MHz). Hardware reset to stock at reboot.',
        stageLabel: 'GPU Finder terminated unexpectedly while pre-commit guard was ARMED (phase1_core_sweep: Core +330 MHz, Mem +0 MHz).',
        steps: [
          { phaseIndex: 0, coreOffsetMhz: 0, memOffsetMhz: 0, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 315.0, tempC: 58.0, vramBandwidthGbs: 910.0 },
        ],
      } : (mode === 'GPU_COMPLETED' ? {
        schemaVersion: 1,
        status: 'COMPLETED',
        goalPreset: 'SweetSpot',
        tuneProfile: 'Standard',
        phaseIndex: 4,
        totalPhases: 5,
        currentPhase: 'Phase4_CombinedSoakAndAB',
        percentComplete: 100.0,
        stageLabel: 'Complete — Core +285 MHz · Cap 2820 MHz · Mem +2750 MHz · -59.9 W · +0.0% Perf · 956.9 GB/s',
        recommended: { coreClockOffsetMhz: 285, maxLockedClockMhz: 2820, memClockOffsetMhz: 2750, powerLimitWatts: 360.0 },
        tuned: { coreClockMhz: 2820, powerWatts: 255.1, tempC: 51.9, computeGflops: 79940.0, vramBandwidthGbs: 956.9 },
        delta: { voltageDeltaMv: -102.6, powerDeltaWatts: -59.9, tempDeltaC: -6.1, perfDeltaPct: 0.42, vramBandwidthDeltaPct: 5.15 },
        activeProfileFilename: 'rtx-5080-sweet-spot-undervolt-285mhz.uvgpu.json',
        steps: [
          { phaseIndex: 0, coreOffsetMhz: 0, memOffsetMhz: 0, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 315.0, tempC: 58.0, vramBandwidthGbs: 910.0 },
          { phaseIndex: 4, coreOffsetMhz: 285, memOffsetMhz: 2750, outcome: 'PASS', coreClockMhz: 2820, powerWatts: 255.1, tempC: 51.9, vramBandwidthGbs: 956.9 },
        ],
      } : null)),
      savedGpuProfiles: mode === 'GPU_COMPLETED' ? [{ filename: 'rtx-5080-sweet-spot-undervolt-285mhz.uvgpu.json' }] : [],
    },
    state: null,
    exports: {},
  };

  if (mode === 'IDLE' || mode === 'LOCKDOWN' || mode === 'GPU_RUNNING' || mode === 'GPU_COLD_INIT' || mode === 'GPU_COMPLETED' || mode === 'GPU_ABORTED') {
    return base;
  }

  const coMapLong = Array.from({ length: 16 }, (_, i) => `${i}:${i < 8 ? -35 : -24}`).join(',');
  const statusMap = {
    RUNNING: 'RUNNING',
    PAUSED: 'PAUSED',
    AUTO_RESUMING: 'RUNNING',
    RO_USB: 'RUNNING',
    COMPLETED: 'COMPLETED',
    BENCH_AB_RUNNING: 'COMPLETED',
    ABORTED_BOOTLOOP: 'ABORTED_BASELINE_UNSTABLE',
    ABORTED_THERMAL: 'ABORTED_THERMAL_LIMIT',
  };
  const abortCategoryMap = {
    ABORTED_BOOTLOOP: 'BOOTLOOP_GUARD',
    ABORTED_THERMAL: 'THERMAL_LIMIT',
  };
  const abortReasonMap = {
    ABORTED_BOOTLOOP: `Anti-bootloop guard stopped repeated hard crash (Phase6_LongSoak, core=None, co=-35, workload=soak_block, coMap=${coMapLong}).`,
    ABORTED_THERMAL: 'Thermal cap (95.0C) exceeded during Phase 6 Soak. Check cooler/pump PWM in BIOS.',
  };
  const stageMap = {
    RUNNING: 'Phase 6: Soak (1420s / 7200s clean, pulse C9)',
    PAUSED: 'Paused by user (SMU held at safe CO=0)',
    AUTO_RESUMING: 'Phase 6: Soak (66s / 7200s clean, pulse C6)',
    RO_USB: 'Phase 4: Deep Gauntlet Core 9 @ CO=-24',
    COMPLETED: 'Completed — Verified Profile Exported to USB!',
    BENCH_AB_RUNNING: 'Completed — Verified Profile Exported to USB!',
    ABORTED_BOOTLOOP: 'Aborted (BOOTLOOP_GUARD) — SMU reset to safe CO=0',
    ABORTED_THERMAL: 'Aborted (THERMAL_LIMIT) — SMU reset to safe CO=0',
  };

  const isCompletedLike = (mode === 'COMPLETED' || mode === 'BENCH_AB_RUNNING');
  base.state = {
    schemaVersion: 2,
    status: statusMap[mode] || 'RUNNING',
    profileName: 'Overnight',
    safetyBufferCo: 2,
    currentPhase: isCompletedLike ? 'Phase7_FinalBenchmarkAndReport' : 'Phase6_LongSoak',
    abortCategory: abortCategoryMap[mode] || '',
    abortReason: abortReasonMap[mode] || '',
    abSummary: sampleAbSummary,
    progress: {
      phaseIndex: isCompletedLike ? 7 : 6,
      totalPhases: 8,
      percentComplete: isCompletedLike ? 100.0 : 86.1,
      estimatedRemainingMin: isCompletedLike ? 0.0 : 125.0,
      etaText: isCompletedLike ? 'Completed' : '~2h',
      elapsedSeconds: 36034.8,
      activeStageLabel: stageMap[mode] || '',
    },
    curveShaper: isCompletedLike
      ? { supported: true, done: true, tuned: true, spec: 'med:0,-6,-6' }
      : { supported: true, done: false, tuned: false, spec: '' },
    cores,
    crashHistory: mode === 'ABORTED_BOOTLOOP' ? [
      { type: 'HARD_CRASH', phase: 'Phase6_LongSoak', core: null, offset: -35, workload: 'soak_block', coFingerprint: coMapLong },
      { type: 'HARD_CRASH', phase: 'Phase6_LongSoak', core: null, offset: -35, workload: 'soak_block', coFingerprint: coMapLong },
    ] : [],
    exports: isCompletedLike ? {
      profilePath: '/mnt/usb/undervolty/profiles/undervolty-usb-overnight.uvprofile.json',
      uv1Code: 'UV1:eJzLSM3JyVcozy_KSVEozy9KycxL1y8uSUxJLEpVyC9KLMpJTM5WAAIAAAA',
      biosQrUrl: 'https://undervolty.org/b?v=A&h=5c5c5c5c5c5c5c5c6868686868686868&t=95&cpu=9950X3D',
      biosQrSvgPath: '/mnt/usb/undervolty/exports/bios_qr.svg',
      cloudShareCode: 'UV99-50XD',
    } : {},
  };
  base.exports = base.state.exports;
  return base;
}

function startUsbFixtureServer(bundle) {
  const control = {
    mode: 'RUNNING',
    failStatusCount: 0,
    statusPollCount: 0,
    gpuStressDelayMs: 0,
    gpuStressInFlight: 0,
    gpuStressTotalCalls: 0,
    gpuStressOverlapErrors: 0,
    gpuStressFailNext: false,
  };
  const server = http.createServer((req, res) => {
    const urlObj = new URL(req.url, 'http://127.0.0.1');
    const secHeaders = {
      'X-Frame-Options': 'DENY',
      'X-Content-Type-Options': 'nosniff',
      'Cache-Control': 'no-store',
      'Content-Security-Policy': "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'",
    };
    if (urlObj.pathname === '/favicon.ico') {
      res.writeHead(204, secHeaders);
      res.end();
      return;
    }
    if (urlObj.pathname === '/' || urlObj.pathname === '/index.html') {
      const view = (urlObj.searchParams.get('view') || '').toLowerCase();
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'text/html; charset=utf-8' });
      if (view === 'bios') {
        res.end(control.mode.startsWith('ABORTED') ? bundle.ssrBiosAbortedHtml : bundle.ssrBiosHtml);
      } else {
        res.end(bundle.spaHtml);
      }
      return;
    }
    if (urlObj.pathname === '/api/export/bios_qr.svg') {
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'image/svg+xml; charset=utf-8' });
      res.end(bundle.qrSvg || '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="120"><rect width="120" height="120" fill="#fff"/></svg>');
      return;
    }
    if (urlObj.pathname === '/api/status') {
      control.statusPollCount += 1;
      if (control.failStatusCount > 0) {
        control.failStatusCount -= 1;
        res.writeHead(503, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'Simulated transient reboot' }));
        return;
      }
      const fix = makeUsbFixtureStatus(control.mode, bundle.csrfToken);
      if (fix.gpuStatus) {
        const finderAlive = Boolean(fix.gpuStatus.gpuRunnerAlive);
        const stressActive = control.gpuStressInFlight > 0 && !control.simulateStaleIdlePoll;
        fix.gpuStatus.gpuFinderAlive = finderAlive;
        fix.gpuStatus.gpuStressInFlight = stressActive;
        fix.gpuStatus.gpuRunnerAlive = finderAlive || stressActive;
      }
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(fix));
      return;
    }
    if (urlObj.pathname === '/api/telemetry/consent' && req.method === 'POST') {
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, consent: { hasDecision: true, optedIn: true, source: 'USB_Appliance' } }));
      return;
    }
    if (urlObj.pathname === '/api/gpu/status' && req.method === 'GET') {
      const fix = makeUsbFixtureStatus(control.mode, bundle.csrfToken);
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(fix.gpuStatus));
      return;
    }
    if (urlObj.pathname === '/api/gpu/export' && req.method === 'POST') {
      res.writeHead(200, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, filename: 'rtx-5080-quiet.uvgpu.json', savedGpuProfiles: [{ filename: 'rtx-5080-quiet.uvgpu.json' }] }));
      return;
    }
    if (urlObj.pathname === '/api/gpu/stress' && req.method === 'POST') {
      control.gpuStressTotalCalls += 1;
      if (control.gpuStressInFlight > 0) {
        control.gpuStressOverlapErrors += 1;
        res.writeHead(400, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'GPU_RUN_ACTIVE', message: 'Overlapping GPU stress op rejected.' }));
        return;
      }
      control.gpuStressInFlight += 1;
      const failNow = control.gpuStressFailNext;
      control.gpuStressFailNext = false;
      const finish = () => {
        control.gpuStressInFlight = Math.max(0, control.gpuStressInFlight - 1);
        if (failNow) {
          res.writeHead(500, { ...secHeaders, 'Content-Type': 'text/plain; charset=utf-8' });
          res.end('Simulated non-JSON server failure');
          return;
        }
        res.writeHead(200, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({
          ok: true,
          result: {
            passed: true,
            rtMraysPerSec: 420.5,
            metrics: { computeGflops: 78500.0, renderScoreFps: 192.0, vramBandwidthGbs: 956.9 },
          },
        }));
      };
      if (control.gpuStressDelayMs > 0) {
        setTimeout(finish, control.gpuStressDelayMs);
      } else {
        finish();
      }
      return;
    }
    res.writeHead(404, { ...secHeaders, 'Content-Type': 'application/json; charset=utf-8' });
    res.end('{"ok":false,"error":"NOT_FOUND"}');
  });

  return new Promise((resolve, reject) => {
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => resolve({ server, port: server.address().port, control }));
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
    const res = await this.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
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
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'undervolty-usb-ui-audit-'));
  const args = [
    '--headless=new',
    '--disable-gpu',
    '--window-size=1280,960',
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
    const timeout = setTimeout(() => reject(new Error(`Browser startup timed out:\n${stderrBuf}`)), 15000);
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
      reject(new Error(`Browser exited early (code=${code}):\n${stderrBuf}`));
    });
  });
  const httpBase = wsUrl.replace(/^ws:\/\//, 'http://').replace(/\/devtools\/browser\/.*$/, '');
  const targets = await (await fetch(`${httpBase}/json/list`)).json();
  const pageTarget = targets.find((t) => t.type === 'page' && t.webSocketDebuggerUrl) || targets[0];
  if (!pageTarget?.webSocketDebuggerUrl) throw new Error('Could not find CDP page target');
  return {
    pageWsUrl: pageTarget.webSocketDebuggerUrl,
    async dispose() {
      try { proc.kill(); } catch {}
      await new Promise((r) => setTimeout(r, 250));
      try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
    },
  };
}

const AUDIT_DOM_FN = `(() => {
  const issues = [];
  const vw = window.innerWidth;
  const docSw = document.documentElement.scrollWidth;
  if (docSw > vw + 1) {
    issues.push({ code: 'HORIZONTAL_OVERFLOW', detail: 'scrollWidth=' + docSw + ' > innerWidth=' + vw });
  }
  const isVisible = (el) => {
    if (!el || el.nodeType !== 1) return false;
    const cs = getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden' || Number(cs.opacity) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0.5 && r.height > 0.5;
  };
  for (const el of Array.from(document.querySelectorAll('body *'))) {
    if (!isVisible(el)) continue;
    if (el.closest('.scroll')) continue;
    const r = el.getBoundingClientRect();
    if (r.right > vw + 2) {
      issues.push({
        code: 'VIEWPORT_CLIP',
        detail: el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + ' right=' + r.right.toFixed(1) + ' > vw=' + vw + ' text=' + JSON.stringify((el.textContent || '').trim().slice(0, 50)),
      });
      if (issues.length > 30) break;
    }
  }
  for (const el of Array.from(document.querySelectorAll('.pill'))) {
    if (!isVisible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.height > 40) {
      issues.push({ code: 'PILL_WRAP', detail: (el.id || '.pill') + ' h=' + r.height.toFixed(1) + ' text=' + JSON.stringify((el.textContent || '').trim()) });
    }
  }
  for (const el of Array.from(document.querySelectorAll('p, div, span, strong, button, a, h1, h2, h3'))) {
    if (!isVisible(el)) continue;
    const directText = Array.from(el.childNodes).filter((n) => n.nodeType === 3).map((n) => n.textContent).join('').trim();
    if (directText.length < 10) continue;
    const r = el.getBoundingClientRect();
    if (r.width < 46 && r.height > 64) {
      issues.push({ code: 'VERTICAL_TEXT_CRUSH', detail: el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + ' w=' + r.width.toFixed(1) + ' h=' + r.height.toFixed(1) });
    }
  }
  return { vw, docSw, issueCount: issues.length, issues };
})()`;

async function waitMs(ms) { return new Promise((r) => setTimeout(r, ms)); }

async function setViewport(cdp, width, height) {
  await cdp.send('Emulation.clearDeviceMetricsOverride').catch(() => {});
  await cdp.send('Emulation.setDeviceMetricsOverride', {
    width,
    height,
    deviceScaleFactor: 2,
    mobile: width < 768,
    screenWidth: width,
    screenHeight: height,
    screenOrientation: height >= width ? { type: 'portraitPrimary', angle: 0 } : { type: 'landscapePrimary', angle: 90 },
  });
}

async function navigateAndPoll(cdp, url) {
  let resolveLoad;
  const loadP = new Promise((r) => { resolveLoad = r; });
  const off = cdp.on('Page.loadEventFired', () => resolveLoad(true));
  try {
    await cdp.send('Page.navigate', { url });
    await Promise.race([loadP, waitMs(5000)]);
  } finally {
    off();
  }
  await cdp.evalJs(`(async () => {
    if (typeof poll === 'function') { await poll(); }
    window.scrollTo(0, 0);
    await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
  })()`);
}

async function captureScreenshot(cdp, outPath) {
  await waitMs(40);
  const res = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true, fromSurface: true });
  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  fs.writeFileSync(outPath, Buffer.from(res.data, 'base64'));
}

async function main() {
  const args = parseArgs(process.argv);
  const browserExe = findBrowserExecutable();
  const mustHaveBrowser = args.requireBrowser || /^(1|true)$/i.test(String(process.env.CI || ''));
  if (!browserExe) {
    if (mustHaveBrowser) {
      console.error('[FAIL] No Edge/Chrome executable found (required by --require-browser / CI).');
      process.exit(2);
    }
    console.log('[SKIP] No Edge/Chrome executable found for USB Phone Web UI audit.');
    process.exit(0);
  }

  const bundle = renderRealUsbHtmlBundle(args.wslDistro);
  const { server, port, control } = await startUsbFixtureServer(bundle);
  const browser = await launchHeadlessBrowser(browserExe);
  const cdp = new CdpClient(browser.pageWsUrl);
  const failures = [];
  const consoleErrors = [];

  try {
    await cdp.connect();
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    cdp.on('Runtime.exceptionThrown', (ev) => {
      consoleErrors.push(`Exception: ${ev.exceptionDetails?.text || ''} ${ev.exceptionDetails?.exception?.description || ''}`);
    });
    cdp.on('Runtime.consoleAPICalled', (ev) => {
      if (ev.type === 'error') {
        consoleErrors.push(`console.error: ${(ev.args || []).map((a) => a.value ?? a.description ?? '').join(' ')}`);
      }
    });

    const baseUrl = `http://127.0.0.1:${port}`;
    const viewports = [
      { name: '360', w: 360, h: 780 },
      { name: '390', w: 390, h: 844 },
      { name: '412', w: 412, h: 915 },
      { name: '1280', w: 1280, h: 960 },
    ];
    const modes = ['IDLE', 'RUNNING', 'PAUSED', 'AUTO_RESUMING', 'LOCKDOWN', 'RO_USB', 'COMPLETED', 'BENCH_AB_RUNNING', 'ABORTED_BOOTLOOP', 'ABORTED_THERMAL', 'GPU_COLD_INIT', 'GPU_RUNNING', 'GPU_COMPLETED', 'GPU_ABORTED'];

    let checksPassed = 0;
    for (const vp of viewports) {
      await setViewport(cdp, vp.w, vp.h);
      for (const mode of modes) {
        // Audit all 13 states at 360px & 412px, and key states (including IDLE, COMPLETED & GPU_COMPLETED) at 390px & 1280px
        if ((vp.name === '390' || vp.name === '1280') && !['IDLE', 'RUNNING', 'COMPLETED', 'BENCH_AB_RUNNING', 'ABORTED_BOOTLOOP', 'GPU_COMPLETED'].includes(mode)) {
          continue;
        }
        control.mode = mode;
        control.failStatusCount = 0;
        await navigateAndPoll(cdp, `${baseUrl}/`);
        const domRes = await cdp.evalJs(AUDIT_DOM_FN);
        if (domRes.issueCount > 0) {
          failures.push(`[${mode}@${vp.name}] Layout issues: ${JSON.stringify(domRes.issues)}`);
        } else {
          checksPassed++;
        }

        // Functional state assertions
        const vis = await cdp.evalJs(`(() => {
          const shown = (id) => {
            const el = document.getElementById(id);
            if (!el) return false;
            const cs = getComputedStyle(el);
            return cs.display !== 'none' && cs.visibility !== 'hidden' && el.getBoundingClientRect().height > 1;
          };
          return {
            abortShown: shown('abortBanner'),
            abortTitle: (document.getElementById('abortBannerTitle')?.textContent || '').trim(),
            abortReason: (document.getElementById('abortBannerReason')?.textContent || '').trim(),
            statusText: (document.getElementById('statusPill')?.textContent || '').trim(),
            statusClass: document.getElementById('statusPill')?.className || '',
            lockdownShown: shown('lockdownBanner'),
            autoResumeShown: shown('autoResumeBanner'),
            roShown: shown('roWarnBanner'),
            heroShown: shown('completeHeroCard'),
            heroAbShown: shown('heroAbWrap'),
            heroAbTiles: document.querySelectorAll('#heroAbGrid .ab-tile').length,
            heroAbText: (document.getElementById('heroAbGrid')?.textContent || '').trim(),
            standaloneAbShown: shown('standaloneAbCard'),
            benchAbLiveShown: shown('benchAbLiveCard'),
            benchAbLiveTitle: (document.getElementById('benchAbLiveTitle')?.textContent || '').trim(),
            btnBenchAbGuarded: document.getElementById('btnBenchAb')?.classList?.contains('guarded') || false,
            btnBenchAbDisabled: Boolean(document.getElementById('btnBenchAb')?.disabled),
            tileCount: document.querySelectorAll('#finalCoGrid .co-tile').length,
            matrixHidden: getComputedStyle(document.getElementById('engMatrixWrap')).display === 'none',
            runTimeText: (document.getElementById('runTimeLine')?.textContent || '').trim(),
            profOpt0: document.getElementById('profSel')?.options?.[0]?.textContent || '',
            preflightShown: shown('preflightCard'),
            preflightCount: document.querySelectorAll('#preflightList .pf-item').length,
            preflightText: (document.getElementById('preflightCard')?.textContent || '').trim(),
            hasTelemetryToggle: Boolean(document.getElementById('preflightTelemetryToggle')),
            seedSelShown: shown('seedSel'),
            gpuLabShown: shown('gpuLabCard'),
            gpuLabBodyShown: shown('gpuLabBody'),
            gpuRunBoxShown: shown('gpuRunBox'),
            gpuAbGridShown: shown('gpuAbGrid'),
            gpuLiveKpisCount: document.querySelectorAll('#gpuLiveKpis .ab-tile').length,
            gpuPhaseChipsCount: document.querySelectorAll('#gpuPhaseChips .phase-chip').length,
            gpuRunStatusText: (document.getElementById('gpuRunStatusPill')?.textContent || '').trim(),
            gpuRunStatusCls: document.getElementById('gpuRunStatusPill')?.className || '',
            gpuStageText: (document.getElementById('gpuStageLabel')?.textContent || '').trim(),
            gpuTabText: (document.getElementById('tabGpuView')?.textContent || '').trim(),
            lotteryShown: shown('lotteryBanner'),
            lotteryText: (document.getElementById('lotteryBanner')?.textContent || '').trim(),
            heroText: (document.getElementById('completeHeroCard')?.textContent || '').trim(),
          };
        })()`);

        if (mode === 'ABORTED_BOOTLOOP') {
          if (!vis.abortShown || !vis.abortTitle.includes('BOOTLOOP_GUARD') || !vis.abortReason.includes('coMap=0:-35') || !vis.statusClass.includes('bad') || vis.heroShown || vis.runTimeText.includes('Remaining:') || !vis.btnBenchAbGuarded) {
            failures.push(`[${mode}@${vp.name}] Abort banner/status/AB-guard mismatch: ${JSON.stringify(vis)}`);
          } else {
            checksPassed++;
          }
        } else if (mode === 'ABORTED_THERMAL') {
          if (!vis.abortShown || !vis.abortTitle.includes('THERMAL_LIMIT') || !vis.abortReason.includes('95.0C') || !vis.statusClass.includes('bad') || vis.runTimeText.includes('Remaining:')) {
            failures.push(`[${mode}@${vp.name}] Thermal abort banner mismatch: ${JSON.stringify(vis)}`);
          } else {
            checksPassed++;
          }
        } else {
          if (vis.abortShown) {
            failures.push(`[${mode}@${vp.name}] #abortBanner MUST be hidden for non-aborted state!`);
          }
          if (mode === 'LOCKDOWN' && !vis.lockdownShown) failures.push(`[${mode}@${vp.name}] #lockdownBanner not visible`);
          if (mode === 'AUTO_RESUMING' && !vis.autoResumeShown) failures.push(`[${mode}@${vp.name}] #autoResumeBanner not visible`);
          if (mode === 'RO_USB' && !vis.roShown) failures.push(`[${mode}@${vp.name}] #roWarnBanner not visible`);
          if (mode === 'IDLE') {
            if (!vis.profOpt0.includes('16C') || !vis.runTimeText.includes('16 cores') || !vis.btnBenchAbGuarded) {
              failures.push(`[${mode}@${vp.name}] Missing core-scaled 16C estimate or guarded A/B button: ${JSON.stringify(vis)}`);
            }
            if (!vis.preflightShown || vis.preflightCount !== 5 || !vis.hasTelemetryToggle || !vis.preflightText.includes('2.68s') || !vis.seedSelShown || !vis.gpuLabShown || vis.gpuLabBodyShown) {
              failures.push(`[${mode}@${vp.name}] Pre-Flight Wizard / Telemetry Opt-In / Seed / GPU Lab check failed: ${JSON.stringify(vis)}`);
            }
            // Expand collapsible GPU Lab card and verify ZERO horizontal overflow even when open at 360px/412px!
            if (vp.name === '360' || vp.name === '412') {
              await cdp.evalJs(`document.getElementById('btnToggleGpuLab').click()`);
              const domGpuOpen = await cdp.evalJs(AUDIT_DOM_FN);
              if (domGpuOpen.issueCount > 0) {
                failures.push(`[${mode}@${vp.name}:GPU_LAB_OPEN] Layout issues: ${JSON.stringify(domGpuOpen.issues)}`);
              }
              await cdp.evalJs(`document.getElementById('btnToggleGpuLab').click()`);
            }
            if (vp.name === '412') {
              await cdp.evalJs(`document.getElementById('btnBenchAb').click()`);
              const guardMsg = await cdp.evalJs(`(document.getElementById('msgLine')?.textContent || '').trim()`);
              if (!guardMsg.toLowerCase().includes('tuning run') && !guardMsg.toLowerCase().includes('co values')) {
                failures.push(`[IDLE@412] Clicking guarded #btnBenchAb did not display clear message: ${JSON.stringify(guardMsg)}`);
              }
            }
          } else if (mode === 'GPU_COLD_INIT') {
            if (!vis.gpuLabShown || !vis.gpuLabBodyShown || !vis.gpuRunBoxShown || vis.gpuRunStatusText !== 'RUNNING' || !vis.gpuRunStatusCls.includes('ok') || vis.gpuLiveKpisCount !== 4 || vis.gpuPhaseChipsCount !== 5 || !vis.gpuTabText.includes('GPU')) {
              failures.push(`[${mode}@${vp.name}] Cold-init GPU Finder immediate RUNNING state failed: ${JSON.stringify(vis)}`);
            }
          } else if (mode === 'GPU_RUNNING') {
            if (!vis.gpuLabShown || !vis.gpuLabBodyShown || !vis.gpuRunBoxShown || vis.gpuRunStatusText !== 'RUNNING' || !vis.gpuStageText.includes('GDDR7') || vis.gpuLiveKpisCount !== 4 || vis.gpuPhaseChipsCount !== 5 || !vis.gpuTabText.includes('75%')) {
              failures.push(`[${mode}@${vp.name}] Live GPU Finder state check failed: ${JSON.stringify(vis)}`);
            }
          } else if (mode === 'GPU_ABORTED') {
            const abChk = await cdp.evalJs(`({
              abortShown: getComputedStyle(document.getElementById('gpuAbortBox')).display !== 'none',
              abortText: (document.getElementById('gpuAbortBox')?.textContent || '').trim(),
              startVisible: getComputedStyle(document.getElementById('btnStartGpuFinder')).display !== 'none',
              stressDisabled: Boolean(document.getElementById('btnGpuStressComb')?.disabled),
            })`);
            if (!vis.gpuLabShown || !vis.gpuLabBodyShown || !abChk.abortShown || !abChk.abortText.includes('+330 MHz') || !abChk.startVisible || abChk.stressDisabled) {
              failures.push(`[${mode}@${vp.name}] Reconciled GPU_ABORTED state check failed: ${JSON.stringify({ vis, abChk })}`);
            }
          } else if (mode === 'GPU_COMPLETED') {
            if (!vis.gpuLabShown) {
              failures.push(`[${mode}@${vp.name}] #gpuLabCard must be visible on GPU_COMPLETED`);
            }
            // Open GPU lab and verify 4-tile GPU A/B summary & step table render with ZERO overflow!
            await cdp.evalJs(`if (getComputedStyle(document.getElementById('gpuLabBody')).display === 'none') document.getElementById('btnToggleGpuLab').click()`);
            const domGpuDone = await cdp.evalJs(AUDIT_DOM_FN);
            const gpuDoneCheck = await cdp.evalJs(`({
              abTiles: document.querySelectorAll('#gpuAbGrid .ab-tile').length,
              stepRows: document.querySelectorAll('#gpuStepRows tr').length,
              status: (document.getElementById('gpuRunStatusPill')?.textContent || '').trim(),
            })`);
            if (domGpuDone.issueCount > 0 || gpuDoneCheck.abTiles !== 4 || gpuDoneCheck.stepRows < 2 || gpuDoneCheck.status !== 'COMPLETED') {
              failures.push(`[${mode}@${vp.name}:GPU_DONE_OPEN] Issues=${JSON.stringify(domGpuDone.issues)} check=${JSON.stringify(gpuDoneCheck)}`);
            }
          } else {
            if (vis.preflightShown) {
              failures.push(`[${mode}@${vp.name}] #preflightCard MUST be auto-skipped/hidden on non-IDLE state!`);
            }
          }
          if (!['IDLE', 'COMPLETED', 'GPU_COLD_INIT', 'GPU_RUNNING', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode) && vis.gpuLabShown) {
            failures.push(`[${mode}@${vp.name}] #gpuLabCard MUST be hidden on non-IDLE/non-COMPLETED/non-GPU state!`);
          }
          if (mode === 'PAUSED' && !vis.standaloneAbShown) {
            failures.push(`[${mode}@${vp.name}] #standaloneAbCard must show Stock vs Tuned comparison when paused with abSummary`);
          }
          if (mode === 'BENCH_AB_RUNNING') {
            if (!vis.benchAbLiveShown || !vis.benchAbLiveTitle.includes('Step 3/4') || !vis.btnBenchAbDisabled) {
              failures.push(`[${mode}@${vp.name}] Live A/B benchmark banner/button mismatch: ${JSON.stringify(vis)}`);
            }
          }
          if (mode === 'COMPLETED') {
            if (!vis.heroShown || !vis.heroAbShown || vis.heroAbTiles !== 4 || !vis.heroAbText.includes('+4.62%') || !vis.heroAbText.includes('+158 MHz') || !vis.heroAbText.includes('-5.3°C') || !vis.heroAbText.includes('C8') || !/Peak 5,?948 MHz \(C12\)/.test(vis.heroAbText) || vis.tileCount !== 16 || !vis.matrixHidden || !vis.lotteryShown || !vis.lotteryText.includes('Live Global Cohort (42 chips)') || !vis.lotteryText.includes('Diamond Silicon') || !vis.heroText.includes('Option 1') || !vis.heroText.includes('Option 2') || !vis.gpuLabShown) {
              failures.push(`[${mode}@${vp.name}] Completed hero / Option 1 vs 2 / Live Lottery badge / 4-tile A/B / 16 tiles check failed: ${JSON.stringify(vis)}`);
            }
            // Verify Show/Hide Engineering Details button actually expands matrix cleanly
            if (vp.name === '412') {
              await cdp.evalJs(`document.getElementById('btnToggleMatrix').click()`);
              const afterToggle = await cdp.evalJs(`getComputedStyle(document.getElementById('engMatrixWrap')).display !== 'none'`);
              if (!afterToggle) failures.push('[COMPLETED@412] Clicking Show Engineering Details did not expand matrix');
              await cdp.evalJs(`document.getElementById('btnToggleMatrix').click()`);
            }
          }
          checksPassed++;
        }

        // Optional screenshots for visual inspection
        if (args.screenshotsDir) {
          if (vp.name === '360' && ['IDLE', 'ABORTED_BOOTLOOP', 'COMPLETED', 'BENCH_AB_RUNNING', 'GPU_RUNNING', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode)) {
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `usb-${mode.toLowerCase()}-360.png`));
          } else if (vp.name === '412' && ['IDLE', 'RUNNING', 'COMPLETED', 'BENCH_AB_RUNNING', 'ABORTED_BOOTLOOP', 'ABORTED_THERMAL', 'LOCKDOWN', 'GPU_COLD_INIT', 'GPU_RUNNING', 'GPU_COMPLETED', 'GPU_ABORTED'].includes(mode)) {
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `usb-${mode.toLowerCase()}-412.png`));
          } else if (vp.name === '1280' && ['IDLE', 'ABORTED_BOOTLOOP', 'COMPLETED', 'GPU_COMPLETED'].includes(mode)) {
            await captureScreenshot(cdp, path.join(args.screenshotsDir, `usb-${mode.toLowerCase()}-1280.png`));
          }
        }
      }

      // Anti-flicker & zero-layout-shift poll transition test on 412px mobile
      if (vp.name === '412') {
        control.mode = 'RUNNING';
        control.failStatusCount = 0;
        await navigateAndPoll(cdp, `${baseUrl}/`);
        const snap = () => cdp.evalJs(`(() => {
          const sp = document.getElementById('syncPill');
          const r = sp.getBoundingClientRect();
          const hr = document.querySelector('header').getBoundingClientRect();
          return { text: sp.textContent.trim(), cls: sp.className, x: r.x, y: r.y, w: r.width, h: r.height, hh: hr.height };
        })()`);
        const s0 = await snap();

        // 1 transient failure MUST NOT flash amber Reconnecting...
        control.failStatusCount = 1;
        await cdp.evalJs(`poll()`);
        const s1 = await snap();
        if (s1.cls.includes('warn') || s1.text.includes('Reconnecting')) {
          failures.push(`[ANTI_FLICKER@412] Single transient poll failure flashed warning pill: ${JSON.stringify(s1)}`);
        }

        // 2nd consecutive failure -> Reconnecting... with zero layout shift (<= 1.5px)
        control.failStatusCount = 1;
        await cdp.evalJs(`poll()`);
        const s2 = await snap();
        if (!s2.cls.includes('warn') || !s2.text.includes('Reconnecting')) {
          failures.push(`[ANTI_FLICKER@412] 2nd consecutive poll failure did not show Reconnecting...: ${JSON.stringify(s2)}`);
        }

        // Recovery -> Live with zero layout shift
        control.failStatusCount = 0;
        await cdp.evalJs(`poll()`);
        const s3 = await snap();
        for (const [lbl, s] of [['fail1', s1], ['fail2', s2], ['recover', s3]]) {
          const dx = Math.abs(s.x - s0.x);
          const dy = Math.abs(s.y - s0.y);
          const dh = Math.abs(s.hh - s0.hh);
          if (dx > 1.5 || dy > 1.5 || dh > 1.5) {
            failures.push(`[LAYOUT_SHIFT@412:${lbl}] syncPill/header shifted (dx=${dx.toFixed(1)}, dy=${dy.toFixed(1)}, dh=${dh.toFixed(1)})`);
          }
        }
        checksPassed++;

        // Targeted GPU Stress double-tap guard, real-server status parity & poll-refresh audit on 412px mobile
        control.mode = 'GPU_COMPLETED';
        control.failStatusCount = 0;
        control.gpuStressDelayMs = 260;
        control.gpuStressTotalCalls = 0;
        control.gpuStressOverlapErrors = 0;
        control.gpuStressFailNext = false;
        control.simulateStaleIdlePoll = false;
        await navigateAndPoll(cdp, `${baseUrl}/`);
        await cdp.evalJs(`if (getComputedStyle(document.getElementById('gpuLabBody')).display === 'none') document.getElementById('btnToggleGpuLab').click()`);
        const pollsBefore = control.statusPollCount;
        await cdp.evalJs(`document.getElementById('btnGpuStressComb').click()`);
        await waitMs(40);
        const readGpuBtnState = () => cdp.evalJs(`({
          combDisabled: Boolean(document.getElementById('btnGpuStressComb')?.disabled),
          transDisabled: Boolean(document.getElementById('btnGpuStressTrans')?.disabled),
          vramDisabled: Boolean(document.getElementById('btnGpuStressVram')?.disabled),
          startDisabled: Boolean(document.getElementById('btnStartGpuFinder')?.disabled),
          startHidden: getComputedStyle(document.getElementById('btnStartGpuFinder')).display === 'none',
          stopHidden: getComputedStyle(document.getElementById('btnStopGpuFinder')).display === 'none',
          resetDisabled: Boolean(document.getElementById('btnResetGpuStock')?.disabled),
          msg: (document.getElementById('gpuStressMsg')?.textContent || '').trim(),
        })`);
        const midState = await readGpuBtnState();
        if (!midState.combDisabled || !midState.transDisabled || !midState.vramDisabled || !midState.startDisabled || !midState.resetDisabled || midState.startHidden || !midState.stopHidden) {
          failures.push(`[GPU_STRESS_LOCK@412] Buttons/visibility mismatch while in flight: ${JSON.stringify(midState)}`);
        }
        // 1. Overlapping poll() with REAL server payload (gpuRunnerAlive=true, gpuFinderAlive=false, gpuStressInFlight=true)
        //    MUST keep all controls disabled AND MUST NOT flash red Stop GPU Finder button!
        await cdp.evalJs(`poll()`);
        const afterRealMidPoll = await readGpuBtnState();
        if (!afterRealMidPoll.combDisabled || !afterRealMidPoll.transDisabled || !afterRealMidPoll.vramDisabled || !afterRealMidPoll.startDisabled || !afterRealMidPoll.resetDisabled || afterRealMidPoll.startHidden || !afterRealMidPoll.stopHidden) {
          failures.push(`[GPU_STRESS_LOCK@412] Real mid-flight poll broke button lock or flashed Stop GPU Finder: ${JSON.stringify(afterRealMidPoll)}`);
        }
        // 2. A stale overlapping poll() returning gpuRunnerAlive=false MUST NOT re-enable the buttons while in flight!
        control.simulateStaleIdlePoll = true;
        await cdp.evalJs(`poll()`);
        control.simulateStaleIdlePoll = false;
        const afterStaleMidPoll = await readGpuBtnState();
        if (!afterStaleMidPoll.combDisabled || !afterStaleMidPoll.transDisabled || !afterStaleMidPoll.vramDisabled || !afterStaleMidPoll.startDisabled || !afterStaleMidPoll.resetDisabled) {
          failures.push(`[GPU_STRESS_LOCK@412] Stale poll() re-enabled buttons mid-flight: ${JSON.stringify(afterStaleMidPoll)}`);
        }
        // Attempt double-tap clicks + direct re-entry while in flight
        await cdp.evalJs(`(() => {
          document.getElementById('btnGpuStressComb').click();
          document.getElementById('btnGpuStressTrans').click();
          document.getElementById('btnGpuStressVram').click();
          runGpuStressOp('vram');
        })()`);
        await waitMs(380);
        const postState = await readGpuBtnState();
        if (
          postState.combDisabled || postState.transDisabled || postState.vramDisabled ||
          postState.startDisabled || postState.resetDisabled || postState.startHidden || !postState.stopHidden ||
          control.gpuStressTotalCalls !== 1 || control.gpuStressOverlapErrors !== 0 ||
          !postState.msg.includes('COMBINED PASS') || postState.msg.includes('GPU_RUN_ACTIVE') ||
          control.statusPollCount <= pollsBefore + 2
        ) {
          failures.push(`[GPU_STRESS_LOCK@412] Post-completion state mismatch: post=${JSON.stringify(postState)} calls=${control.gpuStressTotalCalls} overlaps=${control.gpuStressOverlapErrors} polls=${control.statusPollCount - pollsBefore}`);
        }
        // Error path: non-JSON failure + transient /api/status 503 during post-poll MUST still re-enable buttons cleanly via finally
        control.gpuStressDelayMs = 40;
        control.gpuStressFailNext = true;
        control.failStatusCount = 1;
        await cdp.evalJs(`document.getElementById('btnGpuStressVram').click()`);
        await waitMs(180);
        const errPostState = await readGpuBtnState();
        if (errPostState.combDisabled || errPostState.transDisabled || errPostState.vramDisabled || errPostState.startDisabled || errPostState.resetDisabled || !errPostState.msg.includes('failed')) {
          failures.push(`[GPU_STRESS_LOCK@412:ERROR_PATH] Buttons not cleanly re-enabled after fetch+poll error: ${JSON.stringify(errPostState)}`);
        }
        control.failStatusCount = 0;
        control.gpuStressDelayMs = 0;
        checksPassed++;

        // Dedicated Top-Bar GPU Tuning View (/?view=gpu & tab click) audit across 412px mobile
        control.mode = 'GPU_RUNNING';
        await navigateAndPoll(cdp, `${baseUrl}/?view=gpu`);
        const domGpuView412 = await cdp.evalJs(AUDIT_DOM_FN);
        const gpuViewChk = await cdp.evalJs(`({
          hasViewGpu: document.getElementById('appWrap')?.classList?.contains('view-gpu') || false,
          cpuCardHidden: getComputedStyle(document.getElementById('cpuStatusCard')).display === 'none',
          gpuCardShown: getComputedStyle(document.getElementById('gpuLabCard')).display !== 'none',
          gpuBodyShown: getComputedStyle(document.getElementById('gpuLabBody')).display !== 'none',
          liveKpis: document.querySelectorAll('#gpuLiveKpis .ab-tile').length,
          liveKpiText: (document.getElementById('gpuLiveKpis')?.textContent || '').trim(),
          phaseChips: document.querySelectorAll('#gpuPhaseChips .phase-chip').length,
        })`);
        if (
          domGpuView412.issueCount > 0 || !gpuViewChk.hasViewGpu || !gpuViewChk.cpuCardHidden ||
          !gpuViewChk.gpuCardShown || !gpuViewChk.gpuBodyShown || gpuViewChk.liveKpis !== 4 ||
          !gpuViewChk.liveKpiText.includes('295 W') || gpuViewChk.phaseChips !== 5
        ) {
          failures.push(`[GPU_VIEW@412] Issues=${JSON.stringify(domGpuView412.issues)} check=${JSON.stringify(gpuViewChk)}`);
        } else {
          checksPassed++;
        }
        if (args.screenshotsDir) {
          await captureScreenshot(cdp, path.join(args.screenshotsDir, 'usb-gpu-view-running-412.png'));
        }
        // Switch back to CPU Tuning via top tab click
        await cdp.evalJs(`document.getElementById('tabCpuView').click()`);
        const backCpu = await cdp.evalJs(`!document.getElementById('appWrap').classList.contains('view-gpu') && getComputedStyle(document.getElementById('cpuStatusCard')).display !== 'none'`);
        if (!backCpu) {
          failures.push('[GPU_VIEW@412] Clicking #tabCpuView did not return to CPU view');
        } else {
          checksPassed++;
        }
      }
      if (vp.name === '1280' && args.screenshotsDir) {
        control.mode = 'GPU_RUNNING';
        await navigateAndPoll(cdp, `${baseUrl}/?view=gpu`);
        const domGpuView1280 = await cdp.evalJs(AUDIT_DOM_FN);
        if (domGpuView1280.issueCount > 0) {
          failures.push(`[GPU_VIEW@1280] Layout issues: ${JSON.stringify(domGpuView1280.issues)}`);
        } else {
          checksPassed++;
        }
        await captureScreenshot(cdp, path.join(args.screenshotsDir, 'usb-gpu-view-running-1280.png'));
      }
    }

    // Audit SSR /?view=bios (COMPLETED AND ABORTED) across 360px & 412px mobile
    for (const vp of [{ name: '360', w: 360, h: 780 }, { name: '412', w: 412, h: 915 }]) {
      await setViewport(cdp, vp.w, vp.h);

      control.mode = 'COMPLETED';
      await navigateAndPoll(cdp, `${baseUrl}/?view=bios`);
      const domBios = await cdp.evalJs(AUDIT_DOM_FN);
      const biosInfo = await cdp.evalJs(`(() => ({
        hasSvg: !!document.querySelector('svg'),
        hasAbortBanner: !!document.getElementById('ssrAbortBanner'),
        rows: document.querySelectorAll('tbody tr').length,
        title: document.querySelector('h1')?.textContent || '',
      }))()`);
      if (domBios.issueCount > 0 || !biosInfo.hasSvg || biosInfo.hasAbortBanner || biosInfo.rows !== 16 || !biosInfo.title.includes('ASUS')) {
        failures.push(`[SSR_BIOS@${vp.name}] Issues=${JSON.stringify(domBios.issues)} info=${JSON.stringify(biosInfo)}`);
      } else {
        checksPassed++;
      }
      if (args.screenshotsDir && vp.name === '412') {
        await captureScreenshot(cdp, path.join(args.screenshotsDir, 'usb-ssr-bios-412.png'));
      }

      // Aborted SSR BIOS MUST display red #ssrAbortBanner with 0 overflow AND suppress scannable QR SVG!
      control.mode = 'ABORTED_BOOTLOOP';
      await navigateAndPoll(cdp, `${baseUrl}/?view=bios`);
      const domBiosAb = await cdp.evalJs(AUDIT_DOM_FN);
      const biosAbInfo = await cdp.evalJs(`(() => ({
        hasSvg: !!document.querySelector('svg'),
        hasAbortBanner: !!document.getElementById('ssrAbortBanner'),
        abortText: (document.getElementById('ssrAbortBanner')?.textContent || '').trim(),
      }))()`);
      if (domBiosAb.issueCount > 0 || biosAbInfo.hasSvg || !biosAbInfo.hasAbortBanner || !biosAbInfo.abortText.includes('BOOTLOOP_GUARD')) {
        failures.push(`[SSR_BIOS_ABORTED@${vp.name}] Issues=${JSON.stringify(domBiosAb.issues)} info=${JSON.stringify(biosAbInfo)}`);
      } else {
        checksPassed++;
      }
    }

    if (consoleErrors.length > 0) {
      failures.push(`Uncaught JS / console errors: ${JSON.stringify(consoleErrors)}`);
    }

    if (failures.length > 0) {
      console.error(`\n[FAIL] Undervolty USB Phone Web UI Audit failed (${failures.length} failure(s)):`);
      for (const f of failures) console.error('  - ' + f);
      process.exit(1);
    }

    console.log(`[PASS] Undervolty USB Phone Web UI & Mobile Shift-Left Audit passed (${checksPassed} checks, 0 overflow/clip/crush/flicker/console errors)!`);
  } finally {
    cdp.close();
    await browser.dispose();
    server.close();
  }
}

main().catch((err) => {
  console.error('[FATAL] Invoke-UsbWebUiAudit.mjs:', err);
  process.exit(1);
});

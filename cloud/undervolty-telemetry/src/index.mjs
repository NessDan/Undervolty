// Undervolty Anonymous Telemetry & Silicon Lottery Percentile Worker (Cloudflare Workers + D1)
// Zero client IP logging, zero PII storage, strict schema validation & sanitization.

import { renderPublicStatsHtml } from './statsPage.mjs';
import { renderBiosCheatSheetHtml } from './biosPage.mjs';

const ALLOWED_PROFILES = new Set(['Express', 'Standard', 'Overnight', 'FullWeek', 'Quick']);
const PROFILE_DEPTH = { Express: 1, Quick: 2, Standard: 2, Overnight: 3, FullWeek: 4 };
const MAX_PAYLOAD_BYTES = 32768;
const MAX_VAULT_PAYLOAD_BYTES = 24576;
const MAX_VAULT_CONTROL_BYTES = 4096;
const MAX_VAULT_PROFILES = 15;
const VAULT_HASH_RE = /^[0-9a-f]{64}$/;
const PROFILE_SLUG_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const NO_STORE_HEADERS = { 'Cache-Control': 'no-store' };

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
  'X-Content-Type-Options': 'nosniff',
};

function jsonResponse(body, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ...CORS_HEADERS,
      ...extraHeaders,
    },
  });
}

function sanitizeStr(val, maxLen = 120) {
  if (val === null || val === undefined || typeof val === 'object') return null;
  let s = String(val).replace(/[\u0000-\u001f\u007f]/g, ' ').trim();
  if (!s) return null;
  // Defensive strip of any accidental local filesystem paths (Windows drive, UNC, macOS/Linux home)
  s = s.replace(/(?<![A-Za-z0-9_])[A-Za-z]:[\\/][^\s"'<>|)]+/g, '[redacted]')
       .replace(/(?<![A-Za-z0-9_])\\\\[^\s"'<>|)]+/g, '[redacted]')
       .replace(/(?<![A-Za-z0-9_])\/(Users|home)\/[^\s"'<>|)]+/gi, '[redacted]');
  if (s.length > maxLen) s = s.slice(0, maxLen);
  return s;
}

function toFiniteNum(val) {
  if (val === null || val === undefined || val === '' || typeof val === 'boolean' || typeof val === 'object') return null;
  if (typeof val === 'string' && val.trim() === '') return null;
  const n = Number(val);
  return Number.isFinite(n) ? n : null;
}

function safeJsonParseObject(raw) {
  try {
    const parsed = JSON.parse(raw || '{}');
    return (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) ? parsed : {};
  } catch {
    return {};
  }
}

async function readJsonObjectBody(request, maxBytes, extraHeaders = {}) {
  const rawLen = request.headers.get('content-length');
  if (rawLen !== null && rawLen !== '') {
    const contentLength = Number(rawLen);
    if (Number.isFinite(contentLength) && contentLength > maxBytes) {
      return {
        errorResponse: jsonResponse({ ok: false, error: `Payload exceeds ${maxBytes} byte limit.` }, 413, extraHeaders),
      };
    }
  }

  let rawText;
  try {
    rawText = await request.text();
  } catch {
    return {
      errorResponse: jsonResponse({ ok: false, error: 'Unable to read request body.' }, 400, extraHeaders),
    };
  }

  if (!rawText) {
    return {
      errorResponse: jsonResponse({ ok: false, error: 'Request body is required.' }, 400, extraHeaders),
    };
  }

  const byteLength = new TextEncoder().encode(rawText).byteLength;
  if (byteLength > maxBytes) {
    return {
      errorResponse: jsonResponse({ ok: false, error: `Payload exceeds ${maxBytes} byte limit.` }, 413, extraHeaders),
    };
  }

  let body;
  try {
    body = JSON.parse(rawText);
  } catch {
    return {
      errorResponse: jsonResponse({ ok: false, error: 'Invalid JSON body.' }, 400, extraHeaders),
    };
  }

  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return {
      errorResponse: jsonResponse({ ok: false, error: 'JSON object body is required.' }, 400, extraHeaders),
    };
  }

  return { body };
}

function finiteNums(rows, getter) {
  const out = [];
  for (const r of rows) {
    const n = toFiniteNum(getter(r));
    if (n !== null) out.push(n);
  }
  return out;
}

function clampNum(val, min, max, isInt = false) {
  const n = toFiniteNum(val);
  if (n === null) return null;
  const clamped = Math.max(min, Math.min(max, n));
  return isInt ? Math.round(clamped) : Math.round(clamped * 1000) / 1000;
}

function clampPositiveOptional(val, min, max, isInt = false) {
  const n = toFiniteNum(val);
  if (n === null || n <= 0) return null;
  const clamped = Math.max(min, Math.min(max, n));
  return isInt ? Math.round(clamped) : Math.round(clamped * 1000) / 1000;
}

function parseIntInRange(val, min, max) {
  const n = toFiniteNum(val);
  if (n === null || n < min || n > max) return null;
  return Math.round(n);
}

function erf(x) {
  const sign = x < 0 ? -1 : 1;
  const ax = Math.abs(x);
  const t = 1.0 / (1.0 + 0.3275911 * ax);
  const y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * Math.exp(-ax * ax);
  return sign * y;
}

function normalCdf(z) {
  return 0.5 * (1.0 + erf(z / Math.SQRT2));
}

function getAm5Prior(archGen, isX3d) {
  const isZen5 = String(archGen || '').toLowerCase().includes('zen5');
  if (isZen5 && isX3d) return { mean: -21.5, sd: 6.0, label: 'Zen 5 X3D Reference Cohort' };
  if (isZen5) return { mean: -23.5, sd: 6.5, label: 'Zen 5 AM5 Reference Cohort' };
  if (isX3d) return { mean: -22.0, sd: 6.0, label: 'Zen 4 X3D Reference Cohort' };
  return { mean: -24.5, sd: 6.5, label: 'Zen 4 AM5 Reference Cohort' };
}

function percentileFromSortedAsc(sorted, p) {
  if (!sorted.length) return null;
  if (sorted.length === 1) return sorted[0];
  const idx = (p / 100) * (sorted.length - 1);
  const lo = Math.floor(idx);
  const hi = Math.ceil(idx);
  if (lo === hi) return sorted[lo];
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (idx - lo);
}

function assignTier(percentile) {
  if (percentile >= 92) return 'Diamond Silicon';
  if (percentile >= 75) return 'Gold Silicon';
  if (percentile >= 45) return 'Silver Silicon';
  return 'Bronze Silicon';
}

function formatOrdinal(n) {
  const v = Math.abs(Math.round(Number(n) || 0));
  const mod100 = v % 100;
  if (mod100 >= 11 && mod100 <= 13) return `${v}th`;
  switch (v % 10) {
    case 1: return `${v}st`;
    case 2: return `${v}nd`;
    case 3: return `${v}rd`;
    default: return `${v}th`;
  }
}

function sanitizeCoresArray(rawCores) {
  if (!Array.isArray(rawCores)) return [];
  return rawCores.slice(0, 64).map((c) => ({
    logicalCore: clampNum(c?.logicalCore, 0, 63, true),
    ccd: clampNum(c?.ccd, 0, 7, true) ?? 0,
    cppcPerfRank: clampNum(c?.cppcPerfRank, 0, 1024, true) ?? 0,
    roughLimit: clampNum(c?.roughLimit, -60, 30, true),
    perfKnee: clampNum(c?.perfKnee, -60, 30, true),
    deepIsolatedLimit: clampNum(c?.deepIsolatedLimit, -60, 30, true),
    combinedLimit: clampNum(c?.combinedLimit, -60, 30, true),
    finalCo: clampNum(c?.finalCo, -60, 30, true),
    prevFinalCo: clampNum(c?.prevFinalCo, -60, 30, true),
    hardCrashes: clampNum(c?.hardCrashes, 0, 1000, true) ?? 0,
    softErrors: clampNum(c?.softErrors, 0, 1000, true) ?? 0,
  }));
}

function sanitizeVaultCores(rawCores) {
  if (!Array.isArray(rawCores)) return [];
  const out = [];
  for (let i = 0; i < rawCores.length && out.length < 64; i++) {
    const c = rawCores[i];
    if (!c || typeof c !== 'object' || Array.isArray(c)) continue;
    const logicalCore = clampNum(c.logicalCore, 0, 63, true) ?? out.length;
    const discoveredFinalCo = clampNum(c.discoveredFinalCo, -50, 30, true);
    const finalRecommendedCo = clampNum(c.finalRecommendedCo, -50, 30, true);
    out.push({
      logicalCore,
      physicalSlot: clampNum(c.physicalSlot, 0, 63, true) ?? 0,
      ccd: clampNum(c.ccd, 0, 7, true) ?? 0,
      cppcPerfRank: clampNum(c.cppcPerfRank, 0, 1024, true) ?? 0,
      discoveredFinalCo: discoveredFinalCo ?? finalRecommendedCo ?? 0,
      userAdjustCo: clampNum(c.userAdjustCo, -50, 15, true) ?? 0,
      finalRecommendedCo: finalRecommendedCo ?? discoveredFinalCo ?? 0,
    });
  }
  return out;
}

function sanitizePhaseTemps(rawPhaseTemps) {
  if (!rawPhaseTemps || typeof rawPhaseTemps !== 'object' || Array.isArray(rawPhaseTemps)) return {};
  const allowedKeys = [
    'Phase0_Baseline', 'Phase1_PboEnvelope', 'Phase2_BinarySearch', 'Phase3_ClockStretchMap',
    'Phase4_DeepIsolated', 'Phase5_CombinedValidation', 'Phase6_LongSoak', 'Phase7_FinalBenchmarkAndReport'
  ];
  const out = {};
  for (const k of allowedKeys) {
    const entry = rawPhaseTemps[k];
    if (!entry || typeof entry !== 'object') continue;
    const avgTempC = clampNum(entry.avgTempC, 0, 130);
    const peakTempC = clampNum(entry.peakTempC, 0, 130);
    const avgEffMhz = clampNum(entry.avgEffMhz, 0, 9000);
    const samples = clampNum(entry.samples, 0, 1000000, true);
    if (avgTempC !== null || peakTempC !== null) {
      out[k] = { avgTempC, peakTempC, avgEffMhz, samples: samples ?? 0 };
    }
  }
  return out;
}

function sanitizeFailureBreakdown(rawFailures) {
  if (!Array.isArray(rawFailures)) return [];
  const allowedCats = new Set([
    'yCruncher_Kagari', 'yCruncher_Kizuna', 'Prime95_SSE', 'Prime95_AVX2',
    'Prime95_Blend', 'CState_Pulse', 'Soak_Idle', 'Baseline_RAM', 'ClockStretch', 'Other'
  ]);
  const allowedTypes = new Set([
    'HARD_CRASH', 'WHEA_ERROR', 'CALC_ERROR', 'APP_CRASH', 'THERMAL_LIMIT', 'TIMEOUT', 'OTHER'
  ]);
  return rawFailures.slice(0, 40).map((f) => ({
    phase: sanitizeStr(f?.phase, 40) || 'Unknown',
    workloadCategory: allowedCats.has(f?.workloadCategory) ? f.workloadCategory : 'Other',
    errorType: allowedTypes.has(f?.errorType) ? f.errorType : 'OTHER',
    count: clampNum(f?.count, 1, 10000, true) ?? 1,
  }));
}

function isEclkRow(r) {
  if (r?.bclk_mode === 'ECLK_OC') return true;
  if (r?.bclk_mode === 'STOCK_100') return false;
  const b = toFiniteNum(r?.bclk_mhz);
  return b !== null && (b > 100.5 || b < 99.5);
}

function pickBestRowPerChip(rows) {
  const map = new Map();
  for (const row of rows) {
    const existing = map.get(row.chip_hash);
    const depth = PROFILE_DEPTH[row.profile_name] || 1;
    if (!existing) {
      map.set(row.chip_hash, { ...row, _depth: depth });
    } else if (depth > existing._depth || (depth === existing._depth && String(row.submitted_utc) > String(existing.submitted_utc))) {
      map.set(row.chip_hash, { ...row, _depth: depth });
    }
  }
  return Array.from(map.values());
}

async function computeSiliconLottery(db, payload) {
  const cpuName = payload.cpuName;
  const archGen = payload.archGen;
  const isX3d = payload.isX3d ? 1 : 0;
  const yourAvgCo = payload.avgFinalCo;
  const bclkMhz = toFiniteNum(payload.bclkMhz) ?? 100.0;
  const isEclkOverclock = payload.bclkMode === 'ECLK_OC' || bclkMhz > 100.5 || bclkMhz < 99.5;
  const truePeakFmaxMhz = payload.truePeakFmaxMhz ?? null;

  let equiv100AvgCo = null;
  let verifiedStock100AvgCo = null;
  if (isEclkOverclock) {
    equiv100AvgCo = Math.max(-50, Math.min(30, Math.round((yourAvgCo - (bclkMhz - 100.0) * 8.5) * 100) / 100));
    if (payload.chipHash) {
      const stockSelfRes = await db
        .prepare("SELECT chip_hash, profile_name, submitted_utc, avg_final_co FROM submissions WHERE chip_hash = ?1 AND status = ?2 AND (bclk_mode = 'STOCK_100' OR bclk_mode IS NULL)")
        .bind(payload.chipHash, 'COMPLETED')
        .all();
      const bestStockSelf = pickBestRowPerChip(stockSelfRes.results || []);
      if (bestStockSelf.length > 0) {
        const sv = toFiniteNum(bestStockSelf[0].avg_final_co);
        if (sv !== null) verifiedStock100AvgCo = Math.round(sv * 100) / 100;
      }
    }
  }

  const scoreCo = isEclkOverclock ? equiv100AvgCo : yourAvgCo;
  const fmtSignedCo = (v) => (v > 0 ? `+${v.toFixed(1)}` : v.toFixed(1));

  const exactRes = await db
    .prepare("SELECT chip_hash, profile_name, submitted_utc, avg_final_co, temp_delta_c, allcore_gain_pct FROM submissions WHERE cpu_name = ?1 AND status = ?2 AND (bclk_mode = 'STOCK_100' OR bclk_mode IS NULL)")
    .bind(cpuName, 'COMPLETED')
    .all();
  const exactChips = pickBestRowPerChip(exactRes.results || []);

  // Ensure dry-run payload itself is reflected cleanly without distorting counts
  const exactVals = finiteNums(exactChips, (r) => r.avg_final_co).sort((a, b) => a - b);
  const exactLiveCount = exactVals.length;

  if (exactLiveCount >= 5) {
    const vals = exactVals;
    const n = vals.length;
    // More negative CO = stronger undervolt -> chips with v > scoreCo are worse than you
    let worse = 0;
    let ties = 0;
    for (const v of vals) {
      if (v > scoreCo + 0.05) worse++;
      else if (Math.abs(v - scoreCo) <= 0.05) ties++;
    }
    const rawPct = ((worse + 0.5 * ties) / Math.max(1, n)) * 100;
    const percentile = Math.max(1, Math.min(99, Math.round(rawPct)));
    const topPercent = Math.max(1, 100 - percentile);
    const mean = vals.reduce((a, b) => a + b, 0) / n;
    const median = percentileFromSortedAsc(vals, 50);
    // Ascending sorted negative numbers: 10th percentile of negative array is the MOST negative (top 10%!)
    const top10Co = percentileFromSortedAsc(vals, 10);
    const bottom10Co = percentileFromSortedAsc(vals, 90);
    const baseTier = assignTier(percentile);
    const vfTier = isEclkOverclock ? baseTier.replace(' Silicon', ' V/F') : undefined;
    const tier = isEclkOverclock ? `eCLK Overclock (${bclkMhz.toFixed(1)} MHz)` : baseTier;

    const fmaxPart = truePeakFmaxMhz ? ` (~${truePeakFmaxMhz} MHz peak)` : '';
    const stockPart = verifiedStock100AvgCo !== null ? ` Verified 100 MHz baseline: ${fmtSignedCo(verifiedStock100AvgCo)} CO.` : '';
    const summary = isEclkOverclock
      ? `eCLK ${bclkMhz.toFixed(1)} MHz overclock${fmaxPart} with verified avg CO ${fmtSignedCo(yourAvgCo)} (~${fmtSignedCo(equiv100AvgCo)} 100 MHz V/F equivalent -> ${vfTier}, Top ${topPercent}% / ${formatOrdinal(percentile)} percentile among ${n} verified 100 MHz ${cpuName} chips, mean ${fmtSignedCo(mean)}).${stockPart} Tracked separately from stock 100 MHz CO rankings.`
      : `Top ${topPercent}% (${formatOrdinal(percentile)} percentile) among ${n} verified ${cpuName} chips (avg CO ${yourAvgCo.toFixed(1)} vs cohort mean ${mean.toFixed(1)}).`;

    const result = {
      percentile,
      topPercent,
      tier,
      isEclkOverclock,
      bclkMhz: Math.round(bclkMhz * 100) / 100,
      truePeakFmaxMhz,
      yourAvgCo: Math.round(yourAvgCo * 100) / 100,
      yourMinCo: payload.minFinalCo,
      yourMaxCo: payload.maxFinalCo,
      cohortLabel: cpuName,
      cohortType: 'exact_cpu',
      liveSampleCount: n,
      cohortMeanCo: Math.round(mean * 100) / 100,
      cohortMedianCo: Math.round(median * 100) / 100,
      cohortTop10Co: Math.round(top10Co * 100) / 100,
      cohortBottom10Co: Math.round(bottom10Co * 100) / 100,
      cohortP10Co: Math.round(top10Co * 100) / 100,
      cohortP90Co: Math.round(bottom10Co * 100) / 100,
      summary,
    };
    if (isEclkOverclock) {
      result.vfTier = vfTier;
      result.equiv100AvgCo = equiv100AvgCo;
      result.verifiedStock100AvgCo = verifiedStock100AvgCo;
    }
    return result;
  }

  // Fewer than 5 exact-SKU chips in D1 yet -> blend available family chips with calibrated AM5 prior
  const famRes = await db
    .prepare("SELECT chip_hash, profile_name, submitted_utc, avg_final_co FROM submissions WHERE arch_gen = ?1 AND is_x3d = ?2 AND status = ?3 AND (bclk_mode = 'STOCK_100' OR bclk_mode IS NULL)")
    .bind(archGen || 'Zen4', isX3d, 'COMPLETED')
    .all();
  const famChips = pickBestRowPerChip(famRes.results || []);
  const prior = getAm5Prior(archGen, Boolean(isX3d));

  let effectiveMean = prior.mean;
  const effectiveSd = prior.sd;
  if (famChips.length > 0) {
    const famVals = finiteNums(famChips, (r) => r.avg_final_co);
    if (famVals.length > 0) {
      const famMean = famVals.reduce((a, b) => a + b, 0) / famVals.length;
      const weight = Math.min(0.35, famVals.length / 12.0);
      effectiveMean = prior.mean * (1 - weight) + famMean * weight;
    }
  }

  // z > 0 means scoreCo is MORE NEGATIVE (stronger) than cohort mean
  const z = (effectiveMean - scoreCo) / effectiveSd;
  const percentile = Math.max(1, Math.min(99, Math.round(normalCdf(z) * 100)));
  const topPercent = Math.max(1, 100 - percentile);
  const top10Co = effectiveMean - 1.2816 * effectiveSd;
  const bottom10Co = effectiveMean + 1.2816 * effectiveSd;
  const baseTier = assignTier(percentile);
  const vfTier = isEclkOverclock ? baseTier.replace(' Silicon', ' V/F') : undefined;
  const tier = isEclkOverclock ? `eCLK Overclock (${bclkMhz.toFixed(1)} MHz)` : baseTier;

  const fmaxPart = truePeakFmaxMhz ? ` (~${truePeakFmaxMhz} MHz peak)` : '';
  const stockPart = verifiedStock100AvgCo !== null ? ` Verified 100 MHz baseline: ${fmtSignedCo(verifiedStock100AvgCo)} CO.` : '';
  const summary = isEclkOverclock
    ? `eCLK ${bclkMhz.toFixed(1)} MHz overclock${fmaxPart} with verified avg CO ${fmtSignedCo(yourAvgCo)} (~${fmtSignedCo(equiv100AvgCo)} 100 MHz V/F equivalent -> ${vfTier}, Top ${topPercent}% / ${formatOrdinal(percentile)} percentile vs ${prior.label}, mean ${fmtSignedCo(effectiveMean)}).${stockPart} Tracked separately from stock 100 MHz CO rankings.`
    : `Top ${topPercent}% (${formatOrdinal(percentile)} percentile, ${tier}) vs ${prior.label} (avg CO ${yourAvgCo.toFixed(1)} vs ${effectiveMean.toFixed(1)} mean; switches to 100% live ${cpuName} cohort at 5+ chips, currently ${exactLiveCount}).`;

  const result = {
    percentile,
    topPercent,
    tier,
    isEclkOverclock,
    bclkMhz: Math.round(bclkMhz * 100) / 100,
    truePeakFmaxMhz,
    yourAvgCo: Math.round(yourAvgCo * 100) / 100,
    yourMinCo: payload.minFinalCo,
    yourMaxCo: payload.maxFinalCo,
    cohortLabel: `${cpuName} (${prior.label})`,
    cohortType: 'am5_reference_calibrated',
    liveSampleCount: exactLiveCount,
    familyLiveCount: famChips.length,
    cohortMeanCo: Math.round(effectiveMean * 100) / 100,
    cohortMedianCo: Math.round(effectiveMean * 100) / 100,
    cohortTop10Co: Math.round(top10Co * 100) / 100,
    cohortBottom10Co: Math.round(bottom10Co * 100) / 100,
    cohortP10Co: Math.round(top10Co * 100) / 100,
    cohortP90Co: Math.round(bottom10Co * 100) / 100,
    summary,
  };
  if (isEclkOverclock) {
    result.vfTier = vfTier;
    result.equiv100AvgCo = equiv100AvgCo;
    result.verifiedStock100AvgCo = verifiedStock100AvgCo;
  }
  return result;
}

async function handlePostTelemetry(request, env, url) {
  const dryRun = url.searchParams.get('dryRun') === '1';
  const contentLength = Number(request.headers.get('content-length') || '0');
  if (contentLength > MAX_PAYLOAD_BYTES) {
    return jsonResponse({ ok: false, error: 'Payload exceeds 32 KB limit.' }, 413);
  }

  let rawText;
  try {
    rawText = await request.text();
  } catch {
    return jsonResponse({ ok: false, error: 'Unable to read request body.' }, 400);
  }
  if (!rawText || rawText.length > MAX_PAYLOAD_BYTES) {
    return jsonResponse({ ok: false, error: 'Payload empty or exceeds 32 KB limit.' }, 400);
  }

  let body;
  try {
    body = JSON.parse(rawText);
  } catch {
    return jsonResponse({ ok: false, error: 'Invalid JSON body.' }, 400);
  }
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return jsonResponse({ ok: false, error: 'JSON object body is required.' }, 400);
  }

  if (body.simulated === true && !dryRun) {
    return jsonResponse({ ok: false, error: 'Simulated dry-runs are not recorded in community analytics.' }, 400);
  }

  const chipHash = typeof body.chipHash === 'string' ? body.chipHash.trim().toLowerCase() : '';
  if (!/^[0-9a-f]{32,64}$/.test(chipHash)) {
    return jsonResponse({ ok: false, error: 'Invalid chipHash (expected 32-64 lowercase hex chars).' }, 400);
  }

  const profileName = sanitizeStr(body.profileName, 32);
  if (!profileName || !ALLOWED_PROFILES.has(profileName)) {
    return jsonResponse({ ok: false, error: 'Invalid or unsupported profileName.' }, 400);
  }

  const cpuName = sanitizeStr(body.cpuName, 120);
  if (!cpuName) {
    return jsonResponse({ ok: false, error: 'cpuName is required.' }, 400);
  }

  const physicalCores = parseIntInRange(body.physicalCores, 2, 64);
  const avgFinalCo = clampNum(body.avgFinalCo, -60, 30);
  if (physicalCores === null || avgFinalCo === null) {
    return jsonResponse({ ok: false, error: 'physicalCores (2..64) and avgFinalCo (-60..30) are required.' }, 400);
  }

  const bclkMhz = clampPositiveOptional(body.bclkMhz, 90, 135) ?? 100.0;
  const isEclkOc = bclkMhz > 100.5 || bclkMhz < 99.5;
  const bclkMode = isEclkOc ? 'ECLK_OC' : 'STOCK_100';
  const truePeakFmaxMhz = clampPositiveOptional(body.truePeakFmaxMhz, 2000, 8000, true);

  const clean = {
    chipHash,
    profileName,
    upgradedFrom: ALLOWED_PROFILES.has(body.upgradedFrom) ? body.upgradedFrom : null,
    appVersion: sanitizeStr(body.appVersion, 24) || '2.7.0',
    submittedUtc: new Date().toISOString(),
    status: sanitizeStr(body.status, 40) || 'COMPLETED',
    cpuName,
    archGen: sanitizeStr(body.archGen, 24),
    codeName: sanitizeStr(body.codeName, 48),
    cpuid: sanitizeStr(body.cpuid, 24),
    smuVersion: sanitizeStr(body.smuVersion, 32),
    isX3d: body.isX3d ? 1 : 0,
    physicalCores,
    logicalThreads: clampPositiveOptional(body.logicalThreads, 2, 128, true),
    ccds: clampNum(body.ccds, 1, 8, true) ?? 1,
    mbVendor: sanitizeStr(body.mbVendor, 64),
    mbName: sanitizeStr(body.mbName, 96),
    biosVersion: sanitizeStr(body.biosVersion, 48),
    agesaVersion: sanitizeStr(body.agesaVersion, 64),
    ramGb: clampPositiveOptional(body.ramGb, 4, 1024, true),
    ramDimms: clampPositiveOptional(body.ramDimms, 1, 8, true),
    ramMts: clampPositiveOptional(body.ramMts, 2400, 12000, true),
    phase0RamGatePassed: body.phase0RamGatePassed === false ? 0 : 1,
    pboSelectedName: sanitizeStr(body.pboSelectedName, 48),
    pboPpt: clampPositiveOptional(body.pboPpt, 25, 500, true),
    pboTdc: clampPositiveOptional(body.pboTdc, 20, 400, true),
    pboEdc: clampPositiveOptional(body.pboEdc, 20, 500, true),
    pboFmaxMhz: clampPositiveOptional(body.pboFmaxMhz, 2000, 7500, true),
    safetyBufferCo: clampNum(body.safetyBufferCo, 0, 15, true),
    avgFinalCo,
    minFinalCo: clampNum(body.minFinalCo, -60, 30, true),
    maxFinalCo: clampNum(body.maxFinalCo, -60, 30, true),
    coSpread: clampNum(body.coSpread, 0, 90, true),
    ccd0AvgCo: clampNum(body.ccd0AvgCo, -60, 30),
    ccd1AvgCo: clampNum(body.ccd1AvgCo, -60, 30),
    bestCppcCoreCo: clampNum(body.bestCppcCoreCo, -60, 30, true),
    worstCppcCoreCo: clampNum(body.worstCppcCoreCo, -60, 30, true),
    stretchKneesCapped: clampNum(body.stretchKneesCapped, 0, 64, true) ?? 0,
    maxStretchGap: clampNum(body.maxStretchGap, 0, 60, true) ?? 0,
    hardCrashes: clampNum(body.hardCrashes, 0, 1000, true) ?? 0,
    softErrors: clampNum(body.softErrors, 0, 1000, true) ?? 0,
    soakHours: clampNum(body.soakHours, 0, 500) ?? 0,
    runDurationMin: clampNum(body.runDurationMin, 0, 50000),
    baseAllCoreOps: clampNum(body.baseAllCoreOps, 0, 100000000),
    finalAllCoreOps: clampNum(body.finalAllCoreOps, 0, 100000000),
    allCoreGainPct: clampNum(body.allCoreGainPct, -100, 200),
    baseYcMultiSec: clampNum(body.baseYcMultiSec, 0, 10000),
    finalYcMultiSec: clampNum(body.finalYcMultiSec, 0, 10000),
    ycGainPct: clampNum(body.ycGainPct, -100, 200),
    baseCbMulti: clampNum(body.baseCbMulti, 0, 500000),
    finalCbMulti: clampNum(body.finalCbMulti, 0, 500000),
    cbGainPct: clampNum(body.cbGainPct, -100, 200),
    basePeakTempC: clampNum(body.basePeakTempC, 0, 130),
    finalPeakTempC: clampNum(body.finalPeakTempC, 0, 130),
    tempDeltaC: clampNum(body.tempDeltaC, -80, 80),
    phaseTempsJson: JSON.stringify(sanitizePhaseTemps(body.phaseTemps)),
    coresJson: JSON.stringify(sanitizeCoresArray(body.cores)),
    failureBreakdownJson: JSON.stringify(sanitizeFailureBreakdown(body.failureBreakdown)),
    bclkMode,
    bclkMhz,
    truePeakFmaxMhz,
  };

  if (!dryRun) {
    await env.DB.prepare(`
      INSERT INTO submissions (
        chip_hash, profile_name, upgraded_from, app_version, submitted_utc, status,
        cpu_name, arch_gen, code_name, cpuid, smu_version, is_x3d,
        physical_cores, logical_threads, ccds, mb_vendor, mb_name, bios_version, agesa_version,
        ram_gb, ram_dimms, ram_mts, phase0_ram_gate_passed,
        pbo_selected_name, pbo_ppt, pbo_tdc, pbo_edc, pbo_fmax_mhz, safety_buffer_co,
        avg_final_co, min_final_co, max_final_co, co_spread, ccd0_avg_co, ccd1_avg_co,
        best_cppc_core_co, worst_cppc_core_co, stretch_knees_capped, max_stretch_gap,
        hard_crashes, soft_errors, soak_hours, run_duration_min,
        base_allcore_ops, final_allcore_ops, allcore_gain_pct,
        base_yc_multi_sec, final_yc_multi_sec, yc_gain_pct,
        base_cb_multi, final_cb_multi, cb_gain_pct,
        base_peak_temp_c, final_peak_temp_c, temp_delta_c,
        phase_temps_json, cores_json, failure_breakdown_json,
        bclk_mode, bclk_mhz, true_peak_fmax_mhz
      ) VALUES (
        ?1, ?2, ?3, ?4, ?5, ?6,
        ?7, ?8, ?9, ?10, ?11, ?12,
        ?13, ?14, ?15, ?16, ?17, ?18, ?19,
        ?20, ?21, ?22, ?23,
        ?24, ?25, ?26, ?27, ?28, ?29,
        ?30, ?31, ?32, ?33, ?34, ?35,
        ?36, ?37, ?38, ?39,
        ?40, ?41, ?42, ?43,
        ?44, ?45, ?46,
        ?47, ?48, ?49,
        ?50, ?51, ?52,
        ?53, ?54, ?55,
        ?56, ?57, ?58,
        ?59, ?60, ?61
      )
      ON CONFLICT(chip_hash, profile_name, bclk_mode) DO UPDATE SET
        upgraded_from = excluded.upgraded_from,
        app_version = excluded.app_version,
        submitted_utc = excluded.submitted_utc,
        status = excluded.status,
        cpu_name = excluded.cpu_name,
        arch_gen = excluded.arch_gen,
        code_name = excluded.code_name,
        cpuid = excluded.cpuid,
        smu_version = excluded.smu_version,
        is_x3d = excluded.is_x3d,
        physical_cores = excluded.physical_cores,
        logical_threads = excluded.logical_threads,
        ccds = excluded.ccds,
        mb_vendor = excluded.mb_vendor,
        mb_name = excluded.mb_name,
        bios_version = excluded.bios_version,
        agesa_version = excluded.agesa_version,
        ram_gb = excluded.ram_gb,
        ram_dimms = excluded.ram_dimms,
        ram_mts = excluded.ram_mts,
        phase0_ram_gate_passed = excluded.phase0_ram_gate_passed,
        pbo_selected_name = excluded.pbo_selected_name,
        pbo_ppt = excluded.pbo_ppt,
        pbo_tdc = excluded.pbo_tdc,
        pbo_edc = excluded.pbo_edc,
        pbo_fmax_mhz = excluded.pbo_fmax_mhz,
        safety_buffer_co = excluded.safety_buffer_co,
        avg_final_co = excluded.avg_final_co,
        min_final_co = excluded.min_final_co,
        max_final_co = excluded.max_final_co,
        co_spread = excluded.co_spread,
        ccd0_avg_co = excluded.ccd0_avg_co,
        ccd1_avg_co = excluded.ccd1_avg_co,
        best_cppc_core_co = excluded.best_cppc_core_co,
        worst_cppc_core_co = excluded.worst_cppc_core_co,
        stretch_knees_capped = excluded.stretch_knees_capped,
        max_stretch_gap = excluded.max_stretch_gap,
        hard_crashes = excluded.hard_crashes,
        soft_errors = excluded.soft_errors,
        soak_hours = excluded.soak_hours,
        run_duration_min = excluded.run_duration_min,
        base_allcore_ops = excluded.base_allcore_ops,
        final_allcore_ops = excluded.final_allcore_ops,
        allcore_gain_pct = excluded.allcore_gain_pct,
        base_yc_multi_sec = excluded.base_yc_multi_sec,
        final_yc_multi_sec = excluded.final_yc_multi_sec,
        yc_gain_pct = excluded.yc_gain_pct,
        base_cb_multi = excluded.base_cb_multi,
        final_cb_multi = excluded.final_cb_multi,
        cb_gain_pct = excluded.cb_gain_pct,
        base_peak_temp_c = excluded.base_peak_temp_c,
        final_peak_temp_c = excluded.final_peak_temp_c,
        temp_delta_c = excluded.temp_delta_c,
        phase_temps_json = excluded.phase_temps_json,
        cores_json = excluded.cores_json,
        failure_breakdown_json = excluded.failure_breakdown_json,
        bclk_mhz = excluded.bclk_mhz,
        true_peak_fmax_mhz = excluded.true_peak_fmax_mhz
    `).bind(
      clean.chipHash, clean.profileName, clean.upgradedFrom, clean.appVersion, clean.submittedUtc, clean.status,
      clean.cpuName, clean.archGen, clean.codeName, clean.cpuid, clean.smuVersion, clean.isX3d,
      clean.physicalCores, clean.logicalThreads, clean.ccds, clean.mbVendor, clean.mbName, clean.biosVersion, clean.agesaVersion,
      clean.ramGb, clean.ramDimms, clean.ramMts, clean.phase0RamGatePassed,
      clean.pboSelectedName, clean.pboPpt, clean.pboTdc, clean.pboEdc, clean.pboFmaxMhz, clean.safetyBufferCo,
      clean.avgFinalCo, clean.minFinalCo, clean.maxFinalCo, clean.coSpread, clean.ccd0AvgCo, clean.ccd1AvgCo,
      clean.bestCppcCoreCo, clean.worstCppcCoreCo, clean.stretchKneesCapped, clean.maxStretchGap,
      clean.hardCrashes, clean.softErrors, clean.soakHours, clean.runDurationMin,
      clean.baseAllCoreOps, clean.finalAllCoreOps, clean.allCoreGainPct,
      clean.baseYcMultiSec, clean.finalYcMultiSec, clean.ycGainPct,
      clean.baseCbMulti, clean.finalCbMulti, clean.cbGainPct,
      clean.basePeakTempC, clean.finalPeakTempC, clean.tempDeltaC,
      clean.phaseTempsJson, clean.coresJson, clean.failureBreakdownJson,
      clean.bclkMode, clean.bclkMhz, clean.truePeakFmaxMhz
    ).run();
  }

  let siliconLottery = null;
  if (clean.status === 'COMPLETED') {
    siliconLottery = await computeSiliconLottery(env.DB, clean);
  }

  return jsonResponse({
    ok: true,
    recorded: !dryRun,
    dryRun,
    siliconLottery,
  }, 200, { 'Cache-Control': 'no-store' });
}

async function handleGetStats(env, url) {
  const cpuFilter = sanitizeStr(url.searchParams.get('cpu'), 120);

  const whereClause = cpuFilter ? 'WHERE cpu_name = ?1' : '';
  const stmt = cpuFilter
    ? env.DB.prepare(`SELECT * FROM submissions ${whereClause} ORDER BY submitted_utc DESC LIMIT 5000`).bind(cpuFilter)
    : env.DB.prepare('SELECT * FROM submissions ORDER BY submitted_utc DESC LIMIT 5000');

  const res = await stmt.all();
  const rows = res.results || [];

  const stockRows = rows.filter((r) => !isEclkRow(r));
  const eclkRows = rows.filter((r) => isEclkRow(r));

  const uniqueChipsStock = new Set(stockRows.map((r) => r.chip_hash));
  const completedRows = stockRows.filter((r) => r.status === 'COMPLETED');
  const uniqueCompleted = pickBestRowPerChip(completedRows);

  // Per-CPU leaderboard (strictly STOCK_100 rows so eCLK positive CO never skews stock undervolt stats)
  const byCpu = new Map();
  for (const r of stockRows) {
    if (!byCpu.has(r.cpu_name)) {
      byCpu.set(r.cpu_name, {
        cpuName: r.cpu_name,
        archGen: r.arch_gen,
        isX3d: Boolean(r.is_x3d),
        chips: new Set(),
        completedRows: [],
        totalRuns: 0,
        ramPassCount: 0,
        stretchAnyCount: 0,
      });
    }
    const g = byCpu.get(r.cpu_name);
    g.chips.add(r.chip_hash);
    g.totalRuns++;
    if (r.phase0_ram_gate_passed) g.ramPassCount++;
    if (Number(r.stretch_knees_capped || 0) > 0) g.stretchAnyCount++;
    if (r.status === 'COMPLETED') g.completedRows.push(r);
  }

  const avgOf = (arr) => arr.length ? Math.round((arr.reduce((a, b) => a + b, 0) / arr.length) * 100) / 100 : null;

  const cpus = Array.from(byCpu.values()).map((g) => {
    const dedup = pickBestRowPerChip(g.completedRows);
    const cos = finiteNums(dedup, (r) => r.avg_final_co).sort((a, b) => a - b);
    const spreads = finiteNums(dedup, (r) => r.co_spread);
    const acGains = finiteNums(dedup, (r) => r.allcore_gain_pct);
    const ycGains = finiteNums(dedup, (r) => r.yc_gain_pct);
    const cbGains = finiteNums(dedup, (r) => r.cb_gain_pct);
    const tempDeltas = finiteNums(dedup, (r) => r.temp_delta_c);
    const bestCppcs = finiteNums(dedup, (r) => r.best_cppc_core_co);
    const worstCppcs = finiteNums(dedup, (r) => r.worst_cppc_core_co);
    const ccd0Cos = finiteNums(dedup, (r) => r.ccd0_avg_co);
    const ccd1Cos = finiteNums(dedup, (r) => r.ccd1_avg_co);
    const soaks = finiteNums(dedup, (r) => r.soak_hours);

    return {
      cpuName: g.cpuName,
      archGen: g.archGen,
      isX3d: g.isX3d,
      uniqueChips: g.chips.size,
      completedChips: dedup.length,
      totalRuns: g.totalRuns,
      meanAvgCo: avgOf(cos),
      medianAvgCo: cos.length ? Math.round(percentileFromSortedAsc(cos, 50) * 100) / 100 : null,
      top10AvgCo: cos.length ? Math.round(percentileFromSortedAsc(cos, 10) * 100) / 100 : null,
      bottom10AvgCo: cos.length ? Math.round(percentileFromSortedAsc(cos, 90) * 100) / 100 : null,
      bestChipAvgCo: cos.length ? Math.round(cos[0] * 100) / 100 : null,
      meanCoSpread: avgOf(spreads),
      meanBestCppcCoreCo: avgOf(bestCppcs),
      meanWorstCppcCoreCo: avgOf(worstCppcs),
      meanCcd0AvgCo: avgOf(ccd0Cos),
      meanCcd1AvgCo: avgOf(ccd1Cos),
      avgAllCoreGainPct: avgOf(acGains),
      avgYcGainPct: avgOf(ycGains),
      avgCbGainPct: avgOf(cbGains),
      avgTempDeltaC: avgOf(tempDeltas),
      avgSoakHours: avgOf(soaks),
      ramGatePassRatePct: g.totalRuns ? Math.round((g.ramPassCount / g.totalRuns) * 1000) / 10 : null,
      stretchKneeRatePct: g.totalRuns ? Math.round((g.stretchAnyCount / g.totalRuns) * 1000) / 10 : null,
    };
  }).sort((a, b) => b.uniqueChips - a.uniqueChips || a.cpuName.localeCompare(b.cpuName));

  // Separate showcase for completed eCLK / Asynchronous BCLK overclock runs (deduped per chip + rounded 0.1 MHz BCLK)
  const completedEclkRows = eclkRows.filter((r) => r.status === 'COMPLETED');
  const eclkMap = new Map();
  for (const r of completedEclkRows) {
    const bclk = toFiniteNum(r.bclk_mhz) ?? 100.0;
    const key = `${r.chip_hash}|${bclk.toFixed(1)}`;
    const depth = PROFILE_DEPTH[r.profile_name] || 1;
    const existing = eclkMap.get(key);
    if (
      !existing ||
      depth > existing._depth ||
      (depth === existing._depth && String(r.submitted_utc) > String(existing.submitted_utc))
    ) {
      eclkMap.set(key, { ...r, _depth: depth, _bclk: bclk });
    }
  }
  const eclkRuns = Array.from(eclkMap.values())
    .map((r) => ({
      cpuName: r.cpu_name,
      archGen: r.arch_gen,
      isX3d: Boolean(r.is_x3d),
      profileName: r.profile_name,
      bclkMhz: Math.round(r._bclk * 100) / 100,
      truePeakFmaxMhz: toFiniteNum(r.true_peak_fmax_mhz),
      avgFinalCo: toFiniteNum(r.avg_final_co),
      minFinalCo: toFiniteNum(r.min_final_co),
      maxFinalCo: toFiniteNum(r.max_final_co),
      soakHours: toFiniteNum(r.soak_hours) ?? 0,
      allCoreGainPct: toFiniteNum(r.allcore_gain_pct),
      ycGainPct: toFiniteNum(r.yc_gain_pct),
      submittedUtc: r.submitted_utc,
    }))
    .sort((a, b) => (b.bclkMhz - a.bclkMhz) || ((a.avgFinalCo ?? 999) - (b.avgFinalCo ?? 999)));

  // Global summary aggregates across current filter (strictly STOCK_100)
  const allCompletedCos = finiteNums(uniqueCompleted, (r) => r.avg_final_co).sort((a, b) => a - b);
  const allSpreads = finiteNums(uniqueCompleted, (r) => r.co_spread);
  const allAcGains = finiteNums(uniqueCompleted, (r) => r.allcore_gain_pct);
  const allYcGains = finiteNums(uniqueCompleted, (r) => r.yc_gain_pct);
  const allTempDeltas = finiteNums(uniqueCompleted, (r) => r.temp_delta_c);
  const ramPassAll = stockRows.filter((r) => Boolean(r.phase0_ram_gate_passed)).length;
  const stretchAll = stockRows.filter((r) => Number(r.stretch_knees_capped || 0) > 0).length;
  const deepenedRuns = stockRows.filter((r) => Boolean(r.upgraded_from)).length;

  // Curve Optimizer histogram (8 buckets, deduplicated per STOCK_100 chip)
  const bucketDefs = [
    { label: '>= -5', min: -5, max: 30 },
    { label: '-6..-10', min: -10, max: -5.001 },
    { label: '-11..-15', min: -15, max: -10.001 },
    { label: '-16..-20', min: -20, max: -15.001 },
    { label: '-21..-25', min: -25, max: -20.001 },
    { label: '-26..-30', min: -30, max: -25.001 },
    { label: '-31..-35', min: -35, max: -30.001 },
    { label: '<= -36', min: -60, max: -35.001 },
  ];
  const coHistogram = bucketDefs.map((b) => ({
    label: b.label,
    min: b.min,
    max: b.max,
    count: allCompletedCos.filter((v) => v >= b.min && v <= b.max).length,
  }));

  // Profile distribution & DDR5 speed stability
  const profileDistribution = { Express: 0, Standard: 0, Overnight: 0, FullWeek: 0, Quick: 0, deepenedRuns };
  const ramAcc = new Map();
  for (const r of stockRows) {
    if (r.profile_name && Object.prototype.hasOwnProperty.call(profileDistribution, r.profile_name)) {
      profileDistribution[r.profile_name]++;
    }
    const mts = toFiniteNum(r.ram_mts);
    if (mts !== null && mts >= 2400) {
      const bucketMts = Math.round(mts / 200) * 200;
      if (!ramAcc.has(bucketMts)) ramAcc.set(bucketMts, { ramMts: bucketMts, runs: 0, pass: 0 });
      const entry = ramAcc.get(bucketMts);
      entry.runs++;
      if (r.phase0_ram_gate_passed) entry.pass++;
    }
  }
  const ramSpeedDistribution = Array.from(ramAcc.values())
    .sort((a, b) => a.ramMts - b.ramMts)
    .map((x) => ({
      ramMts: x.ramMts,
      runs: x.runs,
      passRatePct: x.runs ? Math.round((x.pass / x.runs) * 1000) / 10 : null,
    }));

  // Aggregate stage average temperatures & workload failure counts
  const stageAcc = {};
  const failureTotals = {};
  for (const r of stockRows) {
    try {
      const pt = JSON.parse(r.phase_temps_json || '{}');
      for (const [phase, val] of Object.entries(pt)) {
        if (!stageAcc[phase]) stageAcc[phase] = { avgSum: 0, avgCnt: 0, peakSum: 0, peakCnt: 0 };
        if (Number.isFinite(val?.avgTempC)) { stageAcc[phase].avgSum += val.avgTempC; stageAcc[phase].avgCnt++; }
        if (Number.isFinite(val?.peakTempC)) { stageAcc[phase].peakSum += val.peakTempC; stageAcc[phase].peakCnt++; }
      }
    } catch {}
    try {
      const fb = JSON.parse(r.failure_breakdown_json || '[]');
      for (const item of fb) {
        const key = `${item.workloadCategory}:${item.errorType}`;
        failureTotals[key] = (failureTotals[key] || 0) + (Number(item.count) || 1);
      }
    } catch {}
  }

  const stageTemperatures = {};
  for (const [phase, acc] of Object.entries(stageAcc)) {
    stageTemperatures[phase] = {
      meanAvgTempC: acc.avgCnt ? Math.round((acc.avgSum / acc.avgCnt) * 10) / 10 : null,
      meanPeakTempC: acc.peakCnt ? Math.round((acc.peakSum / acc.peakCnt) * 10) / 10 : null,
      runsReported: Math.max(acc.avgCnt, acc.peakCnt),
    };
  }

  return jsonResponse({
    ok: true,
    generatedUtc: new Date().toISOString(),
    filterCpu: cpuFilter,
    totals: {
      uniqueChips: uniqueChipsStock.size,
      completedChips: uniqueCompleted.length,
      totalRuns: stockRows.length,
      deepenedRuns,
      eclkOverclockRuns: eclkRuns.length,
      globalMeanCo: avgOf(allCompletedCos),
      globalMedianCo: allCompletedCos.length ? Math.round(percentileFromSortedAsc(allCompletedCos, 50) * 100) / 100 : null,
      globalTop10Co: allCompletedCos.length ? Math.round(percentileFromSortedAsc(allCompletedCos, 10) * 100) / 100 : null,
      globalBestChipCo: allCompletedCos.length ? Math.round(allCompletedCos[0] * 100) / 100 : null,
      globalMeanCoSpread: avgOf(allSpreads),
      globalAvgAllCoreGainPct: avgOf(allAcGains),
      globalAvgYcGainPct: avgOf(allYcGains),
      globalAvgTempDeltaC: avgOf(allTempDeltas),
      globalRamGatePassRatePct: stockRows.length ? Math.round((ramPassAll / stockRows.length) * 1000) / 10 : null,
      globalStretchKneeRatePct: stockRows.length ? Math.round((stretchAll / stockRows.length) * 1000) / 10 : null,
    },
    coHistogram,
    profileDistribution,
    ramSpeedDistribution,
    cpus,
    eclkRuns,
    stageTemperatures,
    failureTotals,
  }, 200, { 'Cache-Control': 'public, max-age=60' });
}

async function handlePostVaultSave(request, env) {
  const parsed = await readJsonObjectBody(request, MAX_VAULT_PAYLOAD_BYTES, NO_STORE_HEADERS);
  if (parsed.errorResponse) return parsed.errorResponse;
  const body = parsed.body;

  const vaultHash = typeof body.vaultHash === 'string' ? body.vaultHash : '';
  if (!VAULT_HASH_RE.test(vaultHash)) {
    return jsonResponse({ ok: false, error: 'Invalid vaultHash (expected 64 lowercase hex chars).' }, 400, NO_STORE_HEADERS);
  }

  const profileSlug = typeof body.profileSlug === 'string' ? body.profileSlug : '';
  if (!PROFILE_SLUG_RE.test(profileSlug)) {
    return jsonResponse({ ok: false, error: 'Invalid profileSlug (expected lowercase alphanumeric/hyphen slug, 1..63 chars).' }, 400, NO_STORE_HEADERS);
  }

  const profileLabel = sanitizeStr(body.profileLabel, 80);
  if (!profileLabel) {
    return jsonResponse({ ok: false, error: 'profileLabel is required.' }, 400, NO_STORE_HEADERS);
  }

  const cpuName = sanitizeStr(body.cpuName, 120);
  if (!cpuName) {
    return jsonResponse({ ok: false, error: 'cpuName is required.' }, 400, NO_STORE_HEADERS);
  }

  const physicalCores = parseIntInRange(body.physicalCores, 2, 64);
  const avgFinalCo = clampNum(body.avgFinalCo, -60, 30);
  if (physicalCores === null || avgFinalCo === null) {
    return jsonResponse({ ok: false, error: 'physicalCores (2..64) and avgFinalCo (-60..30) are required.' }, 400, NO_STORE_HEADERS);
  }

  const srcPayload = (body.payload && typeof body.payload === 'object' && !Array.isArray(body.payload))
    ? body.payload
    : {};

  const cores = sanitizeVaultCores(body.cores ?? srcPayload.cores);

  let coSummary = sanitizeStr(body.coSummary, 512);
  if (!coSummary && cores.length > 0) {
    coSummary = cores.map((c) => `${c.logicalCore}:${c.finalRecommendedCo}`).join(',').slice(0, 512);
  }
  if (!coSummary) {
    return jsonResponse({ ok: false, error: 'coSummary (or non-empty cores array) is required.' }, 400, NO_STORE_HEADERS);
  }

  const notes = sanitizeStr(body.notes, 300);
  const tuningProfile = sanitizeStr(body.tuningProfile, 48) || 'Custom';
  const cpuid = sanitizeStr(body.cpuid, 24);
  const siliconVector = sanitizeStr(body.siliconVector, 160);
  const pboMode = sanitizeStr(body.pboMode ?? srcPayload.pboMode, 48);
  const lotteryTier = sanitizeStr(body.lotteryTier, 40);
  const mbVendor = sanitizeStr(body.mbVendor ?? srcPayload.mbVendor, 64);
  const mbName = sanitizeStr(body.mbName ?? srcPayload.mbName, 96);

  const ccds = clampNum(body.ccds, 1, 8, true) ?? 1;
  const isX3d = (body.isX3d === true || body.isX3d === 1) ? 1 : 0;
  const bclkMhz = clampPositiveOptional(body.bclkMhz ?? srcPayload.bclkMhz, 95, 120);
  const pboPpt = clampNum(body.pboPpt ?? srcPayload.pboPpt, 0, 500, true);
  const pboTdc = clampNum(body.pboTdc ?? srcPayload.pboTdc, 0, 400, true);
  const pboEdc = clampNum(body.pboEdc ?? srcPayload.pboEdc, 0, 500, true);
  const pboFmaxMhz = clampNum(body.pboFmaxMhz ?? body.fmaxMhz ?? srcPayload.pboFmaxMhz, 0, 7500, true);
  const allCoreOpsPerSec = clampNum(body.allCoreOpsPerSec ?? body.allCoreOps, 0, 1e8);
  const peakTempC = clampNum(body.peakTempC, 0, 130);
  const lotteryPercentile = clampPositiveOptional(body.lotteryPercentile, 1, 99, true);
  const userSafetyAddCo = clampNum(body.userSafetyAddCo ?? srcPayload.userSafetyAddCo, 0, 15, true) ?? 0;
  const safetyBufferCo = clampNum(body.safetyBufferCo ?? srcPayload.safetyBufferCo, 0, 15, true);
  const effectiveMaxTempC = clampPositiveOptional(body.effectiveMaxTempC ?? srcPayload.effectiveMaxTempC, 50, 115);

  const profilePayload = {
    mbVendor,
    mbName,
    effectiveMaxTempC,
    userSafetyAddCo,
    safetyBufferCo,
    bclkMhz,
    pboPpt,
    pboTdc,
    pboEdc,
    pboMode,
    pboFmaxMhz,
    cores,
  };

  const profilePayloadJson = JSON.stringify(profilePayload);
  const updatedUtc = new Date().toISOString();

  const upsertStmt = env.DB.prepare(`
    INSERT INTO profile_vault (
      vault_hash, profile_slug, profile_label, notes, bclk_mhz, tuning_profile,
      cpu_name, cpuid, physical_cores, ccds, is_x3d, silicon_vector,
      avg_final_co, co_summary, pbo_mode, pbo_ppt, pbo_tdc, pbo_edc, pbo_fmax_mhz,
      allcore_ops, peak_temp_c, lottery_tier, lottery_percentile,
      profile_payload_json, updated_utc
    ) VALUES (
      ?1, ?2, ?3, ?4, ?5, ?6,
      ?7, ?8, ?9, ?10, ?11, ?12,
      ?13, ?14, ?15, ?16, ?17, ?18, ?19,
      ?20, ?21, ?22, ?23,
      ?24, ?25
    )
    ON CONFLICT(vault_hash, profile_slug) DO UPDATE SET
      profile_label = excluded.profile_label,
      notes = excluded.notes,
      bclk_mhz = excluded.bclk_mhz,
      tuning_profile = excluded.tuning_profile,
      cpu_name = excluded.cpu_name,
      cpuid = excluded.cpuid,
      physical_cores = excluded.physical_cores,
      ccds = excluded.ccds,
      is_x3d = excluded.is_x3d,
      silicon_vector = excluded.silicon_vector,
      avg_final_co = excluded.avg_final_co,
      co_summary = excluded.co_summary,
      pbo_mode = excluded.pbo_mode,
      pbo_ppt = excluded.pbo_ppt,
      pbo_tdc = excluded.pbo_tdc,
      pbo_edc = excluded.pbo_edc,
      pbo_fmax_mhz = excluded.pbo_fmax_mhz,
      allcore_ops = excluded.allcore_ops,
      peak_temp_c = excluded.peak_temp_c,
      lottery_tier = excluded.lottery_tier,
      lottery_percentile = excluded.lottery_percentile,
      profile_payload_json = excluded.profile_payload_json,
      updated_utc = excluded.updated_utc
  `).bind(
    vaultHash, profileSlug, profileLabel, notes, bclkMhz, tuningProfile,
    cpuName, cpuid, physicalCores, ccds, isX3d, siliconVector,
    avgFinalCo, coSummary, pboMode, pboPpt, pboTdc, pboEdc, pboFmaxMhz,
    allCoreOpsPerSec, peakTempC, lotteryTier, lotteryPercentile,
    profilePayloadJson, updatedUtc
  );

  const pruneStmt = env.DB.prepare(`
    DELETE FROM profile_vault
    WHERE vault_hash = ?1
      AND id NOT IN (
        SELECT id FROM profile_vault
        WHERE vault_hash = ?1
        ORDER BY (CASE WHEN profile_slug = ?2 THEN 1 ELSE 0 END) DESC, updated_utc DESC, id DESC
        LIMIT ?3
      )
  `).bind(vaultHash, profileSlug, MAX_VAULT_PROFILES);

  const countStmt = env.DB.prepare(
    'SELECT COUNT(*) AS cnt FROM profile_vault WHERE vault_hash = ?1'
  ).bind(vaultHash);

  let totalProfiles = 0;
  if (typeof env.DB.batch === 'function') {
    const batchRes = await env.DB.batch([upsertStmt, pruneStmt, countStmt]);
    totalProfiles = Number(batchRes?.[2]?.results?.[0]?.cnt ?? 1);
  } else {
    await upsertStmt.run();
    await pruneStmt.run();
    const countRes = await countStmt.all();
    totalProfiles = Number(countRes?.results?.[0]?.cnt ?? 1);
  }

  return jsonResponse({
    ok: true,
    saved: true,
    profileSlug,
    updatedUtc,
    totalProfiles,
  }, 200, NO_STORE_HEADERS);
}

async function handlePostVaultLookup(request, env) {
  const parsed = await readJsonObjectBody(request, MAX_VAULT_CONTROL_BYTES, NO_STORE_HEADERS);
  if (parsed.errorResponse) return parsed.errorResponse;
  const body = parsed.body;

  const vaultHash = typeof body.vaultHash === 'string' ? body.vaultHash : '';
  if (!VAULT_HASH_RE.test(vaultHash)) {
    return jsonResponse({ ok: false, error: 'Invalid vaultHash (expected 64 lowercase hex chars).' }, 400, NO_STORE_HEADERS);
  }

  const res = await env.DB
    .prepare('SELECT * FROM profile_vault WHERE vault_hash = ?1 ORDER BY updated_utc DESC, id DESC LIMIT 15')
    .bind(vaultHash)
    .all();
  const rows = res.results || [];

  return jsonResponse({
    ok: true,
    count: rows.length,
    profiles: rows.map((r) => ({
      profileSlug: r.profile_slug,
      profileLabel: r.profile_label,
      notes: r.notes,
      bclkMhz: r.bclk_mhz,
      tuningProfile: r.tuning_profile,
      cpuName: r.cpu_name,
      cpuid: r.cpuid,
      physicalCores: r.physical_cores,
      ccds: r.ccds,
      isX3d: Boolean(r.is_x3d),
      siliconVector: r.silicon_vector,
      avgFinalCo: r.avg_final_co,
      coSummary: r.co_summary,
      pboMode: r.pbo_mode,
      pboPpt: r.pbo_ppt,
      pboTdc: r.pbo_tdc,
      pboEdc: r.pbo_edc,
      pboFmaxMhz: r.pbo_fmax_mhz,
      allCoreOpsPerSec: r.allcore_ops,
      peakTempC: r.peak_temp_c,
      lotteryTier: r.lottery_tier,
      lotteryPercentile: r.lottery_percentile,
      updatedUtc: r.updated_utc,
      payload: safeJsonParseObject(r.profile_payload_json),
    })),
  }, 200, NO_STORE_HEADERS);
}

async function handlePostVaultDelete(request, env) {
  const parsed = await readJsonObjectBody(request, MAX_VAULT_CONTROL_BYTES, NO_STORE_HEADERS);
  if (parsed.errorResponse) return parsed.errorResponse;
  const body = parsed.body;

  const vaultHash = typeof body.vaultHash === 'string' ? body.vaultHash : '';
  if (!VAULT_HASH_RE.test(vaultHash)) {
    return jsonResponse({ ok: false, error: 'Invalid vaultHash (expected 64 lowercase hex chars).' }, 400, NO_STORE_HEADERS);
  }

  let delRes;
  if (body.deleteAll === true) {
    delRes = await env.DB
      .prepare('DELETE FROM profile_vault WHERE vault_hash = ?1')
      .bind(vaultHash)
      .run();
  } else {
    const profileSlug = typeof body.profileSlug === 'string' ? body.profileSlug : '';
    if (!PROFILE_SLUG_RE.test(profileSlug)) {
      return jsonResponse({ ok: false, error: 'Invalid or missing profileSlug (required unless deleteAll is true).' }, 400, NO_STORE_HEADERS);
    }
    delRes = await env.DB
      .prepare('DELETE FROM profile_vault WHERE vault_hash = ?1 AND profile_slug = ?2')
      .bind(vaultHash, profileSlug)
      .run();
  }

  const deleted = Number(delRes?.meta?.changes ?? delRes?.changes ?? 0);
  return jsonResponse({ ok: true, deleted }, 200, NO_STORE_HEADERS);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const method = request.method.toUpperCase();
    const path = url.pathname.replace(/\/+$/, '') || '/';

    if (method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    try {
      if (method === 'GET' && (path === '/' || path === '/stats')) {
        return new Response(renderPublicStatsHtml(), {
          status: 200,
          headers: {
            'Content-Type': 'text/html; charset=utf-8',
            'Cache-Control': 'public, max-age=60',
            'X-Content-Type-Options': 'nosniff',
            'X-Frame-Options': 'DENY',
            'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'",
          },
        });
      }
      if (method === 'GET' && (path === '/b' || path === '/bios')) {
        return new Response(renderBiosCheatSheetHtml(url), {
          status: 200,
          headers: {
            'Content-Type': 'text/html; charset=utf-8',
            'Cache-Control': 'public, max-age=31536000, immutable',
            'X-Content-Type-Options': 'nosniff',
            'X-Frame-Options': 'DENY',
            'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'",
          },
        });
      }
      if (method === 'GET' && path === '/health') {
        return jsonResponse({
          ok: true,
          service: 'undervolty-telemetry',
          version: '2.7.0',
          endpoints: [
            'GET /',
            'GET /stats',
            'GET /b',
            'GET /bios',
            'GET /health',
            'GET /api/v1/stats',
            'POST /api/v1/telemetry',
            'POST /api/v1/vault/save',
            'POST /api/v1/vault/lookup',
            'POST /api/v1/vault/delete',
          ],
        });
      }
      if (method === 'POST' && path === '/api/v1/telemetry') {
        return await handlePostTelemetry(request, env, url);
      }
      if (method === 'GET' && path === '/api/v1/stats') {
        return await handleGetStats(env, url);
      }
      if (method === 'POST' && path === '/api/v1/vault/save') {
        return await handlePostVaultSave(request, env);
      }
      if (method === 'POST' && path === '/api/v1/vault/lookup') {
        return await handlePostVaultLookup(request, env);
      }
      if (method === 'POST' && path === '/api/v1/vault/delete') {
        return await handlePostVaultDelete(request, env);
      }
      return jsonResponse({ ok: false, error: `Not found: ${method} ${path}` }, 404);
    } catch (err) {
      return jsonResponse({ ok: false, error: 'Internal server error', detail: String(err?.message || err) }, 500, NO_STORE_HEADERS);
    }
  },
};

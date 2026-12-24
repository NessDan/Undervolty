// Stateless Edge-Rendered Anywhere-on-Earth Mobile UEFI BIOS Cheat-Sheet for Undervolty QR Codes
// Zero database reads/writes, zero tracking, zero external dependencies — works on cellular data away from home Wi-Fi.

const VENDOR_GUIDES = {
  A: {
    key: 'A',
    vendor: 'ASUS',
    entryKey: 'Del or F2',
    advancedKey: 'F7 (Advanced Mode)',
    expoPath: 'Ai Tweaker -> Ai Overclock Tuner (EXPO)',
    pboPath: 'Ai Tweaker -> Precision Boost Overdrive',
    coPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer',
    csPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper',
    cppcPath: 'Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores',
    saveKey: 'F10',
    pboMotherboardLabel: 'Enabled (Motherboard limits)',
    note: 'On ASUS, Ai Tweaker -> PBO = Enabled applies Motherboard limits. Or use Advanced -> AMD Overclocking -> PBO (only configure one menu, never both).',
  },
  M: {
    key: 'M',
    vendor: 'MSI',
    entryKey: 'Del',
    advancedKey: 'F7 (Advanced Mode)',
    expoPath: 'OC -> EXPO / A-XMP & UCLK DIV1 MODE (UCLK=MEMCLK)',
    pboPath: 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive',
    coPath: 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Optimizer',
    csPath: 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Shaper',
    cppcPath: 'OC -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores',
    saveKey: 'F10',
    pboMotherboardLabel: 'Motherboard',
    note: 'Press F7 for Advanced Mode, then accept the AMD Overclocking disclaimer if prompted. Set PBO = Advanced -> PBO Limits = Motherboard (or Manual).',
  },
  G: {
    key: 'G',
    vendor: 'Gigabyte',
    entryKey: 'Del',
    advancedKey: 'F2 (Advanced Mode)',
    expoPath: 'Tweaker -> Extreme Memory Profile (EXPO) & UCLK DIV1 MODE',
    pboPath: 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive',
    coPath: 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Optimizer',
    csPath: 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Shaper',
    cppcPath: 'Settings -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores',
    saveKey: 'F10',
    pboMotherboardLabel: 'Motherboard',
    note: 'Press F2 for Advanced Mode. Configure PBO/CO under Tweaker -> Advanced CPU Settings -> AMD Overclocking and avoid conflicting entries under Settings -> AMD Overclocking.',
  },
  R: {
    key: 'R',
    vendor: 'ASRock',
    entryKey: 'F2 or Del',
    advancedKey: 'F6 (Advanced Mode)',
    expoPath: 'OC Tweaker -> DRAM Profile Configuration (EXPO) & UCLK=MEMCLK',
    pboPath: 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive',
    coPath: 'OC Tweaker -> AMD Overclocking -> PBO -> Curve Optimizer',
    csPath: 'OC Tweaker -> AMD Overclocking -> PBO -> Curve Shaper',
    cppcPath: 'Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores',
    saveKey: 'F10',
    pboMotherboardLabel: 'Motherboard',
    note: 'Press F6 for Advanced Mode. Configure in OC Tweaker or Advanced -> AMD Overclocking, never both.',
  },
};

const GENERIC_GUIDE = {
  key: 'X',
  vendor: 'AM5',
  entryKey: 'Del or F2',
  advancedKey: 'Advanced Mode',
  expoPath: 'BIOS Memory -> EXPO / XMP & UCLK DIV1 MODE (UCLK=MEMCLK)',
  pboPath: 'Advanced -> AMD Overclocking -> Precision Boost Overdrive',
  coPath: 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer',
  csPath: 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Shaper',
  cppcPath: 'Advanced -> AMD CBS -> SMU Common Options -> CPPC Dynamic Preferred Cores',
  saveKey: 'F10',
  pboMotherboardLabel: 'Motherboard',
  note: 'Select your motherboard vendor above (ASUS, MSI, Gigabyte, or ASRock) for exact UEFI keys and menu paths.',
};

function escHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function safeJsonForScript(obj) {
  return JSON.stringify(obj)
    .replace(/</g, '\\u003c')
    .replace(/>/g, '\\u003e')
    .replace(/&/g, '\\u0026')
    .replace(/\u2028/g, '\\u2028')
    .replace(/\u2029/g, '\\u2029');
}

function sanitizeParamStr(val, maxLen = 48) {
  if (val === null || val === undefined) return '';
  let s = String(val).replace(/[\u0000-\u001f\u007f]/g, ' ').trim();
  if (!s) return '';
  s = s.replace(/(?<![A-Za-z0-9_])[A-Za-z]:[\\/][^\s"'<>|)]+/g, '[redacted]')
       .replace(/(?<![A-Za-z0-9_])\\\\[^\s"'<>|)]+/g, '[redacted]')
       .replace(/(?<![A-Za-z0-9_])\/(Users|home)\/[^\s"'<>|)]+/gi, '[redacted]');
  if (s.length > maxLen) s = s.slice(0, maxLen);
  return s;
}

function sanitizeTransferCodeParam(raw) {
  if (raw === null || raw === undefined) return '';
  let s = String(raw).trim().toUpperCase();
  if (!s) return '';
  s = s.replace(/^UV\s*-\s*/, '');
  const compact = s.replace(/[\s-]+/g, '');
  const stripped = (compact.length === 10 && compact.startsWith('UV')) ? compact.slice(2) : compact;
  if (/^[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{8}$/.test(stripped)) {
    return `${stripped.slice(0, 4)}-${stripped.slice(4, 8)}`;
  }
  if (/^[A-Z0-9]{8}$/.test(stripped)) {
    return `${stripped.slice(0, 4)}-${stripped.slice(4, 8)}`;
  }
  return '';
}

function resolveVendorGuide(rawVendor) {
  const v = String(rawVendor || '').trim().toUpperCase();
  if (v === 'A' || v.includes('ASUS')) return VENDOR_GUIDES.A;
  if (v === 'M' || v.includes('MSI')) return VENDOR_GUIDES.M;
  if (v === 'G' || v.includes('GIGABYTE') || v.includes('AORUS')) return VENDOR_GUIDES.G;
  if (v === 'R' || v.includes('ASROCK')) return VENDOR_GUIDES.R;
  return GENERIC_GUIDE;
}

function parseCoreOffsets(searchParams) {
  const cRaw = String(searchParams.get('c') || '').trim();
  const hRaw = String(searchParams.get('h') || '').trim();
  const clampCo = (n) => Math.max(-60, Math.min(30, Math.round(n)));

  if (cRaw) {
    const rep = /^(-?\d+)x(\d+)$/i.exec(cRaw);
    if (rep) {
      const val = clampCo(Number(rep[1]));
      const cnt = Math.max(1, Math.min(64, Number(rep[2])));
      return Array.from({ length: cnt }, () => val);
    }
    const parts = cRaw.split(',').slice(0, 64);
    const out = [];
    for (const p of parts) {
      const trimmed = p.trim();
      if (!trimmed) continue;
      const n = Number(trimmed);
      if (Number.isFinite(n)) out.push(clampCo(n));
    }
    if (out.length > 0) return out;
  }

  if (hRaw && /^[0-9a-fA-F]{2,128}$/.test(hRaw) && hRaw.length % 2 === 0) {
    const out = [];
    for (let i = 0; i < hRaw.length; i += 2) {
      const byteVal = parseInt(hRaw.slice(i, i + 2), 16);
      if (Number.isFinite(byteVal)) out.push(clampCo(byteVal - 128));
    }
    if (out.length > 0) return out;
  }

  return [];
}

function parseOptionalBclk(raw) {
  if (raw === null || raw === undefined) return null;
  const trimmed = String(raw).trim();
  if (!trimmed) return null;
  const n = Number(trimmed);
  if (!Number.isFinite(n) || n < 90 || n > 135) return null;
  return Math.round(n * 100) / 100;
}

export function renderBiosCheatSheetHtml(urlObj) {
  const sp = urlObj.searchParams;
  const guide = resolveVendorGuide(sp.get('v'));

  const tStr = String(sp.get('t') || '').trim();
  const tRaw = tStr ? Number(tStr) : NaN;
  const thermalCapC = Number.isFinite(tRaw) && tRaw >= 60 && tRaw <= 105 ? Math.round(tRaw) : 92;

  const pStr = String(sp.get('p') || '').trim();
  const pRaw = pStr ? Number(pStr) : NaN;
  const pboPpt = Number.isFinite(pRaw) && pRaw > 0 && pRaw <= 500 ? Math.round(pRaw) : 0;

  const cpuLabel = sanitizeParamStr(sp.get('cpu'), 36);
  const bclkMhz = parseOptionalBclk(sp.get('b'));
  const isEclk = bclkMhz !== null && (bclkMhz > 100.5 || bclkMhz < 99.5);
  const bclkText = bclkMhz !== null
    ? (Number.isInteger(bclkMhz) ? `${bclkMhz.toFixed(1)} MHz` : `${bclkMhz} MHz`)
    : '';
  const curveShaper = sanitizeParamStr(sp.get('cs'), 40);
  const profileLabel = sanitizeParamStr(sp.get('n'), 64);
  const transferCode = sanitizeTransferCodeParam(sp.get('code'));
  const offsets = parseCoreOffsets(sp);
  const modeParam = String(sp.get('m') || '').trim().toLowerCase();
  const isSetupMode = modeParam === 'setup' || offsets.length === 0;
  const dimmRaw = Number(sp.get('d') || 0);
  const dimmCount = Number.isFinite(dimmRaw) && dimmRaw >= 1 && dimmRaw <= 8 ? Math.round(dimmRaw) : 0;
  const supportsFmax = String(sp.get('fmax') || '1').trim() !== '0';
  const isDualCcdX3d = String(sp.get('x3d') || '').trim() === '2';

  const setupSteps = isSetupMode
    ? [
        {
          id: 'expo',
          title: '1. Memory Speed (EXPO)',
          target: dimmCount >= 4 ? 'EXPO • 5200-5400 (1:1)' : 'EXPO I • 6000 (1:1 UCLK=MEMCLK)',
          pathKey: 'expoPath',
          path: guide.expoPath,
          detail: dimmCount >= 4
            ? '4 sticks put extra load on the memory controller — start at 5200-5400 MT/s in 1:1 mode.'
            : 'Enable EXPO I and verify UCLK=MEMCLK (1:1) with CPU SOC <= 1.25V.',
        },
        {
          id: 'pbo',
          title: '2. AMD Boost (PBO)',
          target: supportsFmax ? (guide.pboMotherboardLabel + ' • +200 MHz') : 'Motherboard Limits (No +200)',
          pathKey: 'pboPath',
          path: guide.pboPath,
          detail: supportsFmax
            ? 'Set PBO Limits to Motherboard/Enabled and Max CPU Boost Clock Override to +200 MHz.'
            : '7000X3D locks max boost override — set PBO Limits to Motherboard and leave boost override Auto.',
        },
        {
          id: 'co',
          title: '3. Starting Curve Optimizer',
          target: 'Disabled / 0',
          pathKey: 'coPath',
          path: guide.coPath,
          detail: 'Start clean at stock 0 so Undervolty tests every core accurately from a known baseline.',
        },
        ...(isDualCcdX3d
          ? [{
              id: 'cppc',
              title: '4. 3D V-Cache Game Parking',
              target: 'Auto (or Driver)',
              pathKey: 'cppcPath',
              path: guide.cppcPath,
              detail: 'Keep CPPC Dynamic Preferred Cores on Auto (or Driver) and install the AMD Chipset Driver in Windows.',
            }]
          : []),
      ]
    : [];

  const pboLabel = pboPpt > 0 ? `Manual (${pboPpt}W PPT)` : guide.pboMotherboardLabel;
  const pboChipValue = pboPpt > 0 ? `${pboPpt}W PPT` : (guide.key === 'A' ? 'Enabled (MB)' : 'Motherboard');

  const metaChipsHtml = [
    cpuLabel ? `<span class="meta-chip cpu">CPU: <strong>${escHtml(cpuLabel)}</strong></span>` : '',
    bclkText ? `<span class="meta-chip${isEclk ? ' eclk' : ''}">BCLK: <strong>${escHtml(bclkText)}</strong></span>` : '',
    curveShaper ? `<span class="meta-chip cs">CS: <strong>${escHtml(curveShaper)}</strong></span>` : '',
    `<span class="meta-chip">PBO: <strong id="metaPboVal">${escHtml(pboChipValue)}</strong></span>`,
    isSetupMode ? `<span class="meta-chip">Boost: <strong>${supportsFmax ? '+200 MHz' : 'Auto (Locked)'}</strong></span>` : `<span class="meta-chip">Cap: <strong>${thermalCapC}&deg;C</strong></span>`,
    `<span class="meta-chip">Save: <strong id="metaSaveKey">${escHtml(guide.saveKey)}</strong></span>`,
  ].filter(Boolean).join('');

  const codeCardHtml = transferCode
    ? `<div class="code-banner" id="transferCodeBanner">
        <div class="code-left">
          <div class="code-k">Cloud Transfer Code</div>
          <div class="code-v" id="transferCodeVal">${escHtml(transferCode)}</div>
        </div>
        <button type="button" class="code-btn" id="copyCodeBtn" onclick="copyTransferCode()">Copy Code</button>
      </div>`
    : '';

  const profileLineHtml = profileLabel
    ? `<div class="prof-line" id="profileLabel">${escHtml(profileLabel)}</div>`
    : '';

  const bclkStepHtml = isEclk
    ? `<li>Set <strong>Async eCLK / BCLK2</strong> = <code>${escHtml(bclkText)}</code> before entering Curve Optimizer.</li>`
    : '';

  const csStepHtml = curveShaper
    ? `<li><em>Zen 5 Curve Shaper:</em> Open <code id="guideCsPath">${escHtml(guide.csPath)}</code> &rarr; apply <strong>${escHtml(curveShaper)}</strong> (keep Low Temp at <code>0</code>).</li>`
    : '';

  const vendorButtonsHtml = ['A', 'M', 'G', 'R'].map((k) => {
    const g = VENDOR_GUIDES[k];
    const active = guide.key === k;
    return `<button type="button" class="v-btn${active ? ' active' : ''}" data-vendor="${k}" aria-pressed="${active ? 'true' : 'false'}" onclick="selectVendor('${k}')">${escHtml(g.vendor)}</button>`;
  }).join('');

  const rowsHtml = isSetupMode
    ? setupSteps.map((st) => `<button type="button" class="core-row setup-row" data-step="${escHtml(st.id)}" onclick="toggleCore(this)">
          <span class="check-box" aria-hidden="true"></span>
          <span class="setup-body">
            <span class="setup-top">
              <span class="core-name">${escHtml(st.title)}</span>
              <span class="core-badge" id="setupTarget_${escHtml(st.id)}">${escHtml(st.target)}</span>
            </span>
            <span class="setup-path" id="setupPath_${escHtml(st.id)}">${escHtml(st.path)}</span>
            <span class="setup-detail">${escHtml(st.detail)}</span>
          </span>
        </button>`).join('')
    : offsets.map((val, idx) => {
        const sign = val < 0 ? 'Negative' : (val > 0 ? 'Positive' : 'Stock');
        const mag = Math.abs(val);
        const signedStr = val > 0 ? `+${val}` : `${val}`;
        const badgeCls = val > 0 ? 'core-badge pos' : (val === 0 ? 'core-badge zero' : 'core-badge');
        const valText = val === 0 ? 'Stock <strong>0</strong>' : `${sign} <strong>${mag}</strong>`;
        return `<button type="button" class="core-row" data-core="${idx}" onclick="toggleCore(this)">
          <span class="check-box" aria-hidden="true"></span>
          <span class="core-name">Core ${idx}</span>
          <span class="core-val">${valText}</span>
          <span class="${badgeCls}">${signedStr}</span>
        </button>`;
      }).join('');

  const clientState = {
    activeVendor: guide.key,
    vendors: VENDOR_GUIDES,
    generic: GENERIC_GUIDE,
    isSetupMode,
    dimmCount,
    supportsFmax,
    isDualCcdX3d,
    setupCount: setupSteps.length,
    pboPpt,
    thermalCapC,
    cpuLabel,
    bclkText,
    curveShaper,
    profileLabel,
    transferCode,
    offsets,
  };

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
<title>Undervolty BIOS Cheat-Sheet — ${escHtml(guide.vendor)}</title>
<style>
  :root {
    --bg:#090d16; --card:#121a2b; --surface:#0d1525; --border:#24324d; --text:#f1f5f9;
    --muted:#94a3b8; --accent:#38bdf8; --green:#34d399; --amber:#fbbf24; --orange:#fb923c; --purple:#c084fc;
  }
  * { box-sizing:border-box; -webkit-tap-highlight-color:transparent; }
  html, body { max-width:100%; overflow-x:hidden; }
  body { margin:0; padding:14px 12px 34px; font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif; background:radial-gradient(circle at top right,#111f38 0%,var(--bg) 55%); color:var(--text); line-height:1.45; min-height:100vh; }
  .wrap { max-width:520px; width:100%; margin:0 auto; }
  .hdr { display:flex; align-items:center; justify-content:space-between; gap:8px; margin-bottom:10px; }
  .brand { display:flex; align-items:center; gap:9px; min-width:0; }
  .uv-logo { width:36px; height:36px; flex:0 0 36px; display:block; }
  .brand-txt { min-width:0; }
  h1 { margin:0; font-size:17.5px; font-weight:800; letter-spacing:-0.02em; line-height:1.15; white-space:nowrap; }
  .brand-sub { font-size:11.5px; color:var(--muted); margin-top:1px; white-space:nowrap; }
  .pill { font-size:11.5px; font-weight:700; padding:4px 9px; border-radius:999px; background:rgba(56,189,248,.14); border:1px solid rgba(56,189,248,.42); color:#7dd3fc; white-space:nowrap; flex-shrink:0; }
  .prof-line { font-size:13.5px; font-weight:700; color:#e2e8f0; margin-bottom:6px; overflow-wrap:anywhere; }
  .sub { font-size:12.5px; color:var(--muted); margin-bottom:12px; }
  .code-banner { display:flex; align-items:center; justify-content:space-between; gap:10px; padding:11px 12px; border-radius:13px; background:linear-gradient(135deg,rgba(14,165,233,.16),rgba(56,189,248,.07)); border:1px solid rgba(56,189,248,.45); margin-bottom:12px; }
  .code-left { min-width:0; }
  .code-k { font-size:10.5px; font-weight:700; letter-spacing:.07em; text-transform:uppercase; color:#7dd3fc; white-space:nowrap; }
  .code-v { font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:19px; font-weight:800; letter-spacing:.08em; color:#fff; white-space:nowrap; margin-top:1px; }
  .code-btn { border:1px solid rgba(56,189,248,.55); background:rgba(14,165,233,.22); color:#e0f2fe; border-radius:9px; padding:8px 11px; font-size:12.5px; font-weight:700; cursor:pointer; white-space:nowrap; flex-shrink:0; }
  .code-btn.copied { background:rgba(52,211,153,.24); border-color:rgba(52,211,153,.6); color:#a7f3d0; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:14px; padding:13px; margin-bottom:13px; }
  .card h2 { margin:0 0 9px; font-size:13px; text-transform:uppercase; letter-spacing:.05em; color:#cbd5e1; }
  .vendor-switch { display:grid; grid-template-columns:repeat(4,minmax(0,1fr)); gap:6px; margin-bottom:11px; }
  .v-btn { min-width:0; border:1px solid var(--border); background:var(--surface); color:var(--muted); border-radius:9px; padding:8px 4px; font-size:12.5px; font-weight:700; cursor:pointer; text-align:center; white-space:nowrap; transition:all .12s ease; }
  .v-btn.active { background:rgba(56,189,248,.18); border-color:var(--accent); color:#e0f2fe; box-shadow:0 0 0 1px rgba(56,189,248,.22) inset; }
  .steps { margin:0; padding-left:18px; font-size:13px; color:#dbeafe; }
  .steps li { margin-bottom:7px; overflow-wrap:anywhere; }
  .steps code { background:#0b1220; color:#7dd3fc; padding:2px 5px; border-radius:5px; font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:12px; overflow-wrap:anywhere; word-break:break-word; }
  .meta-row { display:flex; gap:6px; flex-wrap:wrap; margin-top:10px; }
  .meta-chip { font-size:11.5px; padding:4px 8px; border-radius:8px; background:#0b1220; border:1px solid var(--border); color:#cbd5e1; white-space:nowrap; }
  .meta-chip strong { color:#f8fafc; }
  .meta-chip.cpu { border-color:rgba(56,189,248,.4); background:rgba(56,189,248,.1); color:#bae6fd; }
  .meta-chip.eclk { border-color:rgba(251,146,60,.45); background:rgba(251,146,60,.12); color:#fed7aa; }
  .meta-chip.cs { border-color:rgba(192,132,252,.45); background:rgba(192,132,252,.12); color:#e9d5ff; }
  .progress-bar { font-size:12px; color:var(--green); font-weight:600; margin-bottom:10px; display:flex; justify-content:space-between; align-items:center; gap:8px; flex-wrap:wrap; }
  .core-list { display:flex; flex-direction:column; gap:7px; }
  .core-row { width:100%; display:grid; grid-template-columns:22px 62px minmax(0,1fr) auto; align-items:center; gap:8px; padding:11px 11px; border-radius:11px; border:1px solid var(--border); background:var(--surface); color:var(--text); font-size:14.5px; cursor:pointer; text-align:left; transition:all .12s ease; }
  .core-row.setup-row { grid-template-columns:22px minmax(0,1fr); align-items:flex-start; gap:10px; }
  .setup-body { display:flex; flex-direction:column; gap:4px; min-width:0; }
  .setup-top { display:flex; align-items:center; justify-content:space-between; gap:8px; flex-wrap:wrap; }
  .setup-path { font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:11.5px; color:#7dd3fc; background:#0b1220; border:1px solid rgba(56,189,248,.22); border-radius:6px; padding:3px 7px; overflow-wrap:anywhere; }
  .setup-detail { font-size:12px; color:var(--muted); line-height:1.4; }
  .core-row.done { background:rgba(52,211,153,.14); border-color:rgba(52,211,153,.55); }
  .check-box { width:20px; height:20px; border-radius:6px; border:2px solid #475569; display:inline-flex; align-items:center; justify-content:center; font-size:13px; font-weight:800; color:#052e16; flex-shrink:0; }
  .core-row.done .check-box { background:var(--green); border-color:var(--green); }
  .core-row.done .check-box::after { content:"\\2713"; }
  .core-name { font-weight:700; color:#e2e8f0; white-space:nowrap; }
  .core-val { color:#cbd5e1; font-size:14px; white-space:nowrap; }
  .core-val strong { color:#fff; font-size:15.5px; }
  .core-badge { font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-weight:700; font-size:13px; padding:3px 8px; border-radius:6px; background:rgba(52,211,153,.14); color:var(--green); white-space:nowrap; }
  .core-badge.pos { background:rgba(251,146,60,.16); color:var(--orange); }
  .core-badge.zero { background:rgba(148,163,184,.14); color:var(--muted); }
  .btn-row { display:flex; gap:8px; margin-top:12px; }
  .btn { flex:1; min-width:0; border:none; border-radius:11px; padding:12px 12px; font-size:14px; font-weight:700; cursor:pointer; background:linear-gradient(135deg,#0284c7,#2563eb); color:#fff; white-space:nowrap; }
  .btn.sec { flex:0 0 auto; background:#1e293b; border:1px solid var(--border); color:#cbd5e1; }
  .toast { display:none; margin-top:10px; padding:8px 11px; border-radius:9px; font-size:12.5px; background:rgba(52,211,153,.15); border:1px solid rgba(52,211,153,.45); color:#a7f3d0; text-align:center; }
  .note { font-size:12px; color:var(--muted); margin-top:9px; line-height:1.45; }
  .empty { text-align:center; color:var(--muted); padding:16px 8px; font-size:13.5px; }
</style>
</head>
<body>
<div class="wrap">
  <div class="hdr">
    <div class="brand">
      <svg class="uv-logo" viewBox="0 0 64 64" width="36" height="36" aria-hidden="true" focusable="false">
        <defs>
          <linearGradient id="uvBiosBg" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stop-color="#141e30" />
            <stop offset="100%" stop-color="#0b0f17" />
          </linearGradient>
          <linearGradient id="uvBiosBolt" x1="0" y1="0.14" x2="0" y2="0.86">
            <stop offset="0%" stop-color="#ffffff" />
            <stop offset="100%" stop-color="#38bdf8" />
          </linearGradient>
        </defs>
        <rect x="2" y="2" width="60" height="60" rx="15" fill="url(#uvBiosBg)" stroke="#38bdf8" stroke-opacity="0.78" stroke-width="2.6" />
        <polygon points="36.5,9 17.3,34.6 31.4,34.6 26.9,55 47.4,28.2 33.3,28.2" fill="url(#uvBiosBolt)" />
      </svg>
      <div class="brand-txt">
        <h1>Undervolty BIOS</h1>
        <div class="brand-sub">${isSetupMode ? 'Pre-Flight Quick BIOS Setup' : 'Standalone UEFI Cheat-Sheet'}</div>
      </div>
    </div>
    <span class="pill" id="vendorPill">${escHtml(guide.vendor)} UEFI</span>
  </div>
  ${profileLineHtml}
  <div class="sub">${isSetupMode ? 'Stays open on your phone while restarting into UEFI BIOS. Tap each setting as you apply it, then press F10 to Save &amp; Restart.' : 'Works offline on cellular anywhere. Keep this tab open while entering UEFI BIOS and tap each core as you enter it.'}</div>
  ${codeCardHtml}

  <div class="card">
    <h2>1. Motherboard &amp; Menu Path</h2>
    <div class="vendor-switch" id="vendorSwitcher" role="group" aria-label="Motherboard Vendor">
      ${vendorButtonsHtml}
    </div>
    <ol class="steps">
      <li>Reboot PC &amp; press <strong id="guideEntryKey">${escHtml(guide.entryKey)}</strong> &rarr; <strong id="guideAdvKey">${escHtml(guide.advancedKey)}</strong>.</li>
      ${isSetupMode
        ? `<li>Complete the checklist below, then press <strong id="guideSaveKeyStep">${escHtml(guide.saveKey)}</strong> to <strong>Save &amp; Restart</strong> into Windows.</li>
           <li>Open Undervolty after reboot &mdash; click <strong>Re-Check Now</strong> to verify your BIOS changes.</li>`
        : `${bclkStepHtml}
      <li>Open <code id="guidePboPath">${escHtml(guide.pboPath)}</code>.</li>
      <li>Set <strong>PBO Limits</strong> = <code id="guidePboLimits">${escHtml(pboLabel)}</code> and <strong>Platform Thermal Throttle Limit</strong> = <code>${thermalCapC}&deg;C</code>.</li>
      <li>Open <code id="guideCoPath">${escHtml(guide.coPath)}</code> &rarr; set <strong>Per Core</strong>.</li>
      ${csStepHtml}`}
    </ol>
    <div class="meta-row">${metaChipsHtml}</div>
    <div class="note" id="guideNote">${escHtml(guide.note)}</div>
  </div>

  <div class="card">
    <h2>${isSetupMode ? '2. Quick BIOS Setup Checklist' : '2. Per-Core Curve Optimizer Values'}</h2>
    <div class="progress-bar">
      <span id="doneCount">${isSetupMode ? `0 / ${setupSteps.length} steps ready` : `0 / ${offsets.length} cores entered`}</span>
      <span style="color:var(--muted);font-weight:500;">Tap a row to check off</span>
    </div>
    <div class="core-list" id="coreList">${rowsHtml}</div>
    <div class="btn-row">
      <button type="button" class="btn" onclick="copyAll()">${isSetupMode ? 'Copy Checklist' : 'Copy BIOS Values'}</button>
      <button type="button" class="btn sec" onclick="resetChecks()">Reset</button>
    </div>
    <div class="toast" id="copyToast"></div>
  </div>
</div>
<script>
const STATE = ${safeJsonForScript(clientState)};
function getGuide(key) {
  return STATE.vendors[key] || STATE.generic;
}
function buildCopyText() {
  const g = getGuide(STATE.activeVendor);
  if (STATE.isSetupMode) {
    const parts = ['Undervolty ' + g.vendor + ' Pre-Flight BIOS Setup'];
    if (STATE.cpuLabel) parts.push('CPU:' + STATE.cpuLabel);
    parts.push('1) EXPO: ' + g.expoPath + (STATE.dimmCount >= 4 ? ' (5200-5400 1:1)' : ' (EXPO I 6000 1:1)'));
    parts.push('2) PBO: ' + g.pboPath + ' (' + (STATE.supportsFmax ? (g.pboMotherboardLabel + ' +200 MHz') : 'Motherboard Limits') + ')');
    parts.push('3) CO: ' + g.coPath + ' (Disabled / 0)');
    if (STATE.isDualCcdX3d) parts.push('4) CPPC: ' + g.cppcPath + ' (Auto or Driver + AMD Chipset Driver)');
    parts.push('Save: ' + g.saveKey);
    return parts.join(' | ');
  }
  const pboTxt = STATE.pboPpt > 0 ? ('Manual (' + STATE.pboPpt + 'W PPT)') : g.pboMotherboardLabel;
  const parts = ['Undervolty ' + g.vendor + ' BIOS'];
  if (STATE.cpuLabel) parts.push('CPU:' + STATE.cpuLabel);
  if (STATE.bclkText) parts.push('BCLK:' + STATE.bclkText);
  if (STATE.profileLabel) parts.push(STATE.profileLabel);
  if (STATE.offsets.length) {
    parts.push(STATE.offsets.map((v, i) => 'C' + i + ':' + (v > 0 ? '+' + v : v)).join(' '));
  }
  if (STATE.curveShaper) parts.push('CS:' + STATE.curveShaper);
  parts.push('PBO:' + pboTxt);
  parts.push('Cap:' + STATE.thermalCapC + 'C');
  if (STATE.transferCode) parts.push('Code:' + STATE.transferCode);
  return parts.join(' | ');
}
function selectVendor(key) {
  const g = getGuide(key);
  STATE.activeVendor = g.key;
  const pboTxt = STATE.pboPpt > 0 ? ('Manual (' + STATE.pboPpt + 'W PPT)') : g.pboMotherboardLabel;
  const pboChip = STATE.pboPpt > 0 ? (STATE.pboPpt + 'W PPT') : (g.key === 'A' ? 'Enabled (MB)' : 'Motherboard');
  const setTxt = (id, val) => { const el = document.getElementById(id); if (el) el.textContent = val; };
  setTxt('vendorPill', g.vendor + ' UEFI');
  setTxt('guideEntryKey', g.entryKey);
  setTxt('guideAdvKey', g.advancedKey);
  setTxt('guideSaveKeyStep', g.saveKey);
  setTxt('guidePboPath', g.pboPath);
  setTxt('guidePboLimits', pboTxt);
  setTxt('guideCoPath', g.coPath);
  setTxt('guideCsPath', g.csPath);
  setTxt('setupPath_expo', g.expoPath);
  setTxt('setupPath_pbo', g.pboPath);
  setTxt('setupPath_co', g.coPath);
  setTxt('setupPath_cppc', g.cppcPath);
  if (STATE.isSetupMode && STATE.supportsFmax) {
    setTxt('setupTarget_pbo', g.pboMotherboardLabel + ' • +200 MHz');
  }
  setTxt('guideNote', g.note);
  setTxt('metaPboVal', pboChip);
  setTxt('metaSaveKey', g.saveKey);
  document.title = (STATE.isSetupMode ? 'Undervolty Quick BIOS Setup — ' : 'Undervolty BIOS Cheat-Sheet — ') + g.vendor;
  document.querySelectorAll('#vendorSwitcher .v-btn').forEach((btn) => {
    const isAct = btn.getAttribute('data-vendor') === g.key;
    btn.classList.toggle('active', isAct);
    btn.setAttribute('aria-pressed', isAct ? 'true' : 'false');
  });
  updateCount();
}
function updateCount() {
  const done = document.querySelectorAll('.core-row.done').length;
  const total = STATE.isSetupMode ? STATE.setupCount : STATE.offsets.length;
  const g = getGuide(STATE.activeVendor);
  const el = document.getElementById('doneCount');
  if (el) {
    if (STATE.isSetupMode) {
      el.textContent = done + ' / ' + total + (done === total && total > 0 ? ' steps ready — press ' + g.saveKey + ' to Save & Restart!' : ' steps ready');
    } else {
      el.textContent = done + ' / ' + total + (done === total && total > 0 ? ' cores entered — press ' + g.saveKey + ' to Save!' : ' cores entered');
    }
  }
}
function toggleCore(btn) {
  btn.classList.toggle('done');
  updateCount();
}
function resetChecks() {
  document.querySelectorAll('.core-row.done').forEach((el) => el.classList.remove('done'));
  updateCount();
}
async function copyText(str) {
  try {
    await navigator.clipboard.writeText(str);
    return true;
  } catch {
    const ta = document.createElement('textarea');
    ta.value = str;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand('copy'); } catch {}
    ta.remove();
    return true;
  }
}
async function copyTransferCode() {
  if (!STATE.transferCode) return;
  await copyText(STATE.transferCode);
  const btn = document.getElementById('copyCodeBtn');
  if (btn) {
    btn.textContent = 'Copied!';
    btn.classList.add('copied');
    setTimeout(() => {
      btn.textContent = 'Copy Code';
      btn.classList.remove('copied');
    }, 2000);
  }
}
async function copyAll() {
  const t = document.getElementById('copyToast');
  await copyText(buildCopyText());
  if (t) {
    t.textContent = 'Copied BIOS values to clipboard!';
    t.style.display = 'block';
    setTimeout(() => { t.style.display = 'none'; }, 2400);
  }
}
</script>
</body>
</html>`;
}

// Stateless Edge-Rendered Mobile UEFI BIOS Entry Cheat-Sheet for Undervolty QR Codes
// Zero database reads/writes, zero tracking, cached offline on phone once opened.

function escHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function resolveVendorGuide(rawVendor) {
  const v = String(rawVendor || '').trim().toUpperCase();
  if (v === 'A' || v.includes('ASUS')) {
    return {
      vendor: 'ASUS',
      entryKey: 'Del or F2 -> F7 (Advanced Mode)',
      pboPath: 'Ai Tweaker -> Precision Boost Overdrive',
      coPath: 'Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer',
      saveKey: 'F10',
      note: 'Or Advanced -> AMD Overclocking -> PBO (only configure one menu).',
    };
  }
  if (v === 'M' || v.includes('MSI')) {
    return {
      vendor: 'MSI',
      entryKey: 'Del -> F7 (Advanced Mode)',
      pboPath: 'OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive',
      coPath: 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Optimizer',
      saveKey: 'F10',
      note: 'Accept the AMD Overclocking disclaimer if prompted.',
    };
  }
  if (v === 'G' || v.includes('GIGABYTE') || v.includes('AORUS')) {
    return {
      vendor: 'Gigabyte',
      entryKey: 'Del -> F2 (Advanced Mode)',
      pboPath: 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive',
      coPath: 'Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Optimizer',
      saveKey: 'F10',
      note: 'Avoid setting conflicting PBO/CO entries under Settings -> AMD Overclocking.',
    };
  }
  if (v === 'R' || v.includes('ASROCK')) {
    return {
      vendor: 'ASRock',
      entryKey: 'F2 or Del -> F6 (Advanced Mode)',
      pboPath: 'OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive',
      coPath: 'OC Tweaker -> AMD Overclocking -> PBO -> Curve Optimizer',
      saveKey: 'F10',
      note: 'Configure in OC Tweaker or Advanced -> AMD Overclocking, not both.',
    };
  }
  return {
    vendor: 'AM5',
    entryKey: 'Del or F2 -> Advanced Mode',
    pboPath: 'Advanced -> AMD Overclocking -> Precision Boost Overdrive',
    coPath: 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer',
    saveKey: 'F10',
    note: 'Exact top-level tab names vary by motherboard vendor.',
  };
}

function parseCoreOffsets(searchParams) {
  const cRaw = String(searchParams.get('c') || '').trim();
  const hRaw = String(searchParams.get('h') || '').trim();
  const clampCo = (n) => Math.max(-60, Math.min(20, Math.round(n)));

  if (cRaw) {
    const rep = /^(-?\d+)x(\d+)$/i.exec(cRaw);
    if (rep) {
      const val = clampCo(Number(rep[1]));
      const cnt = Math.max(1, Math.min(32, Number(rep[2])));
      return Array.from({ length: cnt }, () => val);
    }
    const parts = cRaw.split(',').slice(0, 32);
    const out = [];
    for (const p of parts) {
      const n = Number(p.trim());
      if (Number.isFinite(n)) out.push(clampCo(n));
    }
    if (out.length > 0) return out;
  }

  if (hRaw && /^[0-9a-fA-F]{2,64}$/.test(hRaw) && hRaw.length % 2 === 0) {
    const out = [];
    for (let i = 0; i < hRaw.length; i += 2) {
      const byteVal = parseInt(hRaw.slice(i, i + 2), 16);
      if (Number.isFinite(byteVal)) out.push(clampCo(byteVal - 128));
    }
    if (out.length > 0) return out;
  }

  return [];
}

export function renderBiosCheatSheetHtml(urlObj) {
  const sp = urlObj.searchParams;
  const guide = resolveVendorGuide(sp.get('v'));
  const tRaw = Number(sp.get('t'));
  const thermalCapC = Number.isFinite(tRaw) && tRaw >= 60 && tRaw <= 105 ? Math.round(tRaw) : 92;
  const pRaw = Number(sp.get('p'));
  const pboPpt = Number.isFinite(pRaw) && pRaw > 0 && pRaw <= 400 ? Math.round(pRaw) : 0;
  const offsets = parseCoreOffsets(sp);

  const pboLabel = pboPpt > 0 ? `Manual (${pboPpt}W PPT)` : 'Motherboard';
  const copySummary = offsets.length
    ? `Undervolty ${guide.vendor} BIOS | ${offsets.map((v, i) => `C${i}:${v > 0 ? '+' + v : v}`).join(' ')} | PBO:${pboLabel} | Cap:${thermalCapC}C`
    : `Undervolty ${guide.vendor} BIOS | PBO:${pboLabel} | Cap:${thermalCapC}C`;

  const rowsHtml = offsets.length
    ? offsets.map((val, idx) => {
        const sign = val <= 0 ? 'Negative' : 'Positive';
        const mag = Math.abs(val);
        const signedStr = val > 0 ? `+${val}` : `${val}`;
        return `<button type="button" class="core-row" data-core="${idx}" onclick="toggleCore(this)">
          <span class="check-box" aria-hidden="true"></span>
          <span class="core-name">Core ${idx}</span>
          <span class="core-val">${sign} <strong>${mag}</strong></span>
          <span class="core-badge">${signedStr}</span>
        </button>`;
      }).join('')
    : '<div class="empty">No Curve Optimizer values were passed in the QR link.</div>';

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
<title>Undervolty BIOS Cheat-Sheet — ${escHtml(guide.vendor)}</title>
<style>
  :root {
    --bg:#090d16; --card:#121a2b; --border:#24324d; --text:#f1f5f9;
    --muted:#94a3b8; --accent:#38bdf8; --green:#34d399; --amber:#fbbf24;
  }
  * { box-sizing:border-box; -webkit-tap-highlight-color:transparent; }
  body { margin:0; padding:16px 14px 36px; font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif; background:var(--bg); color:var(--text); line-height:1.45; }
  .wrap { max-width:520px; margin:0 auto; }
  .hdr { display:flex; align-items:center; justify-content:space-between; gap:10px; margin-bottom:12px; }
  h1 { margin:0; font-size:20px; letter-spacing:-0.02em; }
  .pill { font-size:12px; font-weight:700; padding:4px 10px; border-radius:999px; background:rgba(56,189,248,.14); border:1px solid rgba(56,189,248,.4); color:#7dd3fc; white-space:nowrap; }
  .sub { font-size:13px; color:var(--muted); margin-bottom:14px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:14px; padding:14px; margin-bottom:14px; }
  .card h2 { margin:0 0 8px; font-size:14px; text-transform:uppercase; letter-spacing:.05em; color:#cbd5e1; }
  .steps { margin:0; padding-left:18px; font-size:13.5px; color:#dbeafe; }
  .steps li { margin-bottom:7px; }
  code { background:#0b1220; color:#7dd3fc; padding:2px 6px; border-radius:5px; font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:12.5px; }
  .meta-row { display:flex; gap:8px; flex-wrap:wrap; margin-top:10px; }
  .meta-chip { font-size:12px; padding:4px 9px; border-radius:8px; background:#0b1220; border:1px solid var(--border); color:#cbd5e1; }
  .progress-bar { font-size:12.5px; color:var(--green); font-weight:600; margin-bottom:10px; display:flex; justify-content:space-between; align-items:center; }
  .core-list { display:flex; flex-direction:column; gap:8px; }
  .core-row { width:100%; display:grid; grid-template-columns:26px 76px 1fr auto; align-items:center; gap:8px; padding:12px 13px; border-radius:11px; border:1px solid var(--border); background:#0d1525; color:var(--text); font-size:15px; cursor:pointer; text-align:left; transition:all .12s ease; }
  .core-row.done { background:rgba(52,211,153,.14); border-color:rgba(52,211,153,.55); }
  .check-box { width:20px; height:20px; border-radius:6px; border:2px solid #475569; display:inline-flex; align-items:center; justify-content:center; font-size:13px; font-weight:800; color:#052e16; }
  .core-row.done .check-box { background:var(--green); border-color:var(--green); }
  .core-row.done .check-box::after { content:"\\2713"; }
  .core-name { font-weight:700; color:#e2e8f0; }
  .core-val { color:#cbd5e1; font-size:14.5px; }
  .core-val strong { color:#fff; font-size:16px; }
  .core-badge { font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-weight:700; font-size:13px; padding:3px 8px; border-radius:6px; background:rgba(52,211,153,.14); color:var(--green); }
  .btn-row { display:flex; gap:8px; margin-top:12px; }
  .btn { flex:1; border:none; border-radius:11px; padding:13px 14px; font-size:14.5px; font-weight:700; cursor:pointer; background:linear-gradient(135deg,#0284c7,#2563eb); color:#fff; }
  .btn.sec { flex:0 0 auto; background:#1e293b; border:1px solid var(--border); color:#cbd5e1; }
  .toast { display:none; margin-top:10px; padding:9px 12px; border-radius:9px; font-size:13px; background:rgba(52,211,153,.15); border:1px solid rgba(52,211,153,.45); color:#a7f3d0; text-align:center; }
  .note { font-size:12px; color:var(--muted); margin-top:8px; }
  .empty { text-align:center; color:var(--muted); padding:16px 8px; font-size:14px; }
</style>
</head>
<body>
<div class="wrap">
  <div class="hdr">
    <h1>&#9889; Undervolty BIOS Card</h1>
    <span class="pill">${escHtml(guide.vendor)} UEFI</span>
  </div>
  <div class="sub">Keep this tab open on your phone while rebooting into UEFI BIOS. Tap each core as you enter it!</div>

  <div class="card">
    <h2>1. Navigate to Curve Optimizer</h2>
    <ol class="steps">
      <li>Reboot PC &amp; press <strong>${escHtml(guide.entryKey)}</strong>.</li>
      <li>Open <code>${escHtml(guide.pboPath)}</code>.</li>
      <li>Set <strong>PBO Limits</strong> = <code>${escHtml(pboLabel)}</code> and <strong>Platform Thermal Throttle Limit</strong> = <code>${thermalCapC}&deg;C</code>.</li>
      <li>Open <code>${escHtml(guide.coPath)}</code> &rarr; set <strong>Per Core</strong>.</li>
    </ol>
    <div class="meta-row">
      <span class="meta-chip">PBO: <strong>${escHtml(pboLabel)}</strong></span>
      <span class="meta-chip">Thermal Cap: <strong>${thermalCapC}&deg;C</strong></span>
      <span class="meta-chip">Save &amp; Exit: <strong>${escHtml(guide.saveKey)}</strong></span>
    </div>
    <div class="note">${escHtml(guide.note)}</div>
  </div>

  <div class="card">
    <h2>2. Per-Core Curve Optimizer Values</h2>
    <div class="progress-bar">
      <span id="doneCount">0 / ${offsets.length} cores entered</span>
      <span style="color:var(--muted);font-weight:500;">Tap a row to check off</span>
    </div>
    <div class="core-list" id="coreList">${rowsHtml}</div>
    <div class="btn-row">
      <button type="button" class="btn" onclick="copyAll()">Copy BIOS Values</button>
      <button type="button" class="btn sec" onclick="resetChecks()">Reset</button>
    </div>
    <div class="toast" id="copyToast"></div>
  </div>
</div>
<script>
const COPY_TEXT = ${JSON.stringify(copySummary)};
const TOTAL = ${offsets.length};
function updateCount() {
  const done = document.querySelectorAll('.core-row.done').length;
  const el = document.getElementById('doneCount');
  if (el) el.textContent = done + ' / ' + TOTAL + (done === TOTAL && TOTAL > 0 ? ' cores entered — press ${escHtml(guide.saveKey)} to Save!' : ' cores entered');
}
function toggleCore(btn) {
  btn.classList.toggle('done');
  updateCount();
}
function resetChecks() {
  document.querySelectorAll('.core-row.done').forEach(el => el.classList.remove('done'));
  updateCount();
}
async function copyAll() {
  const t = document.getElementById('copyToast');
  try {
    await navigator.clipboard.writeText(COPY_TEXT);
    t.textContent = 'Copied to clipboard!';
  } catch {
    const ta = document.createElement('textarea');
    ta.value = COPY_TEXT;
    document.body.appendChild(ta);
    ta.select();
    document.execCommand('copy');
    ta.remove();
    t.textContent = 'Copied to clipboard!';
  }
  t.style.display = 'block';
  setTimeout(() => { t.style.display = 'none'; }, 2400);
}
</script>
</body>
</html>`;
}

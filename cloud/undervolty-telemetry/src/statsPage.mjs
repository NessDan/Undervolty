// Undervolty Public AM5 Silicon Lottery & Community Analytics Page
// Zero external JS/CSS dependencies — fast edge-rendered SPA backed by live D1 /api/v1/stats.

export function renderPublicStatsHtml() {
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Undervolty — Live AMD AM5 Silicon Lottery &amp; Curve Optimizer Stats</title>
<meta name="description" content="Live anonymous AMD Ryzen AM5 (7000 / 8000 / 9000 / X3D) per-core Curve Optimizer distributions, Silicon Lottery percentiles, stage temperatures, and clock-stretching analytics powered by Undervolty." />
<meta property="og:type" content="website" />
<meta property="og:title" content="Undervolty — Live AMD AM5 Silicon Lottery &amp; Curve Optimizer Stats" />
<meta property="og:description" content="Explore real verified AMD AM5 per-core Curve Optimizer stats, check where your chip ranks in the Silicon Lottery, and see which stress workloads actually catch unstable cores." />
<meta property="og:url" content="https://undervolty-api.undervolty.workers.dev/stats" />
<meta name="twitter:card" content="summary_large_image" />
<meta name="twitter:title" content="Undervolty — Live AMD AM5 Silicon Lottery &amp; Curve Optimizer Stats" />
<meta name="twitter:description" content="Real community AMD AM5 per-core Curve Optimizer averages, Silicon Lottery percentile calculator, stage temperatures, and DDR5 pass rates." />
<style>
  :root {
    --bg: #080c14; --surface: #111827; --surface2: #172033; --border: #24324a;
    --text: #e6edf7; --muted: #8ea4c2; --accent: #38bdf8; --indigo: #818cf8;
    --green: #34d399; --amber: #fbbf24; --orange: #f97316; --red: #f87171; --purple: #a78bfa;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; font-family: 'Segoe UI', system-ui, -apple-system, sans-serif;
    background: radial-gradient(circle at top right, #13213d 0%, var(--bg) 52%);
    color: var(--text); min-height: 100vh; line-height: 1.5;
  }
  a { color: var(--accent); text-decoration: none; }
  a:hover { text-decoration: underline; }
  .shell { max-width: 1380px; margin: 0 auto; padding: 22px 24px 48px; }
  .topbar {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center;
    gap: 14px; padding-bottom: 18px; border-bottom: 1px solid var(--border); margin-bottom: 18px;
  }
  .brand { display: flex; align-items: center; gap: 13px; }
  .logo {
    width: 42px; height: 42px; border-radius: 11px;
    background: linear-gradient(135deg, #f97316, #ef4444);
    display: grid; place-items: center; font-weight: 800; font-size: 16px; color: #fff;
    box-shadow: 0 0 24px rgba(249,115,22,.35);
  }
  h1 { margin: 0; font-size: 22px; letter-spacing: -.02em; }
  .sub { font-size: 13px; color: var(--muted); margin-top: 2px; }
  .nav-actions { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
  .btn {
    cursor: pointer; border: 1px solid var(--border); background: var(--surface2);
    color: var(--text); border-radius: 8px; padding: 8px 13px; font-size: 13px;
    font-weight: 600; transition: all .15s; text-decoration: none; display: inline-flex;
    align-items: center; gap: 6px;
  }
  .btn:hover { border-color: var(--accent); background: #1e2c44; text-decoration: none; }
  .btn.primary { background: linear-gradient(135deg, #0ea5e9, #6366f1); border-color: transparent; color: #fff; }
  .btn.primary:hover { filter: brightness(1.1); }
  .filter-bar {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center;
    gap: 12px; background: var(--surface); border: 1px solid var(--border);
    border-radius: 14px; padding: 12px 16px; margin-bottom: 18px;
  }
  .pills { display: flex; flex-wrap: wrap; gap: 8px; }
  .pill {
    cursor: pointer; padding: 6px 13px; border-radius: 999px; font-size: 12px; font-weight: 600;
    background: var(--surface2); border: 1px solid var(--border); color: var(--muted); transition: all .15s;
  }
  .pill:hover { border-color: var(--accent); color: var(--text); }
  .pill.active { background: rgba(56,189,248,.16); border-color: var(--accent); color: var(--accent); }
  .filter-right { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
  select, input[type="number"], input[type="search"] {
    background: #0b1220; color: var(--text); border: 1px solid var(--border);
    border-radius: 8px; padding: 7px 11px; font-size: 13px;
  }
  .notice-banner {
    background: linear-gradient(135deg, rgba(56,189,248,.11), rgba(129,140,248,.12));
    border: 1px solid rgba(56,189,248,.38); border-radius: 13px; padding: 13px 17px;
    margin-bottom: 18px; font-size: 13px; color: #dbeafe; display: none;
  }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 14px; margin-bottom: 18px; }
  .card { background: var(--surface); border: 1px solid var(--border); border-radius: 14px; padding: 16px 18px; }
  .card h2 {
    margin: 0 0 12px; font-size: 15px; font-weight: 700; display: flex;
    justify-content: space-between; align-items: center; gap: 8px; flex-wrap: wrap;
  }
  .kpi-lbl { font-size: 11px; text-transform: uppercase; letter-spacing: .07em; color: var(--muted); }
  .kpi-val { font-size: 24px; font-weight: 800; margin-top: 4px; letter-spacing: -.01em; }
  .kpi-sub { font-size: 12px; color: var(--muted); margin-top: 3px; }
  .calc-card {
    background: linear-gradient(135deg, rgba(56,189,248,.10), rgba(251,191,36,.10));
    border: 1px solid rgba(251,191,36,.38); margin-bottom: 18px;
  }
  .calc-grid { display: grid; grid-template-columns: 1fr 1.2fr; gap: 20px; align-items: center; }
  @media (max-width: 900px) { .calc-grid { grid-template-columns: 1fr; } }
  .calc-controls { display: flex; flex-direction: column; gap: 12px; }
  .calc-row { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
  input[type="range"] { flex: 1; min-width: 160px; accent-color: var(--accent); cursor: pointer; }
  .sl-tier { font-size: 22px; font-weight: 800; color: #fde68a; }
  .sl-gauge {
    position: relative; height: 11px; border-radius: 999px;
    background: linear-gradient(90deg, #94a3b8 0%, #38bdf8 45%, #fbbf24 78%, #34d399 100%);
    margin: 10px 0 8px;
  }
  .sl-dot {
    position: absolute; top: -4px; width: 19px; height: 19px; border-radius: 50%;
    background: #fff; border: 3px solid #080c14; box-shadow: 0 0 12px rgba(255,255,255,.85);
    transform: translateX(-50%); transition: left .18s ease;
  }
  .grid-2 { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; margin-bottom: 18px; }
  @media (max-width: 960px) { .grid-2 { grid-template-columns: 1fr; } }
  .badge {
    display: inline-flex; align-items: center; gap: 5px; padding: 3px 10px; border-radius: 999px;
    font-size: 11px; font-weight: 700; background: var(--surface2); border: 1px solid var(--border); color: var(--muted);
  }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); }
  .badge.x3d { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.4); }
  .badge.zen5 { color: var(--purple); background: rgba(167,139,250,.14); border-color: rgba(167,139,250,.4); }
  .badge.zen4 { color: var(--accent); background: rgba(56,189,248,.12); border-color: rgba(56,189,248,.38); }
  .badge.eclk { color: #fb923c; background: rgba(249,115,22,.15); border-color: rgba(249,115,22,.42); }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 9px 10px; text-align: left; border-bottom: 1px solid var(--border); white-space: nowrap; }
  th { font-size: 11px; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); }
  tbody tr.clickable { cursor: pointer; }
  tbody tr.clickable:hover td { background: rgba(56,189,248,.07); }
  tbody tr.selected td { background: rgba(56,189,248,.13); }
  .num { text-align: right; font-variant-numeric: tabular-nums; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
  .co-pill { display: inline-block; padding: 2px 8px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.15); color: var(--green); }
  .co-pill.pos { background: rgba(249,115,22,.16); color: #fb923c; }
  .eclk-card {
    margin-top: 18px;
    border-color: rgba(249,115,22,.38);
    background: linear-gradient(135deg, rgba(249,115,22,.08), rgba(17,24,39,.98) 46%);
    display: none;
  }
  .eclk-note {
    font-size: 12px; color: #fed7aa; background: rgba(249,115,22,.10);
    border: 1px solid rgba(249,115,22,.28); border-radius: 9px;
    padding: 8px 12px; margin-bottom: 12px;
  }
  .bar-list { display: flex; flex-direction: column; gap: 9px; }
  .bar-item { display: flex; flex-direction: column; gap: 4px; font-size: 12px; }
  .bar-meta { display: flex; justify-content: space-between; color: #cbd5e1; }
  .bar-track { height: 8px; background: #1c263a; border-radius: 999px; overflow: hidden; }
  .bar-fill { height: 100%; border-radius: 999px; background: linear-gradient(90deg, var(--accent), var(--indigo)); }
  svg { width: 100%; height: auto; display: block; }
  .empty-note { color: var(--muted); font-size: 13px; text-align: center; padding: 28px 10px; }
  .legend { display: flex; gap: 14px; flex-wrap: wrap; font-size: 12px; color: var(--muted); margin-bottom: 8px; }
  .dot { display: inline-block; width: 10px; height: 10px; border-radius: 3px; margin-right: 5px; vertical-align: middle; }
  .footer {
    margin-top: 28px; padding-top: 16px; border-top: 1px solid var(--border);
    display: flex; flex-wrap: wrap; justify-content: space-between; gap: 12px;
    font-size: 12px; color: var(--muted);
  }
  code { background: #1e293b; color: #7dd3fc; padding: 1px 6px; border-radius: 4px; font-family: Consolas, monospace; font-size: 12px; }
  .toast-inline { font-size: 12px; color: var(--green); font-weight: 600; display: none; }
</style>
</head>
<body>
<div class="shell">
  <div class="topbar">
    <div class="brand">
      <div class="logo">AM5</div>
      <div>
        <h1>Undervolty &mdash; Live AM5 Silicon Lottery &amp; Community Stats</h1>
        <div class="sub" id="updatedLine">Loading live Cloudflare D1 community database...</div>
      </div>
    </div>
    <div class="nav-actions">
      <span class="toast-inline" id="copyToast">Link copied!</span>
      <button class="btn" id="copyLinkBtn" onclick="copyShareLink()">Copy Shareable Link</button>
      <a class="btn" id="rawJsonLink" href="/api/v1/stats" target="_blank" rel="noopener noreferrer">Raw JSON API</a>
      <a class="btn primary" href="https://github.com/NessDan/Undervolty" target="_blank" rel="noopener noreferrer">Get Undervolty on GitHub</a>
    </div>
  </div>

  <div class="filter-bar">
    <div class="pills" id="archPills">
      <button class="pill active" data-arch="all" onclick="setArchFilter('all')">All AM5</button>
      <button class="pill" data-arch="Zen5" onclick="setArchFilter('Zen5')">Zen 5 (9000)</button>
      <button class="pill" data-arch="Zen4" onclick="setArchFilter('Zen4')">Zen 4 (7000 / 8000)</button>
      <button class="pill" data-arch="x3d" onclick="setArchFilter('x3d')">3D V-Cache (X3D)</button>
    </div>
    <div class="filter-right">
      <label for="cpuSelect" class="sub" style="margin:0;">Focus CPU:</label>
      <select id="cpuSelect" onchange="onCpuSelectChange()">
        <option value="">All AM5 Processors</option>
      </select>
      <button class="btn" style="padding:6px 11px;font-size:12px;" onclick="loadStats(true)">Refresh</button>
    </div>
  </div>

  <div class="notice-banner" id="earlyBanner"></div>

  <div class="kpis" id="kpiGrid"></div>

  <div class="card calc-card">
    <h2>
      <span>Interactive AM5 Silicon Lottery Percentile Calculator</span>
      <span class="badge ok" id="calcCohortBadge">Calibrated AM5 Distribution</span>
    </h2>
    <div class="calc-grid">
      <div class="calc-controls">
        <div class="calc-row">
          <label for="calcCohort" class="sub" style="margin:0;min-width:118px;">Cohort:</label>
          <select id="calcCohort" onchange="updateCalculator()" style="flex:1;"></select>
        </div>
        <div class="calc-row">
          <label for="calcCoRange" class="sub" style="margin:0;min-width:118px;">Avg Final CO:</label>
          <input type="range" id="calcCoRange" min="-50" max="30" step="0.5" value="-30" oninput="syncCalcInput('range')" />
          <input type="number" id="calcCoNum" min="-50" max="30" step="0.1" value="-30" oninput="syncCalcInput('num')" style="width:82px;text-align:right;" class="mono" />
        </div>
        <div class="calc-row">
          <label for="calcBclkNum" class="sub" style="margin:0;min-width:118px;">eCLK / BCLK (MHz):</label>
          <input type="number" id="calcBclkNum" min="95" max="115" step="0.1" value="100.0" oninput="updateCalculator()" style="width:92px;text-align:right;" class="mono" />
          <span class="sub" style="margin:0;">Default <code>100.0</code> MHz &mdash; raise for V/F-adjusted eCLK overclock rank</span>
        </div>
        <div class="sub">
          Slide to test any verified per-core average Curve Optimizer offset. Runs submitted via <code>Run-Undervolty.bat &rarr; S</code> or the local Web Control Center automatically calculate your exact rank.
        </div>
      </div>
      <div>
        <div class="sl-tier" id="calcTierText">Gold Silicon &mdash; Top 20% (80th Percentile)</div>
        <div class="sl-gauge"><div class="sl-dot" id="calcDot" style="left:80%"></div></div>
        <div style="display:flex;flex-wrap:wrap;gap:16px;font-size:13px;color:#cbd5e1;" id="calcStatsRow"></div>
      </div>
    </div>
  </div>

  <div class="grid-2">
    <div class="card">
      <h2>
        <span>Curve Optimizer Distribution (Verified Chips)</span>
        <span class="sub" id="histSub">Avg final CO buckets</span>
      </h2>
      <div id="histChart"></div>
    </div>
    <div class="card">
      <h2>
        <span>Average &amp; Peak Temperatures by Test Stage</span>
        <span class="sub" id="tempSub">Tctl &deg;C across 8 phases</span>
      </h2>
      <div class="legend">
        <span><i class="dot" style="background:#38bdf8"></i>Stage Avg Temp (&deg;C)</span>
        <span><i class="dot" style="background:#f97316"></i>Stage Peak Temp (&deg;C)</span>
      </div>
      <div id="stageTempChart"></div>
    </div>
  </div>

  <div class="grid-2">
    <div class="card">
      <h2>
        <span>What Catches Unstable Cores? (Stress Failures)</span>
        <span class="sub" id="failSub">Workload &amp; error breakdown</span>
      </h2>
      <div id="failureChart"></div>
    </div>
    <div class="card">
      <h2>
        <span>DDR5 Speed Stability &amp; Tuning Profile Mix</span>
        <span class="sub" id="mixSub">Phase 0 RAM gate &amp; profiles</span>
      </h2>
      <div id="ramAndProfileBox"></div>
    </div>
  </div>

  <div class="card" style="overflow-x:auto;">
    <h2>
      <span>AM5 Processor Community Leaderboard</span>
      <span class="sub">Click any CPU row to filter &amp; copy a direct link</span>
    </h2>
    <table id="cpuTable">
      <thead>
        <tr>
          <th>Processor</th>
          <th>Arch</th>
          <th class="num">Chips (Runs)</th>
          <th class="num">Mean CO</th>
          <th class="num">Top 10% CO</th>
          <th class="num">Best Chip</th>
          <th class="num">Core Spread</th>
          <th class="num">CPPC #1 / Last</th>
          <th class="num">CCD0 / CCD1</th>
          <th class="num">Perf Gain</th>
          <th class="num">Temp Delta</th>
          <th class="num">RAM Pass</th>
        </tr>
      </thead>
      <tbody>
        <tr><td colspan="12" class="empty-note">Loading live AM5 community leaderboard...</td></tr>
      </tbody>
    </table>
  </div>

  <div class="card eclk-card" id="eclkCard" style="overflow-x:auto;">
    <h2>
      <span>eCLK / Asynchronous BCLK Overclock Showcase</span>
      <span class="badge eclk" id="eclkCountBadge">0 runs</span>
    </h2>
    <div class="eclk-note">
      <strong>Tracked separately from 100 MHz Curve Optimizer averages:</strong> Asynchronous BCLK / eCLK overclocking raises boost clocks above fused FMax (often requiring positive CO voltage headroom), so verified eCLK runs are showcased here instead of skewing stock 100 MHz undervolt rankings.
    </div>
    <table id="eclkTable">
      <thead>
        <tr>
          <th>CPU</th>
          <th class="num">eCLK MHz</th>
          <th class="num">Peak FMax MHz</th>
          <th class="num">Verified Avg CO</th>
          <th class="num">100 MHz V/F Equiv</th>
          <th>Profile &amp; Soak</th>
        </tr>
      </thead>
      <tbody></tbody>
    </table>
  </div>

  <div class="footer">
    <div>
      <strong>100% Opt-In &amp; Zero PII:</strong> No usernames, hostnames, serials, file paths, or client IP addresses are ever collected or stored.
      Deduplicated per chip via a non-reversible local SHA-256 hash.
    </div>
    <div>
      Open-source Cloudflare Workers + D1 backend: <a href="https://github.com/NessDan/Undervolty/tree/main/cloud/undervolty-telemetry" target="_blank" rel="noopener noreferrer">cloud/undervolty-telemetry</a>
    </div>
  </div>
</div>

<script>
const PRIORS = {
  zen4_std: { label: 'Zen 4 AM5 Reference (7000 / 8000 non-X3D)', mean: -24.5, sd: 6.5 },
  zen4_x3d: { label: 'Zen 4 X3D Reference (7800X3D / 7950X3D)', mean: -22.0, sd: 6.0 },
  zen5_std: { label: 'Zen 5 AM5 Reference (9600X / 9700X / 9950X)', mean: -23.5, sd: 6.5 },
  zen5_x3d: { label: 'Zen 5 X3D Reference (9800X3D / 9950X3D)', mean: -21.5, sd: 6.0 }
};

const PHASE_LABELS = {
  Phase0_Baseline: 'P0 Base',
  Phase1_PboEnvelope: 'P1 PBO',
  Phase2_BinarySearch: 'P2 Rough',
  Phase3_ClockStretchMap: 'P3 Knee',
  Phase4_DeepIsolated: 'P4 Deep',
  Phase5_CombinedValidation: 'P5 Comb',
  Phase6_LongSoak: 'P6 Soak',
  Phase7_FinalBenchmarkAndReport: 'P7 Final'
};

let allStats = null;
let filteredStats = null;
let activeArch = 'all';
let selectedCpu = new URLSearchParams(window.location.search).get('cpu') || '';

const esc = s => String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;').replace(/'/g,'&#39;');
const fmtCo = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : (Number(v) > 0 ? '+' + Number(v).toFixed(1) : Number(v).toFixed(1));
const fmtPct = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : ((Number(v) >= 0 ? '+' : '') + Number(v).toFixed(1) + '%');
const fmtTempDelta = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : ((Number(v) > 0 ? '+' : '') + Number(v).toFixed(1) + '°C');

function erf(x) {
  const sign = x < 0 ? -1 : 1;
  const ax = Math.abs(x);
  const t = 1.0 / (1.0 + 0.3275911 * ax);
  const y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * Math.exp(-ax * ax);
  return sign * y;
}
function normalCdf(z) { return 0.5 * (1.0 + erf(z / Math.SQRT2)); }
function formatOrdinal(n) {
  const v = Math.abs(Math.round(Number(n) || 0));
  const m100 = v % 100;
  if (m100 >= 11 && m100 <= 13) return v + 'th';
  return v + (v % 10 === 1 ? 'st' : v % 10 === 2 ? 'nd' : v % 10 === 3 ? 'rd' : 'th');
}
function tierFor(p) {
  if (p >= 92) return 'Diamond Silicon';
  if (p >= 75) return 'Gold Silicon';
  if (p >= 45) return 'Silver Silicon';
  return 'Bronze Silicon';
}

function updateUrlQuery() {
  const url = new URL(window.location.href);
  if (selectedCpu) url.searchParams.set('cpu', selectedCpu);
  else url.searchParams.delete('cpu');
  window.history.replaceState({}, '', url.toString());
  const rawLink = document.getElementById('rawJsonLink');
  rawLink.href = selectedCpu ? ('/api/v1/stats?cpu=' + encodeURIComponent(selectedCpu)) : '/api/v1/stats';
}

async function copyShareLink() {
  try {
    await navigator.clipboard.writeText(window.location.href);
    const t = document.getElementById('copyToast');
    t.style.display = 'inline';
    setTimeout(() => { t.style.display = 'none'; }, 2200);
  } catch {
    prompt('Copy shareable stats link:', window.location.href);
  }
}

function setArchFilter(arch) {
  activeArch = arch;
  document.querySelectorAll('#archPills .pill').forEach(p => {
    p.classList.toggle('active', p.dataset.arch === arch);
  });
  renderLeaderboard();
  renderEclkShowcase(filteredStats || allStats);
}

function onCpuSelectChange() {
  selectedCpu = document.getElementById('cpuSelect').value;
  updateUrlQuery();
  loadStats(false);
}

function pickCpuRow(cpuName) {
  selectedCpu = (selectedCpu === cpuName) ? '' : cpuName;
  document.getElementById('cpuSelect').value = selectedCpu;
  updateUrlQuery();
  loadStats(false);
}

function populateCpuDropdown(cpus) {
  const sel = document.getElementById('cpuSelect');
  const prev = selectedCpu;
  sel.innerHTML = '<option value="">All AM5 Processors (' + cpus.length + ' SKUs)</option>';
  cpus.forEach(c => {
    const opt = document.createElement('option');
    opt.value = c.cpuName;
    opt.textContent = c.cpuName + ' (' + c.uniqueChips + ' chips)';
    sel.appendChild(opt);
  });
  if (prev && !cpus.some(c => c.cpuName === prev)) {
    const opt = document.createElement('option');
    opt.value = prev;
    opt.textContent = prev + ' (0 chips yet)';
    sel.appendChild(opt);
  }
  sel.value = prev;
}

function populateCalculatorCohorts(cpus) {
  const sel = document.getElementById('calcCohort');
  const prev = sel.value;
  sel.innerHTML = '';
  const liveGroup = cpus.filter(c => c.completedChips >= 5 && c.meanAvgCo !== null);
  if (liveGroup.length) {
    const og = document.createElement('optgroup');
    og.label = 'Live Community CPU Cohorts (5+ Verified Chips)';
    liveGroup.forEach(c => {
      const opt = document.createElement('option');
      opt.value = 'live:' + c.cpuName;
      opt.textContent = c.cpuName + ' (' + c.completedChips + ' live chips)';
      og.appendChild(opt);
    });
    sel.appendChild(og);
  }
  const refOg = document.createElement('optgroup');
  refOg.label = 'Calibrated AM5 Architecture Reference Cohorts';
  Object.entries(PRIORS).forEach(([k, p]) => {
    const opt = document.createElement('option');
    opt.value = 'prior:' + k;
    opt.textContent = p.label;
    refOg.appendChild(opt);
  });
  sel.appendChild(refOg);
  if (prev && Array.from(sel.options).some(o => o.value === prev)) sel.value = prev;
  else if (liveGroup.length) sel.value = 'live:' + liveGroup[0].cpuName;
  else sel.value = 'prior:zen4_std';
  updateCalculator();
}

function syncCalcInput(src) {
  const rng = document.getElementById('calcCoRange');
  const num = document.getElementById('calcCoNum');
  if (src === 'range') num.value = rng.value;
  else {
    const parsed = Number(num.value);
    if (Number.isFinite(parsed)) {
      rng.value = Math.max(-50, Math.min(30, parsed));
    }
  }
  updateCalculator();
}

function updateCalculator() {
  const numEl = document.getElementById('calcCoNum');
  const rngEl = document.getElementById('calcCoRange');
  const bclkEl = document.getElementById('calcBclkNum');
  const rawNum = (numEl && numEl.value !== '') ? Number(numEl.value) : NaN;
  const val = Number.isFinite(rawNum) ? Math.max(-50, Math.min(30, rawNum)) : Number(rngEl.value);
  const rawBclk = (bclkEl && bclkEl.value !== '') ? Number(bclkEl.value) : 100.0;
  const bclkMhz = (Number.isFinite(rawBclk) && rawBclk > 0) ? Math.max(95, Math.min(115, rawBclk)) : 100.0;
  const isEclk = bclkMhz > 100.5 || bclkMhz < 99.5;
  const equiv100 = isEclk
    ? Math.max(-50, Math.min(30, Math.round((val - (bclkMhz - 100.0) * 8.5) * 100) / 100))
    : val;

  const key = document.getElementById('calcCohort').value || 'prior:zen4_std';
  let mean = -24.5, sd = 6.5, label = PRIORS.zen4_std.label, liveNote = 'Reference prior';
  if (key.startsWith('live:') && allStats) {
    const nm = key.slice(5);
    const c = (allStats.cpus || []).find(x => x.cpuName === nm);
    if (c && c.meanAvgCo !== null) {
      mean = c.meanAvgCo;
      sd = (c.top10AvgCo !== null && c.bottom10AvgCo !== null) ? Math.max(2.5, (c.bottom10AvgCo - c.top10AvgCo) / 2.563) : 6.0;
      label = c.cpuName;
      liveNote = c.completedChips + ' live chips';
    }
  } else if (key.startsWith('prior:')) {
    const p = PRIORS[key.slice(6)] || PRIORS.zen4_std;
    mean = p.mean; sd = p.sd; label = p.label;
  }
  const z = (mean - equiv100) / sd;
  const pct = Math.max(1, Math.min(99, Math.round(normalCdf(z) * 100)));
  const topPct = Math.max(1, 100 - pct);
  const baseTier = tierFor(pct);
  const top10 = (mean - 1.2816 * sd).toFixed(1);

  document.getElementById('calcCohortBadge').textContent = isEclk ? ('eCLK ' + bclkMhz.toFixed(1) + ' MHz V/F Adjusted • ' + liveNote) : liveNote;
  if (isEclk) {
    const vfTier = baseTier.replace(' Silicon', ' V/F');
    document.getElementById('calcTierText').textContent =
      'eCLK Overclock (' + bclkMhz.toFixed(1) + ' MHz) — ' + vfTier + ' • Top ' + topPct + '% (' + formatOrdinal(pct) + ' Percentile)';
  } else {
    document.getElementById('calcTierText').textContent =
      baseTier + ' — Top ' + topPct + '% (' + formatOrdinal(pct) + ' Percentile)';
  }
  document.getElementById('calcDot').style.left = pct + '%';
  document.getElementById('calcStatsRow').innerHTML =
    '<span>Input Avg CO: <strong class="mono">' + esc(fmtCo(val)) + '</strong></span>' +
    (isEclk
      ? ('<span>eCLK: <strong class="mono">' + esc(bclkMhz.toFixed(1)) + ' MHz</strong></span>' +
         '<span>100 MHz V/F Equiv: <strong class="mono">' + esc(fmtCo(equiv100)) + '</strong></span>')
      : '') +
    '<span>Cohort Mean: <strong class="mono">' + esc(fmtCo(mean)) + '</strong></span>' +
    '<span>Top 10% Threshold: <strong class="mono">' + esc(top10) + '</strong></span>' +
    '<span>Cohort: <strong>' + esc(label) + '</strong></span>';
}

function renderKpis(stats) {
  const t = stats.totals || {};
  const perfStr = (t.globalAvgAllCoreGainPct !== null && t.globalAvgAllCoreGainPct !== undefined)
    ? fmtPct(t.globalAvgAllCoreGainPct)
    : ((t.globalAvgYcGainPct !== null && t.globalAvgYcGainPct !== undefined) ? fmtPct(t.globalAvgYcGainPct) : '—');
  const tempSub = (t.globalAvgTempDeltaC !== null && t.globalAvgTempDeltaC !== undefined)
    ? ('Peak temp delta: ' + fmtTempDelta(t.globalAvgTempDeltaC))
    : 'Awaiting completed runs';

  const eclkSub = (t.eclkOverclockRuns || 0) > 0 ? (' • ' + t.eclkOverclockRuns + ' eCLK OC') : '';
  const cards = [
    { l: 'Verified AM5 Chips', v: String(t.completedChips ?? 0), s: (t.totalRuns ?? 0) + ' stock runs • ' + (t.deepenedRuns ?? 0) + ' deepened' + eclkSub },
    { l: 'Community Mean CO', v: fmtCo(t.globalMeanCo), s: 'Median: ' + fmtCo(t.globalMedianCo) + ' • Top 10%: ' + fmtCo(t.globalTop10Co) },
    { l: 'Avg Core-to-Core Spread', v: t.globalMeanCoSpread !== null && t.globalMeanCoSpread !== undefined ? (t.globalMeanCoSpread.toFixed(1) + ' CO') : '—', s: 'Best chip avg: ' + fmtCo(t.globalBestChipCo) },
    { l: 'Avg Perf Gain vs Stock', v: perfStr, s: tempSub },
    { l: 'Clock-Stretching Caught', v: t.globalStretchKneeRatePct !== null && t.globalStretchKneeRatePct !== undefined ? (t.globalStretchKneeRatePct.toFixed(1) + '%') : '—', s: 'Chips capped by Phase 3 knee map' },
    { l: 'DDR5 Phase 0 RAM Pass', v: t.globalRamGatePassRatePct !== null && t.globalRamGatePassRatePct !== undefined ? (t.globalRamGatePassRatePct.toFixed(1) + '%') : '—', s: 'Passed stock VT3 + Blend gate' }
  ];

  document.getElementById('kpiGrid').innerHTML = cards.map(k =>
    '<div class="card"><div class="kpi-lbl">' + esc(k.l) + '</div><div class="kpi-val">' + esc(k.v) + '</div><div class="kpi-sub">' + esc(k.s) + '</div></div>'
  ).join('');
}

function renderHistogram(stats) {
  const box = document.getElementById('histChart');
  const hist = stats.coHistogram || [];
  const maxC = Math.max(0, ...hist.map(b => b.count || 0));
  if (!hist.length || maxC === 0) {
    box.innerHTML = '<div class="empty-note">No verified AM5 runs submitted for this filter yet.<br/>Opt in via <code>Run-Undervolty.bat &rarr; S</code> or the local Web Dashboard to put the first chip on the live distribution!</div>';
    return;
  }
  const W = 560, H = 220, padL = 36, padR = 14, padT = 18, padB = 34;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const slotW = plotW / hist.length;
  const barW = Math.max(18, slotW - 14);

  let svg = '<svg viewBox="0 0 ' + W + ' ' + H + '">';
  for (let g = 0; g <= 3; g++) {
    const y = padT + plotH - (g / 3) * plotH;
    svg += '<line x1="' + padL + '" y1="' + y + '" x2="' + (W - padR) + '" y2="' + y + '" stroke="#1f2d45" stroke-dasharray="3,3"/>';
    svg += '<text x="' + (padL - 6) + '" y="' + (y + 4) + '" text-anchor="end" fill="#8ea4c2" font-size="10">' + Math.round((maxC * g) / 3) + '</text>';
  }
  hist.forEach((b, i) => {
    const h = maxC > 0 ? (b.count / maxC) * plotH : 0;
    const x = padL + i * slotW + (slotW - barW) / 2;
    const y = padT + plotH - h;
    const fill = i >= 6 ? '#34d399' : (i >= 4 ? '#38bdf8' : '#818cf8');
    svg += '<rect x="' + x.toFixed(1) + '" y="' + y.toFixed(1) + '" width="' + barW.toFixed(1) + '" height="' + Math.max(2, h).toFixed(1) + '" rx="4" fill="' + fill + '" opacity="0.9"><title>' + esc(b.label) + ': ' + b.count + ' chip(s)</title></rect>';
    if (b.count > 0) {
      svg += '<text x="' + (x + barW / 2).toFixed(1) + '" y="' + (y - 5).toFixed(1) + '" text-anchor="middle" fill="#e6edf7" font-size="11" font-weight="700">' + b.count + '</text>';
    }
    svg += '<text x="' + (x + barW / 2).toFixed(1) + '" y="' + (H - 10) + '" text-anchor="middle" fill="#8ea4c2" font-size="10">' + esc(b.label) + '</text>';
  });
  svg += '</svg>';
  box.innerHTML = svg;
}

function renderStageTemps(stats) {
  const box = document.getElementById('stageTempChart');
  const st = stats.stageTemperatures || {};
  const ordered = Object.keys(PHASE_LABELS).filter(k => st[k] && (st[k].meanAvgTempC !== null || st[k].meanPeakTempC !== null));
  if (!ordered.length) {
    box.innerHTML = '<div class="empty-note">Per-phase Tctl temperature telemetry will appear here as runs are submitted.</div>';
    return;
  }
  const W = 560, H = 220, padL = 40, padR = 12, padT = 18, padB = 34;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const maxT = Math.max(95, ...ordered.map(k => Math.max(st[k].meanAvgTempC || 0, st[k].meanPeakTempC || 0)));
  const minT = 25;
  const slotW = plotW / ordered.length;
  const barW = Math.min(18, Math.max(8, (slotW - 14) / 2));
  const yOf = t => padT + plotH - ((Math.max(minT, Math.min(maxT, t)) - minT) / (maxT - minT)) * plotH;

  let svg = '<svg viewBox="0 0 ' + W + ' ' + H + '">';
  [30, 50, 70, 90].forEach(t => {
    const y = yOf(t);
    svg += '<line x1="' + padL + '" y1="' + y.toFixed(1) + '" x2="' + (W - padR) + '" y2="' + y.toFixed(1) + '" stroke="#1f2d45" stroke-dasharray="3,3"/>';
    svg += '<text x="' + (padL - 6) + '" y="' + (y + 4).toFixed(1) + '" text-anchor="end" fill="#8ea4c2" font-size="10">' + t + '°C</text>';
  });
  ordered.forEach((k, i) => {
    const d = st[k];
    const cx = padL + i * slotW + slotW / 2;
    if (d.meanAvgTempC !== null) {
      const y = yOf(d.meanAvgTempC);
      svg += '<rect x="' + (cx - barW - 2).toFixed(1) + '" y="' + y.toFixed(1) + '" width="' + barW + '" height="' + Math.max(2, padT + plotH - y).toFixed(1) + '" rx="3" fill="#38bdf8"><title>' + esc(k) + ' Avg: ' + d.meanAvgTempC + '°C</title></rect>';
    }
    if (d.meanPeakTempC !== null) {
      const y = yOf(d.meanPeakTempC);
      svg += '<rect x="' + (cx + 2).toFixed(1) + '" y="' + y.toFixed(1) + '" width="' + barW + '" height="' + Math.max(2, padT + plotH - y).toFixed(1) + '" rx="3" fill="#f97316"><title>' + esc(k) + ' Peak: ' + d.meanPeakTempC + '°C</title></rect>';
    }
    svg += '<text x="' + cx.toFixed(1) + '" y="' + (H - 10) + '" text-anchor="middle" fill="#8ea4c2" font-size="10">' + esc(PHASE_LABELS[k]) + '</text>';
  });
  svg += '</svg>';
  box.innerHTML = svg;
}

function renderFailures(stats) {
  const box = document.getElementById('failureChart');
  const entries = Object.entries(stats.failureTotals || {}).sort((a, b) => b[1] - a[1]).slice(0, 8);
  if (!entries.length) {
    box.innerHTML = '<div class="empty-note">Zero crash / WHEA failure events recorded yet (or all submitted chips ran 100% clean!).</div>';
    return;
  }
  const maxVal = Math.max(1, entries[0][1]);
  box.innerHTML = '<div class="bar-list">' + entries.map(([k, cnt]) => {
    const pct = Math.max(4, Math.round((cnt / maxVal) * 100));
    const pretty = k.replace(':', ' • ').replace(/_/g, ' ');
    return '<div class="bar-item"><div class="bar-meta"><span>' + esc(pretty) + '</span><strong class="mono">' + cnt + ' events</strong></div>' +
      '<div class="bar-track"><div class="bar-fill" style="width:' + pct + '%;background:linear-gradient(90deg,#f97316,#f87171);"></div></div></div>';
  }).join('') + '</div>';
}

function renderRamAndProfiles(stats) {
  const box = document.getElementById('ramAndProfileBox');
  const profs = stats.profileDistribution || {};
  const rams = stats.ramSpeedDistribution || [];
  const profEntries = Object.entries(profs).filter(([k, v]) => k !== 'deepenedRuns' && v > 0);
  if (!profEntries.length && !rams.length) {
    box.innerHTML = '<div class="empty-note">Profile distribution and DDR5 MT/s stability breakdown will populate automatically as runs arrive.</div>';
    return;
  }
  let html = '';
  if (profEntries.length) {
    const totalP = profEntries.reduce((a, [, v]) => a + v, 0);
    html += '<div style="font-size:12px;color:var(--muted);margin-bottom:8px;font-weight:600;">TUNING PROFILES (' + totalP + ' runs • ' + (profs.deepenedRuns || 0) + ' deepened)</div>';
    html += '<div class="bar-list" style="margin-bottom:16px;">' + profEntries.sort((a, b) => b[1] - a[1]).map(([name, cnt]) => {
      const pct = Math.max(4, Math.round((cnt / totalP) * 100));
      return '<div class="bar-item"><div class="bar-meta"><span>' + esc(name) + '</span><strong class="mono">' + cnt + ' (' + pct + '%)</strong></div>' +
        '<div class="bar-track"><div class="bar-fill" style="width:' + pct + '%;"></div></div></div>';
    }).join('') + '</div>';
  }
  if (rams.length) {
    html += '<div style="font-size:12px;color:var(--muted);margin-bottom:8px;font-weight:600;">DDR5 SPEED &amp; PHASE 0 RAM GATE PASS RATE</div>';
    html += '<div class="bar-list">' + rams.map(r => {
      return '<div class="bar-item"><div class="bar-meta"><span>DDR5-' + esc(r.ramMts) + ' (' + r.runs + ' runs)</span><strong class="mono">' + esc(r.passRatePct) + '% pass</strong></div>' +
        '<div class="bar-track"><div class="bar-fill" style="width:' + Math.max(4, Math.round(r.passRatePct || 0)) + '%;background:linear-gradient(90deg,#10b981,#34d399);"></div></div></div>';
    }).join('') + '</div>';
  }
  box.innerHTML = html;
}

function renderLeaderboard() {
  const tbody = document.querySelector('#cpuTable tbody');
  const cpus = (allStats?.cpus || []).filter(c => {
    if (activeArch === 'Zen5') return String(c.archGen || '').toLowerCase().includes('zen5');
    if (activeArch === 'Zen4') return String(c.archGen || '').toLowerCase().includes('zen4');
    if (activeArch === 'x3d') return !!c.isX3d;
    return true;
  });

  if (!cpus.length) {
    tbody.innerHTML = '<tr><td colspan="12" class="empty-note">No AM5 processors recorded for this filter yet. Be the first to submit via <code>Run-Undervolty.bat &rarr; S</code>!</td></tr>';
    return;
  }

  tbody.innerHTML = cpus.map(c => {
    const isSel = selectedCpu === c.cpuName;
    const archTag = (String(c.archGen || '').toLowerCase().includes('zen5') ? '<span class="badge zen5">Zen 5</span>' : '<span class="badge zen4">' + esc(c.archGen || 'AM5') + '</span>') +
      (c.isX3d ? ' <span class="badge x3d">X3D</span>' : '');
    const cppcTxt = (c.meanBestCppcCoreCo !== null || c.meanWorstCppcCoreCo !== null)
      ? (fmtCo(c.meanBestCppcCoreCo) + ' / ' + fmtCo(c.meanWorstCppcCoreCo))
      : '—';
    const ccdTxt = (c.meanCcd0AvgCo !== null)
      ? (fmtCo(c.meanCcd0AvgCo) + (c.meanCcd1AvgCo !== null ? (' / ' + fmtCo(c.meanCcd1AvgCo)) : ''))
      : '—';
    const perfVal = c.avgAllCoreGainPct !== null ? fmtPct(c.avgAllCoreGainPct) : fmtPct(c.avgYcGainPct);

    return '<tr class="clickable' + (isSel ? ' selected' : '') + '" data-cpu="' + esc(c.cpuName) + '" onclick="pickCpuRow(this.getAttribute(\\'data-cpu\\'))">' +
      '<td><strong>' + esc(c.cpuName) + '</strong></td>' +
      '<td>' + archTag + '</td>' +
      '<td class="num mono">' + c.completedChips + ' (' + c.totalRuns + ')</td>' +
      '<td class="num"><span class="co-pill mono">' + esc(fmtCo(c.meanAvgCo)) + '</span></td>' +
      '<td class="num mono">' + esc(fmtCo(c.top10AvgCo)) + '</td>' +
      '<td class="num mono">' + esc(fmtCo(c.bestChipAvgCo)) + '</td>' +
      '<td class="num mono">' + (c.meanCoSpread !== null ? c.meanCoSpread.toFixed(1) : '—') + '</td>' +
      '<td class="num mono">' + esc(cppcTxt) + '</td>' +
      '<td class="num mono">' + esc(ccdTxt) + '</td>' +
      '<td class="num mono" style="color:var(--green);font-weight:600;">' + esc(perfVal) + '</td>' +
      '<td class="num mono">' + esc(fmtTempDelta(c.avgTempDeltaC)) + '</td>' +
      '<td class="num mono">' + (c.ramGatePassRatePct !== null ? c.ramGatePassRatePct.toFixed(0) + '%' : '—') + '</td>' +
    '</tr>';
  }).join('');
}

function renderEclkShowcase(stats) {
  const card = document.getElementById('eclkCard');
  const tbody = document.querySelector('#eclkTable tbody');
  const badge = document.getElementById('eclkCountBadge');
  const rawRuns = Array.isArray(stats?.eclkRuns) ? stats.eclkRuns : [];
  if (!rawRuns.length) {
    card.style.display = 'none';
    tbody.innerHTML = '';
    return;
  }
  const runs = rawRuns.filter(r => {
    if (activeArch === 'Zen5') return String(r.archGen || '').toLowerCase().includes('zen5');
    if (activeArch === 'Zen4') return String(r.archGen || '').toLowerCase().includes('zen4');
    if (activeArch === 'x3d') return !!r.isX3d;
    return true;
  });
  card.style.display = 'block';
  badge.textContent = runs.length + ' verified eCLK run' + (runs.length === 1 ? '' : 's');
  if (!runs.length) {
    tbody.innerHTML = '<tr><td colspan="6" class="empty-note">No eCLK runs match the current architecture filter.</td></tr>';
    return;
  }
  tbody.innerHTML = runs.map(r => {
    const archTag = (String(r.archGen || '').toLowerCase().includes('zen5') ? '<span class="badge zen5">Zen 5</span>' : '<span class="badge zen4">' + esc(r.archGen || 'AM5') + '</span>') +
      (r.isX3d ? ' <span class="badge x3d">X3D</span>' : '');
    const bclk = Number(r.bclkMhz || 100);
    const fmaxStr = (r.truePeakFmaxMhz !== null && r.truePeakFmaxMhz !== undefined && Number(r.truePeakFmaxMhz) > 0)
      ? (Math.round(Number(r.truePeakFmaxMhz)).toLocaleString('en-US') + ' MHz')
      : '—';
    const avgCo = Number(r.avgFinalCo);
    const coCls = avgCo > 0 ? 'co-pill pos mono' : 'co-pill mono';
    const rangeTxt = (r.minFinalCo !== null && r.minFinalCo !== undefined && r.maxFinalCo !== null && r.maxFinalCo !== undefined && r.minFinalCo !== r.maxFinalCo)
      ? (' <span class="sub mono">(' + esc(fmtCo(r.minFinalCo)) + '..' + esc(fmtCo(r.maxFinalCo)) + ')</span>')
      : '';
    const equiv100 = Number.isFinite(avgCo)
      ? Math.max(-50, Math.min(30, Math.round((avgCo - (bclk - 100.0) * 8.5) * 100) / 100))
      : null;
    const soakNum = Number(r.soakHours || 0);
    const soakStr = soakNum >= 1 ? (soakNum.toFixed(1) + 'h') : (soakNum.toFixed(2) + 'h');
    return '<tr>' +
      '<td><strong>' + esc(r.cpuName) + '</strong> ' + archTag + '</td>' +
      '<td class="num"><span class="badge eclk mono">' + esc(bclk.toFixed(1)) + ' MHz</span></td>' +
      '<td class="num mono"><strong>' + esc(fmaxStr) + '</strong></td>' +
      '<td class="num"><span class="' + coCls + '">' + esc(fmtCo(r.avgFinalCo)) + '</span>' + rangeTxt + '</td>' +
      '<td class="num mono" style="color:var(--accent);font-weight:600;">' + esc(fmtCo(equiv100)) + '</td>' +
      '<td><strong>' + esc(r.profileName || 'Custom') + '</strong> <span class="sub">&bull; ' + esc(soakStr) + ' soak</span></td>' +
    '</tr>';
  }).join('');
}

async function loadStats(forceAll) {
  try {
    if (!allStats || forceAll) {
      const rAll = await fetch('/api/v1/stats', { cache: forceAll ? 'no-cache' : 'default' });
      allStats = await rAll.json();
      populateCpuDropdown(allStats.cpus || []);
      populateCalculatorCohorts(allStats.cpus || []);
    }
    if (selectedCpu) {
      const rCpu = await fetch('/api/v1/stats?cpu=' + encodeURIComponent(selectedCpu), { cache: forceAll ? 'no-cache' : 'default' });
      filteredStats = await rCpu.json();
    } else {
      filteredStats = allStats;
    }

    const active = filteredStats || allStats;
    const ts = String(active.generatedUtc || '').replace('T', ' ').slice(0, 19);
    document.getElementById('updatedLine').textContent =
      'Live Cloudflare D1 Community Telemetry • ' + (selectedCpu ? ('Filtered: ' + selectedCpu) : 'All AMD AM5 CPUs') + ' • Updated ' + ts + ' UTC';

    const banner = document.getElementById('earlyBanner');
    const chipsNow = active.totals?.completedChips || 0;
    if (chipsNow < 5) {
      banner.style.display = 'block';
      banner.innerHTML = '<strong>Community Database Live (Early Adopter Phase — ' + chipsNow + ' verified chip' + (chipsNow === 1 ? '' : 's') + ' so far):</strong> ' +
        'Silicon Lottery percentiles use calibrated AM5 family reference priors until 5+ community chips are submitted for an exact CPU SKU, then switch automatically to 100% live empirical rankings. ' +
        'Run Undervolty and opt in via <code>Run-Undervolty.bat &rarr; S</code> or the Web Control Center to add your chip!';
    } else {
      banner.style.display = 'none';
    }

    renderKpis(active);
    renderHistogram(active);
    renderStageTemps(active);
    renderFailures(active);
    renderRamAndProfiles(active);
    renderLeaderboard();
    renderEclkShowcase(active);
  } catch (err) {
    document.getElementById('updatedLine').textContent = 'Error loading live stats: ' + err.message;
  }
}

updateUrlQuery();
loadStats(true);
</script>
</body>
</html>`;
}

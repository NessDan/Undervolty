// Undervolty Public AM5 Silicon Lottery & Community Analytics Page ("One Chip, Two Lenses")
// Zero external JS/CSS dependencies — fast edge-rendered SPA backed by live D1 /api/v1/stats.

export function renderPublicStatsHtml() {
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<title>Undervolty — Live AMD AM5 Silicon Lottery, V/F Curves &amp; Curve Optimizer Stats</title>
<meta name="description" content="Live anonymous AMD Ryzen AM5 (7000 / 8000 / 9000 / X3D) per-core Curve Optimizer distributions, 2D BCLK/eCLK V/F scaling curves, motherboard compatibility, and Silicon Lottery percentiles powered by Undervolty." />
<meta property="og:type" content="website" />
<meta property="og:title" content="Undervolty — Live AMD AM5 Silicon Lottery &amp; V/F Curve Stats" />
<meta property="og:description" content="Explore real verified AMD AM5 per-core Curve Optimizer stats, 2D eCLK V/F curves, motherboard compatibility, and check where your chip ranks in the Silicon Lottery." />
<meta property="og:url" content="https://undervolty-api.undervolty.workers.dev/stats" />
<meta name="twitter:card" content="summary_large_image" />
<meta name="twitter:title" content="Undervolty — Live AMD AM5 Silicon Lottery &amp; V/F Curve Stats" />
<meta name="twitter:description" content="Real community AMD AM5 per-core Curve Optimizer averages, eCLK V/F scaling curves, motherboard showcase, and DDR5 pass rates." />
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
  .shell { max-width: 1420px; margin: 0 auto; padding: 22px 24px 48px; }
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
  .filter-groups { display: flex; flex-wrap: wrap; gap: 12px; align-items: center; }
  .pills { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
  .pill-sep { width: 1px; height: 22px; background: var(--border); margin: 0 4px; }
  .pill {
    cursor: pointer; padding: 6px 12px; border-radius: 999px; font-size: 12px; font-weight: 600;
    background: var(--surface2); border: 1px solid var(--border); color: var(--muted); transition: all .15s;
  }
  .pill:hover { border-color: var(--accent); color: var(--text); }
  .pill.active { background: rgba(56,189,248,.16); border-color: var(--accent); color: var(--accent); }
  .pill.eclk-pill.active { background: rgba(249,115,22,.18); border-color: #fb923c; color: #fdba74; }
  .filter-right { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; min-width: 0; max-width: 100%; }
  select, input[type="number"], input[type="search"] {
    background: #0b1220; color: var(--text); border: 1px solid var(--border);
    border-radius: 8px; padding: 7px 11px; font-size: 13px; max-width: 100%; min-width: 0;
  }
  @media (max-width: 768px) {
    .shell { padding: 14px 12px 36px; }
    .pill-sep { display: none; }
    .filter-groups { width: 100%; }
    .filter-right { width: 100%; }
    .filter-right select { width: 100%; flex: 1 1 100%; }
  }
  .notice-banner {
    background: linear-gradient(135deg, rgba(56,189,248,.11), rgba(129,140,248,.12));
    border: 1px solid rgba(56,189,248,.38); border-radius: 13px; padding: 13px 17px;
    margin-bottom: 18px; font-size: 13px; color: #dbeafe; display: none;
  }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(205px, 1fr)); gap: 14px; margin-bottom: 18px; }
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
  .grid-vf { display: grid; grid-template-columns: 1.45fr 1fr; gap: 16px; margin-bottom: 18px; }
  @media (max-width: 1024px) { .grid-2, .grid-vf { grid-template-columns: 1fr; } }
  .badge {
    display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px;
    font-size: 11px; font-weight: 700; background: var(--surface2); border: 1px solid var(--border); color: var(--muted);
    white-space: nowrap;
  }
  .badge.ok { color: var(--green); border-color: rgba(52,211,153,.4); background: rgba(52,211,153,.10); }
  .badge.x3d { color: var(--amber); background: rgba(251,191,36,.12); border-color: rgba(251,191,36,.4); }
  .badge.zen5 { color: var(--purple); background: rgba(167,139,250,.14); border-color: rgba(167,139,250,.4); }
  .badge.zen4 { color: var(--accent); background: rgba(56,189,248,.12); border-color: rgba(56,189,248,.38); }
  .badge.eclk { color: #fb923c; background: rgba(249,115,22,.15); border-color: rgba(249,115,22,.42); }
  .badge.chip { color: #c4b5fd; background: rgba(129,140,248,.14); border-color: rgba(129,140,248,.4); font-family: Consolas, monospace; }
  .badge.diamond { color: #67e8f9; background: rgba(6,182,212,.14); border-color: rgba(34,211,238,.45); }
  .badge.gold { color: #fde68a; background: rgba(251,191,36,.14); border-color: rgba(251,191,36,.42); }
  .badge.silver { color: #cbd5e1; background: rgba(148,163,184,.14); border-color: rgba(148,163,184,.38); }
  .badge.est { border-style: dashed; }
  table { width: 100%; border-collapse: collapse; font-size: 12.5px; }
  th, td { padding: 8px 6px; text-align: left; border-bottom: 1px solid var(--border); white-space: nowrap; vertical-align: middle; }
  th { font-size: 10.5px; text-transform: uppercase; letter-spacing: .04em; color: var(--muted); }
  tbody tr.clickable { cursor: pointer; }
  tbody tr.clickable:hover td { background: rgba(56,189,248,.07); }
  tbody tr.selected td { background: rgba(56,189,248,.13); }
  tbody tr.knot-row td { background: rgba(15,23,42,.82); border-bottom-color: rgba(36,50,74,.65); padding: 6px 6px; font-size: 11.5px; }
  .num { text-align: right; font-variant-numeric: tabular-nums; }
  .mono { font-family: Consolas, 'Cascadia Mono', monospace; }
  .co-pill { display: inline-block; padding: 2px 8px; border-radius: 6px; font-weight: 700; background: rgba(52,211,153,.15); color: var(--green); }
  .co-pill.pos { background: rgba(249,115,22,.16); color: #fb923c; }
  .co-pill.est { background: rgba(56,189,248,.14); color: var(--accent); border: 1px dashed rgba(56,189,248,.45); }
  .vf-readout {
    min-height: 36px; margin-top: 8px; padding: 8px 12px; border-radius: 9px;
    background: #0c1424; border: 1px solid var(--border); font-size: 12px; color: #cbd5e1;
    display: flex; flex-wrap: wrap; gap: 12px; align-items: center; justify-content: space-between;
  }
  .vf-controls { display: inline-flex; gap: 6px; align-items: center; }
  .chip-explorer-card {
    margin-top: 18px;
    border-color: rgba(56,189,248,.34);
    background: linear-gradient(180deg, rgba(17,24,39,.99), rgba(14,20,34,.99));
  }
  .lens-note {
    font-size: 12px; color: #cbd5e1; background: rgba(56,189,248,.08);
    border: 1px solid rgba(56,189,248,.25); border-radius: 9px;
    padding: 8px 12px; margin-bottom: 12px;
  }
  .mb-cell { max-width: 245px; overflow: hidden; text-overflow: ellipsis; display: block; color: #dbeafe; font-weight: 600; font-size: 12px; }
  .expand-btn {
    cursor: pointer; background: rgba(56,189,248,.12); border: 1px solid rgba(56,189,248,.35);
    color: var(--accent); border-radius: 999px; padding: 2px 9px; font-size: 11px; font-weight: 700;
  }
  .expand-btn:hover { background: rgba(56,189,248,.22); }
  .bar-list { display: flex; flex-direction: column; gap: 9px; }
  .bar-item { display: flex; flex-direction: column; gap: 4px; font-size: 12px; }
  .bar-meta { display: flex; justify-content: space-between; color: #cbd5e1; }
  .bar-track { height: 8px; background: #1c263a; border-radius: 999px; overflow: hidden; }
  .bar-fill { height: 100%; border-radius: 999px; background: linear-gradient(90deg, var(--accent), var(--indigo)); }
  svg { width: 100%; height: auto; display: block; }
  .empty-note { color: var(--muted); font-size: 13px; text-align: center; padding: 26px 10px; }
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
        <h1>Undervolty &mdash; Live AM5 Silicon Lottery &amp; V/F Community Stats</h1>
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
    <div class="filter-groups">
      <div class="pills" id="archPills">
        <button class="pill active" data-arch="all" onclick="setArchFilter('all')">All AM5</button>
        <button class="pill" data-arch="Zen5" onclick="setArchFilter('Zen5')">Zen 5 (9000)</button>
        <button class="pill" data-arch="Zen4" onclick="setArchFilter('Zen4')">Zen 4 (7000 / 8000)</button>
        <button class="pill" data-arch="x3d" onclick="setArchFilter('x3d')">3D V-Cache (X3D)</button>
      </div>
      <span class="pill-sep"></span>
      <div class="pills" id="clockPills">
        <button class="pill active" data-clock="all" onclick="setClockFilter('all')">All Clocks</button>
        <button class="pill" data-clock="stock" onclick="setClockFilter('stock')">Stock 100 MHz</button>
        <button class="pill eclk-pill" data-clock="eclk" onclick="setClockFilter('eclk')">eCLK / Async BCLK</button>
      </div>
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
      <span>Interactive AM5 Silicon Lottery &amp; V/F Percentile Calculator</span>
      <span class="badge ok" id="calcCohortBadge">Calibrated AM5 Distribution</span>
    </h2>
    <div class="calc-grid">
      <div class="calc-controls">
        <div class="calc-row">
          <label for="calcCohort" class="sub" style="margin:0;min-width:124px;">Cohort:</label>
          <select id="calcCohort" onchange="updateCalculator()" style="flex:1;"></select>
        </div>
        <div class="calc-row">
          <label for="calcCoRange" class="sub" style="margin:0;min-width:124px;">Avg Final CO:</label>
          <input type="range" id="calcCoRange" min="-50" max="30" step="0.5" value="-30" oninput="syncCalcInput('range')" />
          <input type="number" id="calcCoNum" min="-50" max="30" step="0.1" value="-30" oninput="syncCalcInput('num')" style="width:82px;text-align:right;" class="mono" />
        </div>
        <div class="calc-row">
          <label for="calcBclkNum" class="sub" style="margin:0;min-width:124px;">eCLK / BCLK (MHz):</label>
          <input type="number" id="calcBclkNum" min="95" max="115" step="0.1" value="100.0" oninput="updateCalculator()" style="width:92px;text-align:right;" class="mono" />
          <span class="sub" style="margin:0;">Default <code>100.0</code> MHz &mdash; quadratic V/F physics adjusts non-stock BCLK fairly</span>
        </div>
        <div class="sub">
          Uses Undervolty's calibrated AM5 V/F model: <code>&Delta;CO = 8.0&middot;(BCLK&minus;100) + 0.45&middot;max(0, BCLK&minus;102.5)&sup2;</code>. Submit saved multi-BCLK runs via <code>Submit-Telemetry.ps1 -SyncSavedProfiles</code>.
        </div>
      </div>
      <div>
        <div class="sl-tier" id="calcTierText">Gold Silicon &mdash; Top 20% (80th Percentile)</div>
        <div class="sl-gauge"><div class="sl-dot" id="calcDot" style="left:80%"></div></div>
        <div style="display:flex;flex-wrap:wrap;gap:16px;font-size:13px;color:#cbd5e1;" id="calcStatsRow"></div>
      </div>
    </div>
  </div>

  <!-- Hero 2D V/F Curve Chart + Stock 100 MHz CO Histogram -->
  <div class="grid-vf">
    <div class="card">
      <h2>
        <span>AM5 V/F Scaling Curve (Clock vs Verified Avg CO)</span>
        <div class="vf-controls">
          <button class="pill active" id="vfAxisBclk" onclick="setVfAxis('bclk')">BCLK (MHz)</button>
          <button class="pill" id="vfAxisClock" onclick="setVfAxis('clock')">Peak Clock (MHz)</button>
        </div>
      </h2>
      <div class="legend">
        <span><i class="dot" style="background:#38bdf8;border-radius:50%"></i>Stock 100 MHz</span>
        <span><i class="dot" style="background:#fb923c;border-radius:50%"></i>eCLK / Async BCLK</span>
        <span><i class="dot" style="background:#a78bfa"></i>Same-Chip Multi-BCLK Trajectory</span>
        <span><i class="dot" style="background:#22d3ee"></i>Quadratic V/F Tier Contours</span>
      </div>
      <div id="vfCurveChart"></div>
      <div class="vf-readout" id="vfReadout">
        <span>Hover or click any point on the V/F curve to inspect its chip, motherboard, peak clock, CO, and 100 MHz-referenced performance.</span>
      </div>
    </div>
    <div class="card">
      <h2>
        <span>Stock 100 MHz CO Distribution</span>
        <span class="sub" id="histSub">Pure 100 MHz empirical chips</span>
      </h2>
      <div id="histChart"></div>
    </div>
  </div>

  <!-- Lens 1: SKU Summary Leaderboard -->
  <div class="card" style="overflow-x:auto;margin-bottom:18px;">
    <h2>
      <span>Lens 1 &mdash; AM5 Processor Leaderboard (Pure 100 MHz CO + Peak Verified Clock)</span>
      <span class="sub">Click any CPU row to filter all charts &amp; copy a shareable link</span>
    </h2>
    <table id="cpuTable">
      <thead>
        <tr>
          <th>Processor</th>
          <th>Arch</th>
          <th class="num">Stock Chips</th>
          <th class="num">Mean 100 CO</th>
          <th class="num">Top 10% CO</th>
          <th class="num">Best Chip</th>
          <th class="num">Peak Clock</th>
          <th class="num">Core Spread</th>
          <th class="num">CPPC #1 / Last</th>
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

  <!-- Lens 2: Unified Verified Chips & eCLK Explorer -->
  <div class="card chip-explorer-card" id="eclkCard" style="overflow-x:auto;margin-bottom:18px;">
    <h2>
      <span>Lens 2 &mdash; Verified Chips &amp; eCLK / Asynchronous BCLK Overclock Showcase</span>
      <span class="badge ok" id="eclkCountBadge">0 chips</span>
    </h2>
    <div class="lens-note">
      <strong>One Chip, Two Lenses:</strong> Stock 100 MHz CO stats above stay 100% pure, while every verified chip &mdash; including multi-BCLK eCLK trajectories, motherboard model (showing async eCLK-capable boards), and 100 MHz-referenced All-Core &amp; Single-Core gains &mdash; is showcased here. Click any multi-BCLK chip row to expand all verified knots.
    </div>
    <table id="verifiedChipsTable">
      <thead>
        <tr>
          <th>Chip &amp; Processor</th>
          <th>Motherboard &amp; Clock Mode</th>
          <th class="num">Stock 100 CO</th>
          <th class="num">Peak Clock / BCLK</th>
          <th class="num">Perf vs 100 MHz</th>
          <th>Silicon Rank</th>
          <th>Profile &amp; Knots</th>
        </tr>
      </thead>
      <tbody></tbody>
    </table>
  </div>

  <div class="grid-2">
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
    <div class="card">
      <h2>
        <span>What Catches Unstable Cores? &amp; DDR5 / Profile Mix</span>
        <span class="sub" id="failSub">Workload errors, profiles &amp; Phase 0 RAM</span>
      </h2>
      <div id="failureChart" style="margin-bottom:16px;"></div>
      <div id="ramAndProfileBox"></div>
    </div>
  </div>

  <div class="footer">
    <div>
      <strong>100% Opt-In &amp; Zero PII:</strong> No usernames, hostnames, serials, file paths, or client IP addresses are ever collected or stored.
      Chips are grouped via a double-hashed non-reversible <code>Chip #XXXX</code> tag; raw hashes never leave Cloudflare D1.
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
let activeClockFilter = 'all';
let vfAxisMode = 'bclk';
let expandedChips = new Set();
let hasAutoExpandedMultiBclk = false;
let selectedCpu = new URLSearchParams(window.location.search).get('cpu') || '';

const esc = s => String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;').replace(/'/g,'&#39;');
const fmtCo = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : (Number(v) > 0 ? '+' + Number(v).toFixed(1) : Number(v).toFixed(1));
const fmtPct = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : ((Number(v) >= 0 ? '+' : '') + Number(v).toFixed(1) + '%');
const fmtTempDelta = v => (v === null || v === undefined || Number.isNaN(Number(v))) ? '—' : ((Number(v) > 0 ? '+' : '') + Number(v).toFixed(1) + '°C');
const fmtMhz = v => (v === null || v === undefined || Number.isNaN(Number(v)) || Number(v) <= 0) ? '—' : (Math.round(Number(v)).toLocaleString('en-US') + ' MHz');
const shortCpu = s => String(s || '').replace(/^AMD\\s+/i, '').replace(/\\s+\\d+-Core Processor$/i, '').replace(/\\s+Processor$/i, '');

function vfDemandBasisCo(bclkMhz) {
  const b = Number(bclkMhz) || 100.0;
  const above = Math.max(0.0, b - 102.5);
  return (8.0 * (b - 100.0)) + (0.45 * above * above);
}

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
function tierBadgeClass(tierStr, isEst) {
  const s = String(tierStr || '').toLowerCase();
  let cls = 'badge';
  if (s.includes('diamond')) cls += ' diamond';
  else if (s.includes('gold')) cls += ' gold';
  else if (s.includes('silver')) cls += ' silver';
  if (isEst) cls += ' est';
  return cls;
}

function matchesArch(item) {
  if (activeArch === 'Zen5') return String(item.archGen || '').toLowerCase().includes('zen5');
  if (activeArch === 'Zen4') return String(item.archGen || '').toLowerCase().includes('zen4');
  if (activeArch === 'x3d') return !!item.isX3d;
  return true;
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
  if (selectedCpu && allStats && Array.isArray(allStats.cpus)) {
    const curObj = allStats.cpus.find(c => c.cpuName === selectedCpu);
    if (curObj && !matchesArch(curObj)) {
      selectedCpu = '';
      document.getElementById('cpuSelect').value = '';
      updateUrlQuery();
      filteredStats = allStats;
      renderAllActive(filteredStats);
      return;
    }
  }
  rerenderFilteredViews();
}

function setClockFilter(mode) {
  activeClockFilter = mode;
  document.querySelectorAll('#clockPills .pill').forEach(p => {
    p.classList.toggle('active', p.dataset.clock === mode);
  });
  rerenderFilteredViews();
}

function setVfAxis(axis) {
  vfAxisMode = axis;
  document.getElementById('vfAxisBclk').classList.toggle('active', axis === 'bclk');
  document.getElementById('vfAxisClock').classList.toggle('active', axis === 'clock');
  renderVfCurve(filteredStats || allStats);
}

function toggleChipExpand(chipId) {
  if (expandedChips.has(chipId)) expandedChips.delete(chipId);
  else expandedChips.add(chipId);
  renderVerifiedChips(filteredStats || allStats);
}

function rerenderFilteredViews() {
  const active = filteredStats || allStats;
  if (!active) return;
  renderLeaderboard();
  renderVfCurve(active);
  renderVerifiedChips(active);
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
    const totalChips = c.totalUniqueChips ?? Math.max(c.uniqueChips || 0, c.eclkChips || 0);
    opt.textContent = c.cpuName + ' (' + totalChips + ' chip' + (totalChips === 1 ? '' : 's') + (c.eclkRunsCount ? ' • eCLK' : '') + ')';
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
    og.label = 'Live Community CPU Cohorts (5+ Verified 100 MHz Chips)';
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
  const basisDelta = vfDemandBasisCo(bclkMhz);
  const equiv100 = isEclk
    ? Math.max(-50, Math.min(30, Math.round((val - basisDelta) * 100) / 100))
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

  document.getElementById('calcCohortBadge').textContent = isEclk ? ('eCLK ' + bclkMhz.toFixed(1) + ' MHz Quadratic V/F • ' + liveNote) : liveNote;
  if (isEclk) {
    const vfTier = 'Est. ' + baseTier.replace(' Silicon', ' V/F');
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

  const totalUnique = t.totalUniqueChipsAll ?? t.completedChips ?? 0;
  const eclkSub = (t.eclkOverclockRuns || 0) > 0
    ? (' • ' + t.eclkOverclockRuns + ' eCLK knot' + (t.eclkOverclockRuns === 1 ? '' : 's'))
    : '';
  const peakClockVal = fmtMhz(t.peakVerifiedClockMhz);
  const peakClockSub = (t.peakVerifiedBclkMhz && t.peakVerifiedBclkMhz > 100.5)
    ? ('Peak BCLK: ' + Number(t.peakVerifiedBclkMhz).toFixed(1) + ' MHz async eCLK')
    : 'Stock 100.0 MHz boost ceiling';

  const cards = [
    { l: 'Verified AM5 Chips', v: String(totalUnique), s: (t.completedChips ?? 0) + ' stock 100 MHz' + eclkSub },
    { l: 'Stock 100 MHz Mean CO', v: fmtCo(t.globalMeanCo), s: 'Median: ' + fmtCo(t.globalMedianCo) + ' • Top 10%: ' + fmtCo(t.globalTop10Co) },
    { l: 'Peak Verified Clock', v: peakClockVal, s: peakClockSub },
    { l: 'Avg Perf Gain vs Stock', v: perfStr, s: tempSub },
    { l: 'Clock-Stretching Caught', v: t.globalStretchKneeRatePct !== null && t.globalStretchKneeRatePct !== undefined ? (t.globalStretchKneeRatePct.toFixed(1) + '%') : '—', s: 'Capped by Phase 3 knee map' },
    { l: 'DDR5 Phase 0 RAM Pass', v: t.globalRamGatePassRatePct !== null && t.globalRamGatePassRatePct !== undefined ? (t.globalRamGatePassRatePct.toFixed(1) + '%') : '—', s: 'Passed stock VT3 + Blend gate' }
  ];

  document.getElementById('kpiGrid').innerHTML = cards.map(k =>
    '<div class="card"><div class="kpi-lbl">' + esc(k.l) + '</div><div class="kpi-val">' + esc(k.v) + '</div><div class="kpi-sub">' + esc(k.s) + '</div></div>'
  ).join('');
}

let vfPointsCache = [];

function showVfPointReadout(idx) {
  const p = vfPointsCache[idx];
  const box = document.getElementById('vfReadout');
  if (!p || !box) return;
  const modeTag = p.isEclk ? ('eCLK ' + Number(p.bclkMhz).toFixed(1) + ' MHz') : 'Stock 100.0 MHz';
  const acStr = p.allCoreOps
    ? (Math.round(p.allCoreOps).toLocaleString('en-US') + ' ops/s' + (p.allCoreVsStock100Pct !== null && p.allCoreVsStock100Pct !== undefined ? (' (' + fmtPct(p.allCoreVsStock100Pct) + ' vs 100MHz)') : ''))
    : '—';
  const scStr = p.ycSingleSec
    ? (Number(p.ycSingleSec).toFixed(2) + 's 1T' + (p.ycSingleVsStock100Pct !== null && p.ycSingleVsStock100Pct !== undefined ? (' (' + fmtPct(p.ycSingleVsStock100Pct) + ')') : ''))
    : '';
  box.innerHTML =
    '<div><span class="badge chip">' + esc(p.chipId) + '</span> <strong>' + esc(shortCpu(p.cpuName)) + '</strong>' +
    (p.mbName ? (' <span class="sub">&bull; ' + esc(p.mbName) + '</span>') : '') + '</div>' +
    '<div style="display:flex;flex-wrap:wrap;gap:12px;">' +
      '<span>Mode: <strong class="mono">' + esc(modeTag) + '</strong></span>' +
      '<span>Peak: <strong class="mono">' + esc(fmtMhz(p.effectivePeakMhz)) + '</strong></span>' +
      '<span>CO: <strong class="mono">' + esc(fmtCo(p.avgFinalCo)) + '</strong></span>' +
      (p.isEclk ? ('<span>100MHz Equiv: <strong class="mono" style="color:var(--accent)">' + esc(fmtCo(p.equiv100AvgCo)) + '</strong></span>') : '') +
      '<span>All-Core: <strong class="mono">' + esc(acStr) + '</strong></span>' +
      (scStr ? ('<span>Single-Core: <strong class="mono" style="color:var(--green)">' + esc(scStr) + '</strong></span>') : '') +
    '</div>';
}

function renderVfCurve(stats) {
  const box = document.getElementById('vfCurveChart');
  const rawPts = Array.isArray(stats?.vfCurvePoints) ? stats.vfCurvePoints : [];
  const pts = rawPts.filter(p => {
    if (!matchesArch(p)) return false;
    if (activeClockFilter === 'stock' && p.isEclk) return false;
    if (activeClockFilter === 'eclk' && !p.isEclk) return false;
    if (vfAxisMode === 'clock' && (!p.effectivePeakMhz || p.effectivePeakMhz <= 0)) return false;
    return p.avgFinalCo !== null && p.avgFinalCo !== undefined;
  });
  vfPointsCache = pts;

  if (!pts.length) {
    box.innerHTML = '<div class="empty-note">No verified V/F curve points match the current filter yet.</div>';
    const readout = document.getElementById('vfReadout');
    if (readout) {
      readout.innerHTML = '<span>No matching verified chips for this filter &mdash; adjust the architecture or clock lens above to inspect V/F knots.</span>';
    }
    return;
  }

  const W = 680, H = 264, padL = 48, padR = 24, padT = 20, padB = 38;
  const plotW = W - padL - padR, plotH = H - padT - padB;

  const isClockAxis = (vfAxisMode === 'clock');
  const xs = pts.map(p => isClockAxis ? Number(p.effectivePeakMhz) : Number(p.bclkMhz));
  const ys = pts.map(p => Number(p.avgFinalCo));

  let minX = isClockAxis ? Math.floor((Math.min(...xs) - 100) / 100) * 100 : Math.min(99.5, Math.floor(Math.min(...xs) * 2) / 2 - 0.5);
  let maxX = isClockAxis ? Math.ceil((Math.max(...xs) + 100) / 100) * 100 : Math.max(106.0, Math.ceil(Math.max(...xs) * 2) / 2 + 0.5);
  if (maxX <= minX) maxX = minX + (isClockAxis ? 400 : 6);

  let minY = Math.min(-40, Math.floor((Math.min(...ys) - 4) / 5) * 5);
  let maxY = Math.max(20, Math.ceil((Math.max(...ys) + 4) / 5) * 5);

  const xOf = x => padL + ((x - minX) / (maxX - minX)) * plotW;
  // Standard V/F curve orientation: CO rises bottom (-40) to top (+20) as BCLK increases left -> right
  const yOf = co => padT + plotH - ((co - minY) / (maxY - minY)) * plotH;

  let svg = '<svg viewBox="0 0 ' + W + ' ' + H + '">';

  // Horizontal CO grid lines + CO=0 zero-reference line
  for (let co = Math.ceil(minY / 10) * 10; co <= maxY; co += 10) {
    const y = yOf(co);
    const isZero = (co === 0);
    svg += '<line x1="' + padL + '" y1="' + y.toFixed(1) + '" x2="' + (W - padR) + '" y2="' + y.toFixed(1) + '" stroke="' + (isZero ? '#3b5278' : '#1b2840') + '" stroke-dasharray="' + (isZero ? '5,4' : '2,3') + '"/>';
    svg += '<text x="' + (padL - 7) + '" y="' + (y + 3.5).toFixed(1) + '" text-anchor="end" fill="' + (isZero ? '#cbd5e1' : '#8ea4c2') + '" font-size="10" font-weight="' + (isZero ? '700' : '400') + '">' + (co > 0 ? '+' + co : co) + '</text>';
  }

  // Vertical X grid lines
  const xTicks = 6;
  for (let i = 0; i <= xTicks; i++) {
    const xv = minX + ((maxX - minX) * i) / xTicks;
    const x = xOf(xv);
    svg += '<line x1="' + x.toFixed(1) + '" y1="' + padT + '" x2="' + x.toFixed(1) + '" y2="' + (padT + plotH) + '" stroke="#172338"/>';
    const lbl = isClockAxis ? Math.round(xv).toString() : xv.toFixed(1);
    svg += '<text x="' + x.toFixed(1) + '" y="' + (H - 18) + '" text-anchor="middle" fill="#8ea4c2" font-size="10">' + lbl + '</text>';
  }
  svg += '<text x="' + (padL + plotW / 2).toFixed(1) + '" y="' + (H - 4) + '" text-anchor="middle" fill="#64748b" font-size="10">' + (isClockAxis ? 'Verified Peak Boost Clock (MHz)' : 'Asynchronous eCLK / BCLK (MHz)  •  Lower-Right = Stronger V/F Silicon') + '</text>';
  svg += '<text x="13" y="' + (padT + plotH / 2).toFixed(1) + '" text-anchor="middle" fill="#64748b" font-size="10" transform="rotate(-90 13 ' + (padT + plotH / 2).toFixed(1) + ')">Avg CO</text>';

  // Draw Quadratic V/F Tier Iso-Contours on BCLK axis!
  if (!isClockAxis) {
    const contours = [
      { base: -35, label: 'Diamond V/F', col: '#22d3ee', anchorBclk: 104.55, dy: 16 },
      { base: -28, label: 'Gold V/F',    col: '#fbbf24', anchorBclk: 102.9, dy: -6 },
      { base: -21, label: 'Silver V/F',  col: '#94a3b8', anchorBclk: 101.6, dy: -6 }
    ];
    contours.forEach(c => {
      const segs = [];
      for (let b = Math.max(100.0, minX); b <= maxX; b += 0.25) {
        const yv = c.base + vfDemandBasisCo(b);
        if (yv >= minY && yv <= maxY) {
          const px = xOf(b), py = yOf(yv);
          segs.push(px.toFixed(1) + ',' + py.toFixed(1));
        }
      }
      if (segs.length >= 2) {
        svg += '<polyline fill="none" stroke="' + c.col + '" stroke-width="1.25" stroke-dasharray="4,4" opacity="0.45" points="' + segs.join(' ') + '"/>';
        const lb = Math.min(maxX - 0.35, Math.max(minX + 0.6, c.anchorBclk));
        const lyv = c.base + vfDemandBasisCo(lb);
        if (lyv >= minY + 2 && lyv <= maxY - 2) {
          svg += '<text x="' + xOf(lb).toFixed(1) + '" y="' + (yOf(lyv) + c.dy).toFixed(1) + '" text-anchor="middle" fill="' + c.col + '" font-size="9.5" opacity="0.88">' + esc(c.label) + '</text>';
        }
      }
    });
  }

  // Group multi-knot chips to draw connected V/F trajectories
  const byChip = new Map();
  pts.forEach((p, idx) => {
    if (!byChip.has(p.chipId)) byChip.set(p.chipId, []);
    byChip.get(p.chipId).push({ p, idx });
  });

  byChip.forEach(group => {
    if (group.length < 2) return;
    group.sort((a, b) => (isClockAxis ? (a.p.effectivePeakMhz - b.p.effectivePeakMhz) : (a.p.bclkMhz - b.p.bclkMhz)));
    const polyPts = group.map(item => {
      const xv = isClockAxis ? Number(item.p.effectivePeakMhz) : Number(item.p.bclkMhz);
      return xOf(xv).toFixed(1) + ',' + yOf(Number(item.p.avgFinalCo)).toFixed(1);
    }).join(' ');
    svg += '<polyline fill="none" stroke="#a78bfa" stroke-width="2.4" opacity="0.88" points="' + polyPts + '"/>';
  });

  // Draw individual verified knots (slightly jitter overlapping 100.0 MHz points horizontally by a few px only when identical)
  const stockOverlapMap = new Map();
  pts.forEach((p, idx) => {
    const xv = isClockAxis ? Number(p.effectivePeakMhz) : Number(p.bclkMhz);
    const yv = Number(p.avgFinalCo);
    const key = xv.toFixed(1) + '|' + yv.toFixed(1);
    const seen = stockOverlapMap.get(key) || 0;
    stockOverlapMap.set(key, seen + 1);
    const jitterX = seen === 0 ? 0 : ((seen % 2 === 1 ? 1 : -1) * Math.ceil(seen / 2) * 5);

    const cx = xOf(xv) + jitterX;
    const cy = yOf(yv);
    const fill = p.isEclk ? '#fb923c' : '#38bdf8';
    const stroke = p.isEclk ? '#ffedd5' : '#e0f2fe';
    const radius = (byChip.get(p.chipId)?.length || 1) >= 2 ? 6 : 5.2;
    const tip = p.chipId + ' • ' + shortCpu(p.cpuName) + (p.mbName ? (' • ' + p.mbName) : '') +
      ' • ' + Number(p.bclkMhz).toFixed(1) + ' MHz (' + fmtMhz(p.effectivePeakMhz) + ') • CO ' + fmtCo(p.avgFinalCo);
    svg += '<circle cx="' + cx.toFixed(1) + '" cy="' + cy.toFixed(1) + '" r="' + radius + '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="1.5" style="cursor:pointer;" onmouseenter="showVfPointReadout(' + idx + ')" onclick="showVfPointReadout(' + idx + ')"><title>' + esc(tip) + '</title></circle>';
  });

  svg += '</svg>';
  box.innerHTML = svg;

  // Highlight the highest-BCLK point by default in readout if any eCLK point exists
  const bestHighlightIdx = pts.reduce((bestI, cur, i) => (cur.bclkMhz > pts[bestI].bclkMhz ? i : bestI), 0);
  showVfPointReadout(bestHighlightIdx);
}

function renderHistogram(stats) {
  const box = document.getElementById('histChart');
  const hist = stats.coHistogram || [];
  const maxC = Math.max(0, ...hist.map(b => b.count || 0));
  if (!hist.length || maxC === 0) {
    box.innerHTML = '<div class="empty-note">No verified 100 MHz AM5 runs submitted for this filter yet.<br/>Opt in via <code>Run-Undervolty.bat &rarr; S</code> or the local Web Dashboard to put the first chip on the live distribution!</div>';
    return;
  }
  const W = 480, H = 264, padL = 34, padR = 12, padT = 18, padB = 34;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const slotW = plotW / hist.length;
  const barW = Math.max(16, slotW - 12);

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
    svg += '<text x="' + (x + barW / 2).toFixed(1) + '" y="' + (H - 10) + '" text-anchor="middle" fill="#8ea4c2" font-size="9.5">' + esc(b.label) + '</text>';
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
  const entries = Object.entries(stats.failureTotals || {}).sort((a, b) => b[1] - a[1]).slice(0, 6);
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
    html += '<div style="font-size:11px;color:var(--muted);margin-bottom:6px;font-weight:700;letter-spacing:.05em;">TUNING PROFILES (' + totalP + ' stock runs • ' + (profs.deepenedRuns || 0) + ' deepened)</div>';
    html += '<div class="bar-list" style="margin-bottom:14px;">' + profEntries.sort((a, b) => b[1] - a[1]).map(([name, cnt]) => {
      const pct = Math.max(4, Math.round((cnt / totalP) * 100));
      return '<div class="bar-item"><div class="bar-meta"><span>' + esc(name) + '</span><strong class="mono">' + cnt + ' (' + pct + '%)</strong></div>' +
        '<div class="bar-track"><div class="bar-fill" style="width:' + pct + '%;"></div></div></div>';
    }).join('') + '</div>';
  }
  if (rams.length) {
    html += '<div style="font-size:11px;color:var(--muted);margin-bottom:6px;font-weight:700;letter-spacing:.05em;">DDR5 SPEED &amp; PHASE 0 RAM GATE PASS RATE</div>';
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
    if (!matchesArch(c)) return false;
    if (activeClockFilter === 'stock') return (c.completedChips || 0) > 0;
    if (activeClockFilter === 'eclk') return (c.eclkRunsCount || 0) > 0;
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
    const perfVal = c.avgAllCoreGainPct !== null ? fmtPct(c.avgAllCoreGainPct) : fmtPct(c.avgYcGainPct);
    const hasEclk = (c.peakVerifiedBclkMhz || 100) > 100.5;
    const peakCell = c.peakVerifiedClockMhz
      ? ('<strong>' + esc(fmtMhz(c.peakVerifiedClockMhz)) + '</strong>' + (hasEclk ? (' <span class="badge eclk mono">' + Number(c.peakVerifiedBclkMhz).toFixed(1) + '</span>') : ''))
      : '—';
    const meanCoCell = c.meanAvgCo !== null
      ? ('<span class="co-pill mono">' + esc(fmtCo(c.meanAvgCo)) + '</span>')
      : '<span class="sub">eCLK only</span>';

    return '<tr class="clickable' + (isSel ? ' selected' : '') + '" data-cpu="' + esc(c.cpuName) + '" onclick="pickCpuRow(this.getAttribute(\\'data-cpu\\'))">' +
      '<td><strong>' + esc(shortCpu(c.cpuName)) + '</strong></td>' +
      '<td>' + archTag + '</td>' +
      '<td class="num mono">' + (c.completedChips || 0) + (c.eclkRunsCount ? (' <span class="badge eclk">+' + c.eclkRunsCount + ' eCLK</span>') : (' (' + (c.totalRuns || 0) + ')')) + '</td>' +
      '<td class="num">' + meanCoCell + '</td>' +
      '<td class="num mono">' + esc(fmtCo(c.top10AvgCo)) + '</td>' +
      '<td class="num mono">' + esc(fmtCo(c.bestChipAvgCo)) + '</td>' +
      '<td class="num mono">' + peakCell + '</td>' +
      '<td class="num mono">' + (c.meanCoSpread !== null ? c.meanCoSpread.toFixed(1) : '—') + '</td>' +
      '<td class="num mono">' + esc(cppcTxt) + '</td>' +
      '<td class="num mono" style="color:var(--green);font-weight:600;">' + esc(perfVal) + '</td>' +
      '<td class="num mono">' + esc(fmtTempDelta(c.avgTempDeltaC)) + '</td>' +
      '<td class="num mono">' + (c.ramGatePassRatePct !== null ? c.ramGatePassRatePct.toFixed(0) + '%' : '—') + '</td>' +
    '</tr>';
  }).join('');
}

function renderVerifiedChips(stats) {
  const tbody = document.querySelector('#verifiedChipsTable tbody');
  const badge = document.getElementById('eclkCountBadge');
  const rawChips = Array.isArray(stats?.verifiedChips) ? stats.verifiedChips : [];

  // Auto-expand the first multi-BCLK chip once so users immediately see multi-knot trajectories in action!
  if (!hasAutoExpandedMultiBclk && rawChips.length) {
    const firstMulti = rawChips.find(ch => (ch.knotCount || 0) > 1);
    if (firstMulti) expandedChips.add(firstMulti.chipId);
    hasAutoExpandedMultiBclk = true;
  }

  const chips = rawChips.filter(ch => {
    if (!matchesArch(ch)) return false;
    if (activeClockFilter === 'stock') return !!ch.hasStockRun;
    if (activeClockFilter === 'eclk') return !!ch.hasEclkRun;
    return true;
  }).map(ch => {
    const visRuns = (ch.runs || []).filter(r => {
      if (activeClockFilter === 'stock') return !r.isEclk;
      if (activeClockFilter === 'eclk') return !!r.isEclk;
      return true;
    });
    return { ch, visRuns };
  }).filter(item => item.visRuns.length > 0);

  const eclkTotal = chips.reduce((sum, item) => sum + item.visRuns.filter(r => r.isEclk).length, 0);
  badge.textContent = chips.length + ' verified chip' + (chips.length === 1 ? '' : 's') +
    (eclkTotal > 0 ? (' • ' + eclkTotal + ' eCLK knot' + (eclkTotal === 1 ? '' : 's')) : '');

  if (!chips.length) {
    tbody.innerHTML = '<tr><td colspan="7" class="empty-note">No verified chips match the current filter.</td></tr>';
    return;
  }

  const rowsHtml = [];
  chips.forEach(({ ch, visRuns }) => {
    const isExpanded = expandedChips.has(ch.chipId);
    const isMulti = visRuns.length > 1;
    const isStockOnlyLens = (activeClockFilter === 'stock');
    const isEclkOnlyLens = (activeClockFilter === 'eclk');
    const stockRun = visRuns.find(r => !r.isEclk) || null;
    const visPeakRun = visRuns.reduce((best, cur) => {
      if (cur.bclkMhz > best.bclkMhz + 0.05) return cur;
      if (Math.abs(cur.bclkMhz - best.bclkMhz) <= 0.05 && (cur.effectivePeakMhz ?? 0) > (best.effectivePeakMhz ?? 0)) return cur;
      return best;
    }, visRuns[0]);
    const visBestAcRun = visRuns.reduce((best, cur) => ((cur.allCoreOps ?? -1) > (best?.allCoreOps ?? -1) ? cur : best), null);
    const visBestScRun = visRuns.reduce((best, cur) => {
      if (cur.ycSingleSec === null || cur.ycSingleSec === undefined) return best;
      if (!best || best.ycSingleSec === null || cur.ycSingleSec < best.ycSingleSec) return cur;
      return best;
    }, null);

    const archTag = (String(ch.archGen || '').toLowerCase().includes('zen5') ? '<span class="badge zen5">Zen 5</span>' : '<span class="badge zen4">' + esc(ch.archGen || 'AM5') + '</span>') +
      (ch.isX3d ? ' <span class="badge x3d">X3D</span>' : '');
    const mbLabel = ch.mbName ? esc(ch.mbName) : '<span class="sub">AM5 Motherboard</span>';
    let displayModeLabel = ch.clockModeLabel;
    let displayHasEclkBadge = ch.hasEclkRun;
    if (isStockOnlyLens) {
      displayModeLabel = 'Stock 100 MHz';
      displayHasEclkBadge = false;
    } else if (isEclkOnlyLens) {
      const minB = Math.min(...visRuns.map(r => r.bclkMhz));
      const maxB = Math.max(...visRuns.map(r => r.bclkMhz));
      displayModeLabel = visRuns.length === 1
        ? ('eCLK (' + maxB.toFixed(1) + ' MHz)')
        : ('eCLK (' + visRuns.length + ' speeds: ' + minB.toFixed(1) + '–' + maxB.toFixed(1) + ' MHz)');
      displayHasEclkBadge = true;
    }
    const modeBadge = displayHasEclkBadge
      ? ('<span class="badge eclk">' + esc(displayModeLabel) + '</span>')
      : '<span class="badge">Stock 100 MHz</span>';
    const ramBit = ch.ramMts ? (' <span class="sub mono">DDR5-' + esc(ch.ramMts) + '</span>') : '';

    // Stock 100 CO cell (shows empirical 100 MHz CO when present, else Est. V/F badge)
    let stockCoCell = '';
    if (ch.hasStockRun && ch.stockAvgCo !== null) {
      const rng = (ch.stockMinCo !== null && ch.stockMaxCo !== null && ch.stockMinCo !== ch.stockMaxCo)
        ? ('<div class="sub mono">' + esc(fmtCo(ch.stockMinCo)) + '..' + esc(fmtCo(ch.stockMaxCo)) + '</div>')
        : '';
      stockCoCell = '<span class="co-pill mono">' + esc(fmtCo(ch.stockAvgCo)) + '</span>' + rng;
    } else {
      stockCoCell = '<span class="co-pill est mono">' + esc(fmtCo(ch.equiv100AvgCo)) + '</span><div class="sub">Est. 100 MHz V/F</div>';
    }

    // Peak Clock / BCLK cell (respects active clock lens!)
    const shownPeakBclk = isStockOnlyLens && stockRun ? stockRun.bclkMhz : visPeakRun.bclkMhz;
    const shownPeakClock = isStockOnlyLens && stockRun ? stockRun.effectivePeakMhz : visPeakRun.effectivePeakMhz;
    const shownPeakCo = isStockOnlyLens && stockRun ? stockRun.avgFinalCo : visPeakRun.avgFinalCo;
    const peakBclkBadge = shownPeakBclk > 100.5
      ? ('<span class="badge eclk mono">' + Number(shownPeakBclk).toFixed(1) + ' MHz</span>')
      : '<span class="sub mono">100.0 MHz</span>';
    const peakCoNote = shownPeakBclk > 100.5
      ? ('<div class="sub mono">CO ' + esc(fmtCo(shownPeakCo)) + ' @ ' + Number(shownPeakBclk).toFixed(1) + '</div>')
      : '';
    const peakCell = '<div><strong>' + esc(fmtMhz(shownPeakClock)) + '</strong> ' + peakBclkBadge + '</div>' + peakCoNote;

    // Performance vs 100 MHz cell (All-Core + Single-Core, scoped to visible runs!)
    const perfLines = [];
    if (visBestAcRun && visBestAcRun.allCoreOps) {
      const gainTag = (visBestAcRun.allCoreVsStock100Pct !== null && visBestAcRun.allCoreVsStock100Pct !== undefined)
        ? (' <span style="color:var(--green);font-weight:700;">(' + esc(fmtPct(visBestAcRun.allCoreVsStock100Pct)) + ')</span>')
        : '';
      perfLines.push('<div class="mono">' + Math.round(visBestAcRun.allCoreOps).toLocaleString('en-US') + ' ops/s' + gainTag + '</div>');
    }
    if (visBestScRun && visBestScRun.ycSingleSec) {
      const scGain = (visBestScRun.ycSingleVsStock100Pct !== null && visBestScRun.ycSingleVsStock100Pct !== undefined)
        ? (' <span style="color:var(--accent);font-weight:700;">(' + esc(fmtPct(visBestScRun.ycSingleVsStock100Pct)) + ')</span>')
        : '';
      perfLines.push('<div class="sub mono">1T yC ' + Number(visBestScRun.ycSingleSec).toFixed(2) + 's' + scGain + '</div>');
    }
    const perfCell = perfLines.length ? perfLines.join('') : '<span class="sub">—</span>';

    // Silicon Rank cell (Stock-Anchored vs Est. V/F)
    const isEstRank = (ch.tierBasis === 'estimated_vf' || ch.tierBasis === 'fmax_guarded_vf');
    const basisNote = ch.tierBasis === 'stock_verified'
      ? ('Top ' + esc(ch.topPercent) + '% • 100 MHz')
      : (ch.tierBasis === 'fmax_guarded_vf' ? ('Top ' + esc(ch.topPercent) + '% • FMax Est.') : ('Top ' + esc(ch.topPercent) + '% • Est. V/F'));
    const rankCell = '<span class="' + tierBadgeClass(ch.bestTier, isEstRank) + '">' + esc(ch.bestTier || 'Ranked') + '</span>' +
      '<div class="sub">' + basisNote + '</div>';

    // Profile & Knots cell
    const soakNum = Number(visPeakRun.soakHours ?? ch.stockSoakHours ?? 0);
    const soakStr = soakNum >= 1 ? (soakNum.toFixed(1) + 'h') : (soakNum.toFixed(2) + 'h');
    const knotNoun = isEclkOnlyLens ? ' eCLKs ' : ' BCLKs ';
    const expandCtrl = isMulti
      ? (' <button type="button" class="expand-btn" onclick="event.stopPropagation();toggleChipExpand(\\'' + esc(ch.chipId) + '\\')">' + (isExpanded ? 'Hide ' : 'Show ') + visRuns.length + knotNoun + (isExpanded ? '▴' : '▾') + '</button>')
      : '';
    const depthCell = '<div><strong>' + esc(visPeakRun.profileName || ch.stockProfileName || 'Custom') + '</strong> <span class="sub">&bull; ' + esc(soakStr) + '</span></div>' +
      (expandCtrl ? ('<div style="margin-top:3px;">' + expandCtrl + '</div>') : '');

    rowsHtml.push(
      '<tr class="' + (isMulti ? 'clickable' : '') + '"' + (isMulti ? (' onclick="toggleChipExpand(\\'' + esc(ch.chipId) + '\\')"') : '') + '>' +
        '<td><div><span class="badge chip">' + esc(ch.chipId) + '</span> <strong>' + esc(shortCpu(ch.cpuName)) + '</strong></div><div style="margin-top:3px;">' + archTag + '</div></td>' +
        '<td><span class="mb-cell" title="' + esc(ch.mbName || '') + '">' + mbLabel + '</span><div style="margin-top:3px;">' + modeBadge + ramBit + '</div></td>' +
        '<td class="num">' + stockCoCell + '</td>' +
        '<td class="num">' + peakCell + '</td>' +
        '<td class="num">' + perfCell + '</td>' +
        '<td>' + rankCell + '</td>' +
        '<td>' + depthCell + '</td>' +
      '</tr>'
    );

    if (isMulti && isExpanded) {
      visRuns.forEach(kr => {
        const kCoCls = Number(kr.avgFinalCo) > 0 ? 'co-pill pos mono' : 'co-pill mono';
        const kRange = (kr.minFinalCo !== null && kr.maxFinalCo !== null && kr.minFinalCo !== kr.maxFinalCo)
          ? (' <span class="sub mono">(' + esc(fmtCo(kr.minFinalCo)) + '..' + esc(fmtCo(kr.maxFinalCo)) + ')</span>')
          : '';
        const kAc = kr.allCoreOps
          ? (Math.round(kr.allCoreOps).toLocaleString('en-US') + ' ops/s' + (kr.allCoreVsStock100Pct !== null && kr.allCoreVsStock100Pct !== undefined ? (' <span style="color:var(--green)">(' + esc(fmtPct(kr.allCoreVsStock100Pct)) + ')</span>') : ''))
          : '—';
        const kSc = kr.ycSingleSec
          ? ('<div class="sub mono">1T ' + Number(kr.ycSingleSec).toFixed(2) + 's' + (kr.ycSingleVsStock100Pct !== null && kr.ycSingleVsStock100Pct !== undefined ? (' <span style="color:var(--accent)">(' + esc(fmtPct(kr.ycSingleVsStock100Pct)) + ')</span>') : '') + '</div>')
          : '';
        const kSoak = Number(kr.soakHours || 0);
        const kSoakStr = kSoak >= 1 ? (kSoak.toFixed(1) + 'h') : (kSoak.toFixed(2) + 'h');
        const kModeBadge = kr.isEclk
          ? ('<span class="badge eclk mono">' + Number(kr.bclkMhz).toFixed(1) + ' MHz eCLK</span>')
          : '<span class="badge ok mono">100.0 MHz Stock</span>';
        rowsHtml.push(
          '<tr class="knot-row">' +
            '<td style="padding-left:24px;"><span class="sub">&lfloor;</span> ' + kModeBadge + '</td>' +
            '<td class="sub mono">Peak ' + esc(fmtMhz(kr.effectivePeakMhz)) + (kr.peakTempC ? (' &bull; ' + Number(kr.peakTempC).toFixed(1) + '°C') : '') + '</td>' +
            '<td class="num"><span class="' + kCoCls + '">' + esc(fmtCo(kr.avgFinalCo)) + '</span>' + kRange + '</td>' +
            '<td class="num mono" style="color:var(--accent);">Equiv ' + esc(fmtCo(kr.equiv100AvgCo)) + '</td>' +
            '<td class="num mono"><div>' + kAc + '</div>' + kSc + '</td>' +
            '<td><span class="' + tierBadgeClass(kr.vfTier, kr.tierBasis === 'estimated_vf' || kr.tierBasis === 'fmax_guarded_vf') + '">' + esc(kr.vfTier) + '</span></td>' +
            '<td class="sub">' + esc(kr.profileName || 'Custom') + ' &bull; ' + esc(kSoakStr) + '</td>' +
          '</tr>'
        );
      });
    }
  });

  tbody.innerHTML = rowsHtml.join('');
}

function renderAllActive(active) {
  if (!active) return;
  const ts = String(active.generatedUtc || '').replace('T', ' ').slice(0, 19);
  document.getElementById('updatedLine').textContent =
    'Live Cloudflare D1 Community Telemetry • ' + (selectedCpu ? ('Filtered: ' + selectedCpu) : 'All AMD AM5 CPUs') + ' • Updated ' + ts + ' UTC';

  const banner = document.getElementById('earlyBanner');
  const chipsNow = active.totals?.completedChips || 0;
  if (chipsNow < 5) {
    banner.style.display = 'block';
    banner.innerHTML = '<strong>Community Database Live (Early Adopter Phase — ' + chipsNow + ' verified stock chip' + (chipsNow === 1 ? '' : 's') + ' so far):</strong> ' +
      'Silicon Lottery percentiles use calibrated AM5 family reference priors until 5+ community chips are submitted for an exact CPU SKU, then switch automatically to 100% live empirical rankings. ' +
      'Run Undervolty and opt in via <code>Run-Undervolty.bat &rarr; S</code> or sync multi-BCLK saved profiles with <code>Submit-Telemetry.ps1 -SyncSavedProfiles</code>!';
  } else {
    banner.style.display = 'none';
  }

  renderKpis(active);
  renderVfCurve(active);
  renderHistogram(active);
  renderStageTemps(active);
  renderFailures(active);
  renderRamAndProfiles(active);
  renderLeaderboard();
  renderVerifiedChips(active);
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

    renderAllActive(filteredStats || allStats);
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

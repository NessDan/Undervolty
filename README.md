<div align="center">

# ⚡ Undervolty

### Stop guessing all-core `-20`. Automated Per-Core Curve Optimizer & PBO2 Discovery for AMD AM5.

**Ryzen 7000 • 7000X3D • 8000G/F • 9000 • 9000X3D** *(6C–16C, Single- & Dual-CCD, SMT On/Off)*<br/>
**ASUS • MSI • Gigabyte • ASRock • A620 / Locked OEM Boards**

<p>
  <a href="https://github.com/NessDan/Undervolty/releases/latest/download/Undervolty-Setup.exe"><img src="https://img.shields.io/badge/Download-Undervolty--Setup.exe-22C55E?style=for-the-badge&logo=windows&logoColor=white" alt="Download Undervolty-Setup.exe" /></a>
  <img src="https://img.shields.io/badge/Platform-AMD%20AM5%20Zen%204%20%26%20Zen%205-ED1C24?style=for-the-badge&logo=amd&logoColor=white" alt="AMD AM5 Zen 4 & Zen 5" />
  <img src="https://img.shields.io/badge/3D%20V--Cache-7000X3D%20%26%209000X3D%20Safe-F59E0B?style=for-the-badge" alt="X3D Safe" />
  <img src="https://img.shields.io/badge/Desktop%20%26%20Tray-Zero%20.NET%20Download-38BDF8?style=for-the-badge" alt="Zero-Install Native Windows App" />
  <img src="https://img.shields.io/badge/Express%20Tune-~30%20Minutes-10B981?style=for-the-badge" alt="30-Minute Express Mode" />
  <a href="https://undervolty-api.undervolty.workers.dev/stats"><img src="https://img.shields.io/badge/Live%20AM5%20Stats-Silicon%20Lottery-A855F7?style=for-the-badge" alt="Live AM5 Community Stats" /></a>
</p>

<p>
  <a href="https://undervolty-api.undervolty.workers.dev/stats">Live Community Stats</a> •
  <a href="#-native-windows-desktop--system-tray-app">Native Desktop &amp; Tray App</a> •
  <a href="#-verified-real-hardware-results-4233-hour-soak">Real Hardware Proof</a> •
  <a href="#-why-undervolty">Why Not All-Core -20?</a> •
  <a href="#-catching-silent-clock-stretching--x3d-protection">Clock-Stretch &amp; X3D</a> •
  <a href="#-speed-profiles">Speed Profiles</a> •
  <a href="#-quick-start">Quick Start</a> •
  <a href="#-how-the-8-phase-pipeline-works">8-Phase Pipeline</a> •
  <a href="#-safety-architecture">Safety</a>
</p>

<br/>

<img src="docs/assets/web-control-center-hero.png" alt="Undervolty Live Web Control Center running on a 16-core Dual-CCD Ryzen 9 9950X3D" width="100%" />

<sub><em>Live Web Control Center (<code>http://localhost:8484</code> &amp; same-LAN phone monitoring <code>http://&lt;LAN-IP&gt;:8484</code>) — Dual-CCD <code>V-Cache</code> vs <code>Freq</code> tracking, live Tctl &amp; clock sparklines, per-core BIOS table, 100/100 Pre-Flight Doctor, and zero-AutoLogon <code>SYSTEM</code> recovery.</em></sub>

</div>

---

## 🖥️ Native Windows Desktop & System Tray App (`Undervolty.exe`)

Need a fast, set-and-forget daily-driver control center without opening a browser or keeping a terminal alive? Double-click **`Undervolty.bat`** (or choose **`A`** inside **`Run-Undervolty.bat`**) to launch **`Undervolty.exe`** — a lightweight, zero-install native Windows desktop & System Tray app:

<div align="center">
  <img src="docs/assets/native-tray-app.png" alt="Undervolty.exe Native Dark Windows Desktop and System Tray Control Center" width="100%" />
  <sub><em>Native dark Windows Desktop &amp; System Tray Control Center (<code>Undervolty.exe</code>) — Dual-CCD <code>CCD0 V-Cache</code> / <code>CCD1 Freq</code> per-core matrix, interactive Safety Margin Dial, Task Manager Startup Guard, offline Phone BIOS QR code, and Saved Local Tune History.</em></sub>
</div>

- **Zero .NET Download on Windows 10/11 (`< 200 KB` binary, `< 0.3s` build):** Targets Windows' built-in **.NET Framework 4.8 (`net48`, x64)** and compiles automatically on first launch via `%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319\csc.exe` with **0 MB external runtime downloads** (no `.NET` SDK or `pwsh` required just to build/launch the tray UI!).
- **Featherweight Daily Footprint (`~10–20 MB` RAM, `0.0%` idle CPU):** Closing the window hides cleanly to the Windows System Tray, pauses all UI refresh timers (`0.0%` CPU), and trims working memory. Single-instance IPC focuses the existing window when re-launched.
- **Native Windows Task Manager Startup Integration:** Registers `Undervolty --tray` under `HKCU\...\Run` and respects Windows **Task Manager → Startup Apps** (`StartupApproved\Run`) natively — disabling Undervolty in Task Manager automatically pauses boot-time Curve Optimizer at stock `CO = 0` without deleting your tune!
- **Non-Destructive Safety Margin Dial (`+0 / +1 / +2 / +3 / +5 / Stock 0`) & Per-Core Nudge:** If a new game or BIOS update ever feels borderline, dial all cores uniformly safer (`+1`, `+2`, `+3`, `+5`) or nudge an individual core with `-` / `+` right from the Control Center or System Tray menu — your raw `discoveredFinalCo` stays preserved and negative cores clamp safely at `0`.
- **Post-Crash Startup Protection:** If Windows ever experiences an unexpected BSOD / WHEA crash after a boot profile was applied, the next startup holds safely at stock `CO = 0` and pops a crisp **Crash Recovery Dialog** with 1-click **`Take All Cores Up +2 & Re-Apply`**, **`Take Core X Up +2 Only & Re-Apply`** (when WHEA attributes a specific core), **`Re-Apply Previous CO`**, or **`Stay at Stock CO = 0`**.

---

## 🔥 Verified Real Hardware Results (42.33-Hour Soak)

Every AM5 chip has silicon variance across its cores. Instead of crashing on your weakest core or leaving performance on the table, **Undervolty** discovers each physical core's exact frontier, verifies **real** performance gain without clock stretching, and recovers from hard reboots automatically behind your Windows lock screen.

Here are the **unmodified results from a full 42.33-hour real hardware soak** (`AMD Ryzen 5 8400F` on an `ASUS ROG STRIX X870E-E GAMING WIFI`, `FullWeek` profile — **3 hard reboots & 7 math rounding errors caught and recovered completely unattended**):

| Metric | Stock (`CO = 0`) | Tuned Per-Core CO | Real-World Improvement | Peak Temp Change |
|---|---:|---:|---:|---:|
| **Cinebench 2024 Multi-Core** | `752.0 pts` | **`804.4 pts`** | **`+6.97%` faster** | `76.0°C` → **`62.75°C` (`-13.25°C` cooler)** |
| **Cinebench 2024 Single-Core** | `104.7 pts` | **`106.7 pts`** | **`+1.91%` faster** | `64.75°C` → **`50.25°C` (`-14.50°C` cooler)** |
| **y-cruncher Pi 250M Multi** | `6.719 s` | **`5.917 s`** | **`+11.94%` faster** | `75.88°C` → **`62.00°C` (`-13.88°C` cooler)** |
| **y-cruncher Pi 50M Single** | `5.231 s` | **`5.165 s`** | **`+1.26%` faster** | `63.62°C` → **`54.25°C` (`-9.37°C` cooler)** |
| **Discovered Per-Core Curve** | `[0, 0, 0, 0, 0, 0]` | **`[-29, -37, -37, -38, -38, -36]`** | **9-unit spread across cores!** | `42.33h` zero-error soak verified |

> **Why all-core undervolting fails:** On this chip, an all-core **`-30`** crashes Core 0 under AVX-512 / Prime95 Small — while an all-core **`-25`** leaves **`11` to `13` units of free undervolt headroom** completely unused on Cores 1–5.

<div align="center">
  <img src="docs/assets/verified-results-dashboard.png" alt="Offline Interactive Results Dashboard generated from the verified 42.33-hour AM5 hardware run" width="100%" />
  <sub><em>Actual offline <code>reports/dashboard.html</code> generated from the 42.33-hour verified run — including per-core convergence chart, full crash/error audit trail, and tailored ASUS BIOS entry steps.</em></sub>
</div>

---

## 🎯 Why Undervolty?

| Capability | All-Core BIOS Guesswork (`-20`) | Ryzen Master Auto-CO | Manual CoreCycler + Spreadsheets | **⚡ Undervolty** |
|---|:---:|:---:|:---:|:---:|
| **True Per-Core Silicon Binning** | ❌ Limited by weakest core | ⚠️ Often overly optimistic | ✅ Manual | ✅ **Fully automated binary + 1-unit refinement** |
| **Silent Clock-Stretching Detection** | ❌ Blind to FPS loss | ❌ None | ❌ None | ✅ **Live MSR `APERF/MPERF` + throughput knee map** |
| **Multi-Vector Stress Gauntlet** | ❌ Usually 1 bench | ⚠️ Light load | ⚠️ Manual config edits | ✅ **AVX-512 + AVX2 + Peak-FMax SSE + C6 Idle Pulse** |
| **Unattended Hard-Crash Recovery** | ❌ Manual BIOS reset | ❌ Stops on reboot | ❌ Manual log review | ✅ **Zero-AutoLogon `SYSTEM` `AtStartup` behind lock screen** |
| **Dual-CCD WHEA Core Attribution** | ❌ Guesswork | ❌ None | ⚠️ OS thread guesses | ✅ **Hardware `CPUID` x2APIC ID → exact physical core** |
| **3D V-Cache Thermal Protection** | ❌ Manual | ⚠️ Static | ❌ Manual | ✅ **Auto `87°C` (7000X3D) / `90°C` (9000X3D) CCD watchdog** |
| **Time to Verified Daily Tune** | Hours of trial & error | ~1 hr (often unstable) | Days of babysitting | ✅ **`~30 min` (`Express`) or `~2 hrs` (`Standard`)** |
| **A620 / Locked OEM Board Support** | ❌ No BIOS CO menu | ❌ Blocked | ❌ N/A | ✅ **Silent boot auto-apply + 3-min anti-bootloop guard** |

---

## 📈 Catching Silent Clock Stretching & X3D Protection

On Zen 4 and Zen 5, pushing Curve Optimizer too negative doesn't always cause a blue screen — it frequently triggers **clock stretching**, where Windows still *reports* `5425 MHz` while effective execution clocks quietly plunge and your gaming 1% lows drop.

In **Phase 3**, **Undervolty** sweeps every single core from `0` to its crash frontier while reading real deterministic ops/sec alongside hardware **MSR `APERF/MPERF` effective-to-reported clock ratios**, automatically capping each core right at its **true peak-performance knee** before efficiency drops off:

<div align="center">
  <img src="docs/assets/clock-stretch-and-bios-guide.png" alt="Ryzen 7 9800X3D offline dashboard demonstrating clock-stretching knee detection and Gigabyte BIOS entry guide" width="100%" />
  <sub><em>Simulated Ryzen 7 9800X3D / Gigabyte X870E showcase — watch Core 0's throughput peak at <code>CO -28</code>, then drop sharply at <code>-32</code> / <code>-36</code> as Effective/Reported clock ratio crosses below the <code>0.965</code> red line.</em></sub>
</div>

### Built First-Class for All AM5 Silicon
- **Zen 4 & Zen 5 Universal Support:** Works out of the box across **Ryzen 7000 / 7000X3D (`Raphael`)**, **8000G / 8000F (`Phoenix` / `HawkPoint`)**, and **9000 / 9000X3D (`GraniteRidge` / `StrixPoint`)** — 6C, 8C, 12C, and 16C, with **SMT Enabled or Disabled** (via `GetLogicalProcessorInformationEx` — zero hardcoded `core * 2` assumptions).
- **X3D Automatic Thermal & FMax Guardrails:** Automatically enforces **`87°C` on Zen 4 7000X3D** (TjMax 89°C), **`90°C` on Zen 5 9000X3D** (TjMax 95°C), and **`92°C` on non-X3D AM5** across `max(Tctl, CCD0, CCD1)`, while cleanly skipping fused FMax writes on locked 7000X3D chips and scaling PBO candidates up to `High_200W` / `Uncapped_230W` on Dual-CCD processors.
- **Multi-Vendor BIOS Entry Guides:** Automatically detects your motherboard and prints exact menu paths for **ASUS, MSI, Gigabyte, and ASRock** — or installs a safe boot-time SMU applier (`Install-BootOverclock.ps1`) for **A620 / locked OEM** boards with no BIOS Curve Optimizer menu.

---

## ⏱️ Speed Profiles

Choose how fast or how deep you want to go *(estimates for **6C–8C** CPUs; per-core Phases 2–4 scale roughly linearly on **12C–16C Dual-CCD** chips)*:

| Profile | Est. Duration (6C–8C) | 12C–16C Scaling | Safety Buffer | Cinebench | Best For |
|---|---:|---:|---:|---|---|
| **`Express`** | **~25–35 min** | ~50–70 min | `+2` CO | Off *(built-in bench)* | Fast first tune, sanity check, or testing new hardware |
| **`Standard`** *(Recommended)* | **~1.8–2.5 hrs** | ~3.5–5 hrs | `+2` CO | Off *(optional)* | Daily-driver sweet spot with deep per-core validation |
| **`Overnight`** | **~8–10 hrs** | ~14–18 hrs | `+1` CO | Off *(optional)* | Enthusiast tune while you sleep |
| **`FullWeek`** | **~5–6 days** | ~6–8 days | `+1` CO | On *(if installed)* | Maximum-performance multi-day thermal & idle soak |

> **Progressive Profile Deepening (`Express` → `Standard` → `Overnight` → `FullWeek`):** Start fast with a 30-minute `Express` tune — if you later want deeper stability validation, Undervolty preserves your Phase 0–3 baseline, PBO envelope, and per-core clock-stretch knees and jumps straight into **Phase 4 (`-UpgradeFromPrevious`)**, picking up halfway done instead of starting from `CO = 0`!
>
> **Why Undervolty is dramatically faster:** Built-in deterministic multi-core & per-core microbenchmarks (`SmuCtl bench --all-cores`) eliminate mandatory Cinebench overhead, **Killer-First Stage Ordering** re-tests whichever workload caused a core's failure *first* after backing off, and **Fast-Fail Screening Slices** catch weak candidates in 45 seconds before committing to 30–45 minute stages.
>
> *(Pass `-IncludeCinebench` to include Cinebench 2024 on any profile, `-UpgradeFromPrevious` to deepen an existing tune from Phase 4, or `-StartFromCurrentCo` to refine an existing BIOS/SMU tune instead of starting at `CO = 0`. Legacy `Quick` profile is also retained.)*

---

## 🚀 Quick Start

<div align="center">
  <img src="docs/assets/cli-launcher-and-doctor.png" alt="Run-Undervolty.bat interactive launcher and AM5 Pre-Flight System Doctor CLI" width="100%" />
  <sub><em>Zero-setup <code>Run-Undervolty.bat</code> launcher with live status &amp; Phone/LAN monitor link (left) &amp; 11-point <code>AM5 Pre-Flight System Doctor</code> (right).</em></sub>
</div>

### Requirements
- **CPU:** Any AMD AM5 Ryzen 7000 / 7000X3D / 8000G / 8000F / 9000 / 9000X3D processor (6–16 cores, SMT On or Off)
- **Motherboard:** Any AM5 chipset (X870E, X870, X670E, X670, B850, B840, B650E, B650, A620)
- **OS & Runtime:** Windows 10/11 64-bit, **PowerShell 7 (`pwsh`)** *(auto-offered via `winget` on first launch if missing)*, and Administrator privileges for live SMU access
  - Signed **PawnIO** driver installs automatically during Setup
  - **`git` is NOT required** — Setup downloads pinned `ZenStates-Core` directly over HTTPS (with full-SHA `git` fallback), supports **`.NET 8 / 9 / 10` SDK**, and automatically installs `.NET 10 SDK` via `winget` if needed to build `bin\SmuCtl\SmuCtl.exe` (or reuses an up-to-date `SmuCtl.exe`)
  - Missing 7-Zip is handled automatically via standalone `7zr.exe`

### 1. BIOS Pre-Flight *(5 Minutes)*
Follow [`docs/BIOS_PREFLIGHT_CHECKLIST.md`](docs/BIOS_PREFLIGHT_CHECKLIST.md) for **ASUS, MSI, Gigabyte, or ASRock**:
- Enable your daily **EXPO / XMP** profile *before* CPU Curve Optimizer tuning.
- Set **PBO Limits** to `Motherboard` / `Advanced` and optional **Boost Clock Override** (`+200 MHz` on non-X3D or supported 9000X3D; `Auto` on 7000X3D).
- Keep **BIOS Curve Optimizer = `Disabled` / `0`** for fresh discovery so any hard crash boots straight back to stock voltage.
- Keep **Global C-state Control = `Enabled`** so idle-transient crashes are caught during testing.

### 2. Install & Launch — Zero Manual Setup Required!

**Option A — 1-Click Windows Installer *(Recommended)*:**
1. Download **[`Undervolty-Setup.exe`](https://github.com/NessDan/Undervolty/releases/latest/download/Undervolty-Setup.exe)** from [GitHub Releases](https://github.com/NessDan/Undervolty/releases/latest) *(bundles prebuilt `Undervolty.exe` + self-contained `SmuCtl.exe` — **0 MB `.NET` download** required!)*.
2. Double-click **`Undervolty-Setup.exe`** — installs cleanly to `%LOCALAPPDATA%\Programs\Undervolty` (zero UAC to install!), adds **Start Menu** & **Desktop** shortcuts, registers a clean uninstaller in **Windows Settings → Installed Apps**, and stores your discovered CO profiles & tune history permanently in **`%LOCALAPPDATA%\Undervolty`** so updates or cleaning your `Downloads` folder never lose your tunes!

**Option B — 1-Line PowerShell Installer *(SHA-256 Verified)*:**
```powershell
irm https://raw.githubusercontent.com/NessDan/Undervolty/main/install.ps1 | iex
```

**Option C — Portable ZIP or Source Clone:**
Download **`Undervolty-Portable-win-x64.zip`** from [Releases](https://github.com/NessDan/Undervolty/releases/latest) (or `git clone`) and double-click **`Undervolty.bat`** (auto-compiles `Undervolty.exe` in `< 1s` using Windows' built-in compiler; if launched from `Downloads`, offers a 1-click **"Install to PC"** button) or **`Run-Undervolty.bat`**:
- **`A)` Native Desktop & System Tray App** — Interactive Safety Margin Dial, Dual-CCD curve matrix, Phone BIOS QR, and Task Manager Startup toggle
- **`1)` `Express` (~30 min)** — Fast per-core undervolt + PBO tune (`+2` safety buffer)
- **`2)` `Standard` (~2.5 hrs, Recommended)** — Daily-driver validation (`+2` safety buffer)
- **`3)` `Overnight` (~8–10 hrs)** — Deep multi-workload validation (`+1` buffer)
- **`4)` `FullWeek` (~5–6 days)** — Maximum 42h soak + Cinebench (`+1` buffer)

**On your first run, Undervolty automatically sets up every prerequisite** — installing **PawnIO**, building (or reusing) `bin\SmuCtl\SmuCtl.exe`, staging `y-cruncher` and `Prime95`, creating a Windows System Restore Point, configuring S3 Sleep & BSOD auto-reboot protection, arming **`Undervolty-Resume`** (`SYSTEM` crash recovery) + **`Undervolty-UI`** (auto-opens live progress when you log back in after a reboot), and opening port `8484` strictly to your **Private / LocalSubnet LAN** so you can watch live progress from your phone or laptop!

*(Power users can still run `pwsh -File .\scripts\Setup-Environment.ps1 -AutoElevate` or `pwsh -File .\scripts\Test-SystemDoctor.ps1` standalone anytime.)*

### 3. Monitor Live on This PC or Scan the Terminal QR Code With Your Phone
As soon as a run starts (and automatically after every crash reboot!), Undervolty starts the **Live Web Control Center** quietly in the background (without hijacking your desktop browser!) and displays a **scannable terminal QR code** + LAN URL right inside the run window:
- **Scan on your phone (same Wi-Fi / LAN):** Point your iPhone/Android camera at the QR code in the terminal to open `http://<YOUR-LAN-IP>:8484` instantly — stays live right through BSOD reboots while your PC sits at the lock screen!
- **On this PC:** Open `http://localhost:8484` anytime (or press **`W`** in **`Run-Undervolty.bat`**). If your PC crashes and reboots unattended in Session 0, logging back in pops up a clean terminal status monitor (`Show-Status.ps1 -Watch`) with the QR code and live progress bar.
```powershell
# Recommended daily-driver run (~2–2.5 hours; auto-sets up prerequisites on first run)
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -SkipBootGrace

# Fast ~30-minute Express run
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Express -SkipBootGrace

# Deepen a completed Express tune into Standard or Overnight (skips Phases 0-3!)
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -UpgradeFromPrevious -SkipBootGrace

# Preview exact anonymous JSON or opt in to check your Silicon Lottery Percentile
pwsh -File .\scripts\Submit-Telemetry.ps1 -Preview
pwsh -File .\scripts\Submit-Telemetry.ps1 -OptIn -SubmitNow

# Refine an existing BIOS/SMU Curve Optimizer tune instead of starting at CO = 0
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -StartFromCurrentCo -SkipBootGrace

# Live CLI status table + refresh offline HTML dashboard
pwsh -File .\scripts\Show-Status.ps1 -OpenDashboard
```

### 4. Apply Your Verified Tune & Clean Up
When a run completes (whether while you're at your PC or after an unattended crash-recovered overnight run when you log back into Windows), **Undervolty automatically opens your interactive Results & Next-Steps page in your browser** — never leaving you staring at a blank desktop — with two clear paths right at the top:
- **Option A — 1-Click Windows Boot Auto-Apply (Easiest / Works on ALL boards including A620 & OEM):** Click **Enable Auto-Apply on Windows Boot** right inside the browser (or `Run-Undervolty.bat` → **`B`**) to install `Undervolty-ApplyBootProfile`, which silently applies your verified per-core CO + thermal cap on every startup with a 3-minute anti-bootloop guard.
- **Option B — Permanent UEFI BIOS Entry (ASUS / MSI / Gigabyte / ASRock — Zero Background Software):** Follow the tailored step-by-step menu path for your detected motherboard, and **scan the offline Phone BIOS Cheat-Sheet QR Code** right off the Results card so your exact per-core numbers stay on your phone screen while your PC is rebooted inside UEFI BIOS!
- **One-Command Cleanup:** Remove discovery resume tasks, LAN firewall rule, unpause Windows Update, and restore power settings (`Run-Undervolty.bat` → **`R`**):
  ```powershell
  pwsh -File .\scripts\Restore-SystemSettings.ps1
  ```
  *(Pass `-KeepSmuProfile` if you installed `Undervolty-ApplyBootProfile` for Windows Boot Auto-Apply and want to keep it active.)*

---

## 🏆 Opt-In Silicon Lottery Percentile & Live Public Community Stats

🔗 **[Explore the Live Public AM5 Community Stats Page → `https://undervolty-api.undervolty.workers.dev/stats`](https://undervolty-api.undervolty.workers.dev/stats)** *(interactive Silicon Lottery percentile calculator, per-CPU leaderboard with deep-linkable `?cpu=` URLs, per-phase temperature charts, workload failure breakdown, DDR5 stability rates, and raw JSON at `/api/v1/stats`)*

Want to know if your chip is a golden sample? When you explicitly **opt in** (via **`Run-Undervolty.bat` → `S`**, the first-run prompt, or the **Silicon Lottery** card in the Live Web Control Center), Undervolty submits a strictly anonymous summary of your completed tune to our open-source **Cloudflare Workers + D1** backend ([`cloud/undervolty-telemetry/`](cloud/undervolty-telemetry/)) and unlocks your live **Silicon Lottery Community Ranking** card right inside `FINAL_REPORT.md`, `dashboard.html`, and the Web Control Center:

- **Tier & Percentile Gauge:** Ranks your verified average Curve Optimizer against the AM5 community (**Diamond / Gold / Silver / Bronze Silicon**, e.g. `Top 7% — 93rd Percentile`) alongside cohort mean & Top 10% CO thresholds.
- **Strictly Opt-In & Zero PII:** Off by default — nothing is ever sent unless you opt in. Zero usernames, hostnames, Windows serials, local file paths, or client IP addresses are collected or stored (`chipHash` is a non-reversible local SHA-256 digest used solely to deduplicate upgraded profiles like `Express -> Standard`).
- **100% Transparent:** Preview every exact JSON field locally via **`Preview Exact Anonymous JSON`** in the Web UI or `pwsh .\scripts\Submit-Telemetry.ps1 -Preview` before opting in, and inspect the full server code in [`cloud/undervolty-telemetry/src/index.mjs`](cloud/undervolty-telemetry/src/index.mjs).

---

## ⚙️ How the 8-Phase Pipeline Works

All thresholds, PBO sweeps, and stress durations are configurable in [`config/config.json`](config/config.json):

| Phase | Goal | Key Engineering Techniques |
|---|---|---|
| **Phase 0: RAM Gate & Baseline** | Prove stock (`CO = 0`) RAM/IMC stability & record ground truth | Runs stock `y-cruncher VT3` + `Prime95 Blend` RAM/IMC gate first (aborts immediately with `ABORTED_BASELINE_UNSTABLE` if DDR5/EXPO is unstable); records fast built-in `SmuCtl bench --all-cores`, per-core microbench, y-cruncher, and optional Cinebench 2024 |
| **Phase 1: PBO Envelope** | Find optimal PPT / TDC / EDC & FMax | Sweeps Eco (`88W`) through Uncapped limits (dynamically adding `High_200W` / `Uncapped_230W` on Dual-CCD or `>140W` TDP CPUs) & FMax steps (auto-skipping FMax writes on fused Zen 4 7000X3D); picks peak throughput within your thermal ceiling |
| **Phase 2: Isolated Binary Search** | Bracket each core's rough crash frontier safely | **Isolated testing** (`targetCore = CO`, all other cores `= 0`), bounded downward steps (`<= 10`), rapid multi-vector battery (`y-cruncher Kizuna` + `Prime95 SSE Huge` + `SmuCtl pulse`) |
| **Phase 3: Clock-Stretch Map** | Eliminate silent **clock stretching** | Sweeps `0 → roughLimit` per core, sampling deterministic throughput + MSR `APERF/MPERF` effective-to-reported ratio; caps each core at its true performance knee |
| **Phase 4: Deep Isolated Gauntlet** | Refine each core to 1-unit precision | 5-stage isolated gauntlet per core: `y-cruncher Kagari` (AVX2), `Kizuna` (AVX-512), `Prime95 SSE Huge` (peak FMax), `Prime95 AVX2 Small` (max current), & `SmuCtl pulse` (C6 idle-wake transients) — accelerated by **Killer-First ordering** & **Fast-Fail pre-screens** |
| **Phase 5: Combined All-Core** | Catch shared-rail vDroop & cross-core coupling | Applies **all cores simultaneously**; runs all-core y-cruncher & Prime95 Blend, partial-load sweeps, and per-core rotation with all COs active; blames the exact physical core via hardware `CPUID` x2APIC WHEA attribution |
| **Phase 6: Idle & Thermal Soak** | Catch sneaky idle & hot/cold transient crashes | Applies profile safety buffer (`+2` for Express/Standard, `+1` for Overnight/FullWeek) and alternates C-state idle bursts, rotating peak-boost SSE, and thermal cycles |
| **Phase 7: Final Verification & Report** | Prove real gains & generate outputs | Re-runs baseline benchmarks; outputs `reports/FINAL_REPORT.md` (with vendor BIOS guide), offline `reports/dashboard.html`, `reports/Apply-FinalOverclock.ps1`, and `reports/CoreCycler-Export.ini`; disables discovery resume task |

---

## 🛡️ Safety Architecture

- **Volatile SMU-Only Discovery:** Curve Optimizer offsets are written strictly to volatile SMU registers while BIOS stays at `CO = 0`. Any hard crash reboots cleanly back to stock voltage.
- **Zero-AutoLogon `SYSTEM` Boot Recovery + Automatic Finish-Line Results (`-ResumeOnly` Safe) + QuickEdit Freeze Immunity:** `Undervolty-Resume` triggers at boot (`AtStartup` +15s with `AtLogOn` fallback & `StartWhenAvailable`, protected by a global `Global\UndervoltyOrchestrator` mutex) as `NT AUTHORITY\SYSTEM` with **`-ResumeOnly`**. Console QuickEdit click-to-select is disabled automatically via Win32 `SetConsoleMode` so clicking inside the run window can never freeze a stress test. Your PC stays locked behind your normal Windows Hello PIN / Microsoft Account with **zero plaintext passwords and zero AutoLogon popups**, and the moment a run finishes (or the first time you log back into Windows after an unattended run), `Undervolty-UI` automatically opens your interactive Results & Next-Steps Dashboard in your browser! *(Note: If your OS drive uses BitLocker with a **pre-boot PIN**, suspend BitLocker during unattended tuning so crash reboots can reach Windows without manual PIN entry. Legacy `Configure-AutoLogon.ps1` remains available only if you explicitly want an interactive console on boot.)*
- **Graceful Cross-Elevation Pause/Stop:** Clicking **Stop Active Run** in the Web Control Center (`POST /api/stop`, works both locally and from your phone on LAN) writes `state\stop.requested`, which the elevated/`SYSTEM` orchestrator and watchdog poll continuously — killing child stress processes, resetting SMU CO to `0`, saving `status = PAUSED`, disabling `Undervolty-Resume`, and exiting cleanly.
- **Hardened Local + Private-LAN Web UI:** `Start-WebDashboard.ps1` binds on port `8484` behind a `Private / LocalSubnet`-scoped Windows Firewall rule (gracefully falling back to `127.0.0.1` when non-elevated before first setup), enforcing anti-DNS-rebinding `Host` checks (loopback + RFC1918 private IPs only — arbitrary domains get `HTTP 403`), strictly **local-PC-only `POST /api/launch`** (`403` from remote LAN devices), CSRF checks, `X-Frame-Options: DENY`, and strict `Content-Security-Policy` headers.
- **Anti-Bootloop & Ceiling Guards:** `state\state.json` flushes atomically (`Flush($true)` + retry-hardened atomic replace) before every stress step. Repeated failures clamp safely upward toward `0`, and any instability at `coMax` (`+5`) aborts cleanly (`ABORTED_BASELINE_UNSTABLE`) instead of looping forever.
- **X3D & Dual-CCD Thermal Watchdog:** Enforces `87°C` (7000X3D), `90°C` (9000X3D), or `92°C` (non-X3D) across `max(Tctl, CCD0, CCD1)` every 5 seconds alongside zero-tolerance WHEA Event ID `18/19/20/46/47` monitoring. Generated `Apply-FinalOverclock.ps1` scripts also enforce `--tctl` matching your verified thermal cap.
- **AM5 S3 Sleep Protection:** Many AM5 motherboards can lock up on S3 Sleep/Resume (e.g., Q-Code `00` requiring Clear CMOS) even at stock `CO = 0`. Both discovery and `Restore-SystemSettings.ps1` keep Windows AC Sleep set to `Never` (`standby-timeout-ac 0`) by default — use Monitor Turn-Off instead.
- **A620 / OEM Boot-Profile 3-Minute Sentinel:** `Install-BootOverclock.ps1` writes an armed timestamp sentinel (`state\boot_apply_guard.json`) before applying your final CO on boot and disarms it after 3 minutes of healthy uptime — if a crash ever occurs within 3 minutes of boot, the next startup skips applying CO automatically.

---

## 📁 Repository Layout

```text
Undervolty/
├── Undervolty.bat                    # Zero-install launcher: auto-builds (<1s via built-in csc.exe) & opens Undervolty.exe
├── Run-Undervolty.bat                # Interactive CLI menu launcher (Native App, Profiles, Web UI, Doctor, Boot Profile)
├── .github/workflows/release.yml     # Automated Windows x64 Release CI (SmuCtl-win-x64.zip + Undervolty-win-x64.zip)
├── config/config.json                # Safety guardrails, PBO candidates, profiles & opt-in telemetry endpoint
├── cloud/undervolty-telemetry/       # Open-source Cloudflare Workers + D1 anonymous analytics & Silicon Lottery API
├── docs/
│   ├── BIOS_PREFLIGHT_CHECKLIST.md   # Universal AM5 BIOS checklist (ASUS, MSI, Gigabyte, ASRock, X3D & DDR5 tips)
│   └── assets/                       # High-DPI UI, tray app, report, and CLI screenshots
├── src/
│   ├── UndervoltyApp/                # Zero-install .NET Framework 4.8 (net48, C# 5) Native Desktop & System Tray App
│   │   ├── UndervoltyApp.csproj      #   - Builds with built-in csc.exe (<1s, 0 downloads) OR dotnet build
│   │   ├── app.manifest              #   - asInvoker (zero-UAC Task Manager Startup) + PerMonitorV2 DPI
│   │   ├── MainForm.cs               #   - Dark Control Center (Active Curve & Safety Dial, Tune & Deepen, BIOS/QR/History)
│   │   ├── TrayManager.cs            #   - Live-colored bolt tray icon, dark menu, single-instance IPC, 0% idle CPU
│   │   ├── CrashRecoveryDialog.cs    #   - Post-crash recovery modal (+2 all cores / +2 blamed core / re-apply / stock 0)
│   │   ├── QrMatrix.cs               #   - Pure C# ISO 18004 Byte-Mode ECC-L V1-V6 QR encoder + GDI+ renderer
│   │   └── StateService.cs           #   - Shared-read JSON/state loader, WMI CPU-swap guard & StartupApproved\Run check
│   └── SmuCtl/                       # Native .NET 10 C# CLI wrapping ZenStates-Core + PawnIO
│       ├── SmuCtl.csproj             #   - Zen 4 & Zen 5 AM5 SMU bridge (6C–16C, single/dual-CCD, SMT On/Off)
│       └── Program.cs                #   - CO read/write, x2APIC IDs, CCD0/CCD1 temps, APERF/MPERF, pulse & bench
├── scripts/
│   ├── Build-UndervoltyApp.ps1       # Fast (<1s) csc.exe or -UseDotnet builder for bin\Undervolty\Undervolty.exe + .ico
│   ├── Setup-Environment.ps1         # Auto-bootstrapped setup (PawnIO, auto-7zr, SmuCtl, LAN firewall, SYSTEM tasks)
│   ├── Test-SystemDoctor.ps1         # AM5 Pre-Flight System Doctor (interactive CLI & -Json API mode)
│   ├── Start-WebDashboard.ps1        # Local + Private-LAN (port 8484) Live Web Control Center SPA + JSON API
│   ├── Open-DashboardOnLogon.ps1     # Interactive logon notifier (auto-opens dashboard after Session 0 crash reboots)
│   ├── Show-MenuBanner.ps1           # Live run status, upgrade eligibility & LAN IP banner helper for Run-Undervolty.bat
│   ├── Submit-Telemetry.ps1          # Opt-in anonymous analytics CLI (JSON preview, consent toggle, Silicon Lottery rank)
│   ├── Start-OverclockFinder.ps1     # Crash-resilient 8-phase orchestrator (Auto-Setup, Progressive Deepening, Killer-First)
│   ├── Show-Status.ps1               # Live CLI status table + CCD/ETA summary + refreshes offline HTML dashboard
│   ├── Install-BootOverclock.ps1     # Silent SYSTEM boot-profile applier with 3-min anti-bootloop guard (A620/OEM)
│   ├── Configure-AutoLogon.ps1       # Optional legacy AutoLogon helper (not required in v2; clears stale LSA secrets)
│   ├── Restore-SystemSettings.ps1    # One-command cleanup (resume task, optional boot profile, power & WU restore)
│   └── lib/
│       ├── Config.ps1                # Config loader, LAN IP/cross-elevation heartbeat, atomic JSON, JSONL/CSV logs
│       ├── QrCode.ps1                # Zero-dependency ISO 18004 QR code encoder + ANSI half-block terminal renderer
│       ├── SmuBridge.ps1             # SmuCtl CLI bridge + X3D/Dual-CCD/multi-vendor hardware simulator (-Simulate)
│       ├── Watchdog.ps1              # 5s WHEA x2APIC forensics, multi-CCD thermal watchdog, X3D cap enforcement
│       ├── StressRunners.ps1         # y-cruncher (VT3/Kagari/Kizuna), Prime95, Pulse, All-Core & 1T Bench, Cinebench
│       ├── ReportGenerator.ps1       # Multi-vendor BIOS guide, Silicon Lottery card, FINAL_REPORT.md, dashboard.html
│       └── Telemetry.ps1             # Strict opt-in anonymous telemetry builder, PII guard & Silicon Lottery client
└── tests/
    └── Invoke-TestSuite.ps1          # Automated verification suite (no Admin required)
```

---

## 🧪 Automated Verification Suite (No Admin Required)

Verify the entire codebase safely in isolated temp directories (zero hardware writes, zero repo pollution):

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-TestSuite.ps1
```

Covers **181 automated assertions**: PowerShell AST syntax across all scripts, pure-ASCII `.bat` encoding, zero personal path/email leaks (including `cloud/`), `-ResumeOnly` boot-start guard, Windows Console QuickEdit freeze guard (`Disable-ConsoleQuickEdit`), hardware-tailored AM5 RAM/BIOS pre-flight advisory (4-DIMM / Dual-Rank EXPO II / Single-Rank JEDEC / 7000X3D), offline 6C–16C Phone BIOS Cheat-Sheet SVG QR generation, `Express` (<=40m) & `Standard` (<=160m) nominal timing validation, Progressive Profile Deepening (`Express -> Standard` skips Phases 0–3, preserves baseline & records lineage), strictly opt-in anonymous telemetry PII audit & Silicon Lottery Percentile card rendering, profile-switch auto-archiving & legacy `coMin` clamping, cross-elevation active-run heartbeat, ISO 18004 terminal QR code encoding, active-profile highlight in Web Control Center, desktop logon status & finish-line auto-open notifier (`Open-DashboardOnLogon.ps1`), Phase 0 `VT3`-first RAM gate (`<=10s` per test on Express), `SmuCtl.exe` CLI (`bench --all-cores`, `bench --core`, `pulse`, `--threads-per-core 1` SMT-off pinning, exit 4 `INVALID_CORE`), simulated `Express` & `Quick` 8-phase E2E runs, `USER_STOP -> PAUSED -> resume` roundtrip, two-process crash-reboot recovery, Killer-First Phase 4 stage ordering & Overnight Fast-Fail pre-screen, Dual-CCD x2APIC WHEA core attribution & high-TDP PBO scaling, X3D `87°C` auto clamping, non-zero BIOS CO & `-StartFromCurrentCo` Refine mode, Multi-Vendor BIOS guide generation (`ASUS`, `MSI`, `Gigabyte`, `ASRock`), `</script>` XSS JSON escaping & `--tctl` boot scripts, `Invoke-BootProfileSafe.ps1` StrictMode + anti-bootloop guard (`ARMED -> TRIPPED`), Phase 0 RAM gate & `coMax (+5)` ceiling guards, `Test-SystemDoctor.ps1 -Json`, and `Start-WebDashboard.ps1 -SelfTest` (CSP/XFO, RFC1918 LAN Host 200 vs DNS-rebinding domain Host 403, cross-origin CSRF 403 on launch/consent/submit/boot-profile, `GET /api/telemetry/preview`, `POST /api/boot-profile` allowlist, and `POST /api/stop` sentinel).

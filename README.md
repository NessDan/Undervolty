<div align="center">

# ⚡ Undervolty

### Stop guessing all-core `-20`. Automated Per-Core Curve Optimizer & PBO2 Discovery for AMD AM5.

**Ryzen 7000 • 7000X3D • 8000G/F • 9000 • 9000X3D** *(6C–16C, Single- & Dual-CCD, SMT On/Off)*<br/>
**ASUS • MSI • Gigabyte • ASRock • A620 / Locked OEM Boards**

<p>
  <img src="https://img.shields.io/badge/Platform-AMD%20AM5%20Zen%204%20%26%20Zen%205-ED1C24?style=for-the-badge&logo=amd&logoColor=white" alt="AMD AM5 Zen 4 & Zen 5" />
  <img src="https://img.shields.io/badge/3D%20V--Cache-7000X3D%20%26%209000X3D%20Safe-F59E0B?style=for-the-badge" alt="X3D Safe" />
  <img src="https://img.shields.io/badge/Express%20Tune-~30%20Minutes-10B981?style=for-the-badge" alt="30-Minute Express Mode" />
  <img src="https://img.shields.io/badge/OS-Windows%2010%20%2F%2011-0078D6?style=for-the-badge&logo=windows&logoColor=white" alt="Windows 10/11" />
  <img src="https://img.shields.io/badge/Tests-137%20Passing-38BDF8?style=for-the-badge" alt="137 Tests Passing" />
</p>

<p>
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

<sub><em>Live Web Control Center (<code>http://127.0.0.1:8484</code>) — Dual-CCD <code>V-Cache</code> vs <code>Freq</code> tracking, live Tctl &amp; effective/reported clock sparklines, per-core BIOS table, 100/100 Pre-Flight Doctor, and zero-AutoLogon <code>SYSTEM</code> recovery.</em></sub>

</div>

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

> **Why Undervolty is dramatically faster:** Built-in deterministic multi-core & per-core microbenchmarks (`SmuCtl bench --all-cores`) eliminate mandatory Cinebench overhead, **Killer-First Stage Ordering** re-tests whichever workload caused a core's failure *first* after backing off, and **Fast-Fail Screening Slices** catch weak candidates in 45 seconds before committing to 30–45 minute stages.
>
> *(Pass `-IncludeCinebench` to include Cinebench 2024 on any profile, or `-StartFromCurrentCo` to refine an existing BIOS/SMU tune instead of starting at `CO = 0`. Legacy `Quick` profile is also retained.)*

---

## 🚀 Quick Start

<div align="center">
  <img src="docs/assets/cli-launcher-and-doctor.png" alt="Run-Undervolty.bat interactive launcher and AM5 Pre-Flight System Doctor CLI" width="100%" />
  <sub><em>Interactive <code>Run-Undervolty.bat</code> launcher (left) &amp; 11-point <code>AM5 Pre-Flight System Doctor</code> (right) — checks PawnIO, conflicting OC apps, S3 Sleep, DDR5 IMC, BitLocker PINs, SYSTEM boot recovery, X3D caps, and BIOS CO state.</em></sub>
</div>

### Requirements
- **CPU:** Any AMD AM5 Ryzen 7000 / 7000X3D / 8000G / 8000F / 9000 / 9000X3D processor (6–16 cores, SMT On or Off)
- **Motherboard:** Any AM5 chipset (X870E, X870, X670E, X670, B850, B840, B650E, B650, A620)
- **OS & Runtime:** Windows 10/11 64-bit, **PowerShell 7 (`pwsh`)**, and Administrator privileges for live SMU access
  - Signed **PawnIO** driver installs automatically during Setup
  - **`.NET 10 SDK` + `git`** are used automatically by Setup to build `bin\SmuCtl\SmuCtl.exe` from a source clone (`winget install --id Microsoft.DotNet.SDK.10 -e`), or skipped automatically when a prebuilt `bin\SmuCtl\SmuCtl.exe` is already present
  - Missing 7-Zip is handled automatically via standalone `7zr.exe`

### 1. BIOS Pre-Flight *(5 Minutes)*
Follow [`docs/BIOS_PREFLIGHT_CHECKLIST.md`](docs/BIOS_PREFLIGHT_CHECKLIST.md) for **ASUS, MSI, Gigabyte, or ASRock**:
- Enable your daily **EXPO / XMP** profile *before* CPU Curve Optimizer tuning.
- Set **PBO Limits** to `Motherboard` / `Advanced` and optional **Boost Clock Override** (`+200 MHz` on non-X3D or supported 9000X3D; `Auto` on 7000X3D).
- Keep **BIOS Curve Optimizer = `Disabled` / `0`** for fresh discovery so any hard crash boots straight back to stock voltage.
- Keep **Global C-state Control = `Enabled`** so idle-transient crashes are caught during testing.

### 2. One-Time Setup & Pre-Flight Doctor
Clone the repo, double-click **`Run-Undervolty.bat`** → Option **`1`**, or run:
```powershell
pwsh -File .\scripts\Setup-Environment.ps1 -AutoElevate
```
Setup automatically installs **PawnIO**, builds (or reuses prebuilt) `bin\SmuCtl\SmuCtl.exe`, downloads/stages `y-cruncher` and `Prime95`, creates a Windows System Restore Point, configures BSOD auto-reboot + AC Sleep protection, registers the zero-AutoLogon **`NT AUTHORITY\SYSTEM` `AtStartup` `-ResumeOnly`** recovery task (`Undervolty-Resume`), runs `SmuCtl.exe selftest --safe-write`, and executes the **AM5 Pre-Flight System Doctor**.

Run the System Doctor standalone anytime:
```powershell
pwsh -File .\scripts\Test-SystemDoctor.ps1
pwsh -File .\scripts\Test-SystemDoctor.ps1 -Json
```

### 3. Launch via the Live Web Control Center or CLI
**Option A — Live Web Control Center *(Recommended)*:**  
Double-click **`Run-Undervolty.bat`** → Option **`2`**, or run:
```powershell
pwsh -File .\scripts\Start-WebDashboard.ps1
```
Opens **`http://127.0.0.1:8484`** so you can review System Doctor checks, select a profile (`Express`, `Standard`, `Overnight`, `FullWeek`), toggle `-StartFromCurrentCo` or `-IncludeCinebench`, watch live sparklines, ETA, and per-core CO convergence in real time, and click **Stop Active Run** anytime to cleanly pause with `CO = 0` reset.

**Option B — Direct Elevated PowerShell 7 CLI:**
```powershell
# Recommended daily-driver run (~2–2.5 hours)
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -SkipBootGrace

# Fast ~30-minute Express run
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Express -Fresh -SkipBootGrace

# Refine an existing BIOS/SMU Curve Optimizer tune instead of starting at CO = 0
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -StartFromCurrentCo -SkipBootGrace

# Live CLI status table + refresh offline HTML dashboard
pwsh -File .\scripts\Show-Status.ps1 -OpenDashboard
```

### 4. Apply Your Verified Tune & Clean Up
When finished, open **`reports\FINAL_REPORT.md`** or **`reports\dashboard.html`**:
- **Standard AM5 Boards (ASUS / MSI / Gigabyte / ASRock):** Enter each core's verified Sign & Magnitude permanently in BIOS using your board's exact path printed in `FINAL_REPORT.md`.
- **A620 / Locked OEM Boards (No BIOS CO Menu):** Install the silent boot-time applier with 3-minute anti-bootloop protection (`Run-Undervolty.bat` → Option **`8`**):
  ```powershell
  pwsh -File .\scripts\Install-BootOverclock.ps1 -Install
  ```
- **One-Command Cleanup:** Remove the discovery resume task, unpause Windows Update, and restore power settings (`Run-Undervolty.bat` → Option **`9`**):
  ```powershell
  pwsh -File .\scripts\Restore-SystemSettings.ps1
  ```
  *(Pass `-KeepSmuProfile` if you installed `Undervolty-ApplyBootProfile` for an A620/OEM board and want to keep it active.)*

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
- **Zero-AutoLogon `SYSTEM` Boot Recovery (`-ResumeOnly` Safe):** `Undervolty-Resume` triggers at boot (`AtStartup`, 20s delay) as `NT AUTHORITY\SYSTEM` with **`-ResumeOnly`**. Your PC stays locked behind your normal Windows Hello PIN / Microsoft Account with **zero plaintext passwords and zero AutoLogon login error popups**. If no run is actively `RUNNING` (after Setup, `PAUSED`, or `COMPLETED`), `-ResumeOnly` exits `0` immediately without ever starting an unrequested run. *(Note: If your OS drive uses BitLocker with a **pre-boot PIN**, suspend BitLocker during unattended tuning so crash reboots can reach Windows without manual PIN entry. Legacy `Configure-AutoLogon.ps1` remains available only if you explicitly want an interactive console on boot.)*
- **Graceful Cross-Elevation Pause/Stop:** Clicking **Stop Active Run** in the Web Control Center (`POST /api/stop`) writes `state\stop.requested`, which the elevated/`SYSTEM` orchestrator and watchdog poll continuously — killing child stress processes, resetting SMU CO to `0`, saving `status = PAUSED`, disabling `Undervolty-Resume`, and exiting cleanly.
- **Loopback-Hardened Web UI:** `Start-WebDashboard.ps1` binds strictly to `127.0.0.1` and enforces anti-DNS-rebinding `Host` validation (`403`), cross-origin CSRF protection (`403`), `X-Frame-Options: DENY`, and strict `Content-Security-Policy` headers.
- **Anti-Bootloop & Ceiling Guards:** `state\state.json` flushes atomically (`Flush($true)` + retry-hardened atomic replace) before every stress step. Repeated failures clamp safely upward toward `0`, and any instability at `coMax` (`+5`) aborts cleanly (`ABORTED_BASELINE_UNSTABLE`) instead of looping forever.
- **X3D & Dual-CCD Thermal Watchdog:** Enforces `87°C` (7000X3D), `90°C` (9000X3D), or `92°C` (non-X3D) across `max(Tctl, CCD0, CCD1)` every 5 seconds alongside zero-tolerance WHEA Event ID `18/19/20/46/47` monitoring. Generated `Apply-FinalOverclock.ps1` scripts also enforce `--tctl` matching your verified thermal cap.
- **AM5 S3 Sleep Protection:** Many AM5 motherboards can lock up on S3 Sleep/Resume (e.g., Q-Code `00` requiring Clear CMOS) even at stock `CO = 0`. Both discovery and `Restore-SystemSettings.ps1` keep Windows AC Sleep set to `Never` (`standby-timeout-ac 0`) by default — use Monitor Turn-Off instead.
- **A620 / OEM Boot-Profile 3-Minute Sentinel:** `Install-BootOverclock.ps1` writes an armed timestamp sentinel (`state\boot_apply_guard.json`) before applying your final CO on boot and disarms it after 3 minutes of healthy uptime — if a crash ever occurs within 3 minutes of boot, the next startup skips applying CO automatically.

---

## 📁 Repository Layout

```text
Undervolty/
├── Run-Undervolty.bat                # Interactive menu launcher (Setup, Web UI, Profiles, Doctor, Boot Profile)
├── config/config.json                # Safety guardrails, PBO candidates, Express/Standard/Overnight/FullWeek profiles
├── docs/
│   ├── BIOS_PREFLIGHT_CHECKLIST.md   # Universal AM5 BIOS checklist (ASUS, MSI, Gigabyte, ASRock, X3D & DDR5 tips)
│   └── assets/                       # High-DPI UI, report, and CLI screenshots
├── src/SmuCtl/                       # Native .NET 10 C# CLI wrapping ZenStates-Core + PawnIO
│   ├── SmuCtl.csproj                 #   - Zen 4 & Zen 5 AM5 SMU bridge (6C–16C, single/dual-CCD, SMT On/Off)
│   └── Program.cs                    #   - CO read/write, x2APIC IDs, CCD0/CCD1 temps, APERF/MPERF, pulse & bench
├── scripts/
│   ├── Setup-Environment.ps1         # Elevated setup (PawnIO, auto-7zr, SmuCtl, SYSTEM startup task, Doctor)
│   ├── Test-SystemDoctor.ps1         # AM5 Pre-Flight System Doctor (interactive CLI & -Json API mode)
│   ├── Start-WebDashboard.ps1        # Loopback-only (127.0.0.1:8484) Live Web Control Center SPA + JSON API
│   ├── Start-OverclockFinder.ps1     # Crash-resilient 8-phase state machine orchestrator (Killer-First + Refine)
│   ├── Show-Status.ps1               # Live CLI status table + CCD/ETA summary + refreshes offline HTML dashboard
│   ├── Install-BootOverclock.ps1     # Silent SYSTEM boot-profile applier with 3-min anti-bootloop guard (A620/OEM)
│   ├── Configure-AutoLogon.ps1       # Optional legacy AutoLogon helper (not required in v2; clears stale LSA secrets)
│   ├── Restore-SystemSettings.ps1    # One-command cleanup (resume task, optional boot profile, power & WU restore)
│   └── lib/
│       ├── Config.ps1                # Config loader, dynamic CoreCycler fallback, atomic JSON writer, JSONL/CSV logs
│       ├── SmuBridge.ps1             # SmuCtl CLI bridge + X3D/Dual-CCD/multi-vendor hardware simulator (-Simulate)
│       ├── Watchdog.ps1              # 5s WHEA x2APIC forensics, multi-CCD thermal watchdog, X3D cap enforcement
│       ├── StressRunners.ps1         # y-cruncher (VT3/Kagari/Kizuna), Prime95, Pulse, All-Core & 1T Bench, Cinebench
│       └── ReportGenerator.ps1       # Multi-vendor BIOS guide, FINAL_REPORT.md, offline dashboard.html, exports
└── tests/
    └── Invoke-TestSuite.ps1          # 137-assertion automated verification suite (no Admin required)
```

---

## 🧪 Automated Verification Suite (No Admin Required)

Verify the entire codebase safely in isolated temp directories (zero hardware writes, zero repo pollution):

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-TestSuite.ps1
```

Covers **137 automated assertions**: PowerShell AST syntax across all scripts, pure-ASCII `.bat` encoding, zero personal path leaks, `-ResumeOnly` boot-start guard, `Express` (<=40m) & `Standard` (<=160m) nominal timing validation, Phase 0 `VT3`-first RAM gate (`<=10s` per test on Express), `SmuCtl.exe` CLI (`bench --all-cores`, `bench --core`, `pulse`, `--threads-per-core 1` SMT-off pinning, exit 4 `INVALID_CORE`), simulated `Express` & `Quick` 8-phase E2E runs, `USER_STOP -> PAUSED -> resume` roundtrip, two-process crash-reboot recovery, Killer-First Phase 4 stage ordering & Overnight Fast-Fail pre-screen, Dual-CCD x2APIC WHEA core attribution & high-TDP PBO scaling, X3D `87°C` auto clamping, non-zero BIOS CO & `-StartFromCurrentCo` Refine mode, Multi-Vendor BIOS guide generation (`ASUS`, `MSI`, `Gigabyte`, `ASRock`), `</script>` XSS JSON escaping & `--tctl` boot scripts, `Invoke-BootProfileSafe.ps1` StrictMode + anti-bootloop guard (`ARMED -> TRIPPED`), Phase 0 RAM gate & `coMax (+5)` ceiling guards, `Test-SystemDoctor.ps1 -Json`, and `Start-WebDashboard.ps1 -SelfTest` (DNS-rebinding `Host` 403, CSRF 403, CSP/XFO headers, and `POST /api/stop` sentinel).

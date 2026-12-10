# undervolt-finder

An automated, crash-resilient **Per-Core AMD AM5 Curve Optimizer & PBO2 Tuner** for Windows — supporting **Ryzen 7000, 7000X3D, 8000G/F, 9000, and 9000X3D** processors (6 to 16 cores, single- and dual-CCD, SMT On or Off) across **ASUS, MSI, Gigabyte, ASRock, and A620/OEM** motherboards.

Unlike naive undervolt tools that drop all-core offsets until the first crash, `undervolt-finder` combines **isolated single-core fault attribution**, **live MSR `APERF/MPERF` clock-stretching detection**, **multi-workload AVX2 + AVX-512 + SSE + C-state idle-transient stress testing**, **hardware x2APIC WHEA forensics**, **X3D thermal protection**, and **zero-AutoLogon `SYSTEM` boot recovery** — with profiles ranging from a **~30-minute Express tune** to a **Full-Week soak**.

---

## Key Highlights (v2)

- **Universal AM5 Support:** Works across Zen 4 (`Raphael` 7000 / 7000X3D, `Phoenix` / `HawkPoint` 8000G/F) and Zen 5 (`GraniteRidge` 9000 / 9000X3D, `StrixPoint`), 6C/8C/12C/16C CPUs, with **SMT Enabled or Disabled** (`GetLogicalProcessorInformationEx` thread mapping — no hardcoded `core * 2` assumptions).
- **Zero-AutoLogon `SYSTEM` Boot Recovery (`-ResumeOnly` Safe):** Unattended crash-reboot recovery runs via an `AtStartup` Windows Scheduled Task under `NT AUTHORITY\SYSTEM` with **`-ResumeOnly`**. Your PC stays locked behind your normal Windows Hello PIN / Microsoft Account with **zero password prompts or AutoLogon login error dialogs** — and rebooting after Setup, completion, or while paused exits immediately without ever auto-starting an unrequested run.
- **True ~30-Minute Express Mode & Smart Algorithmic Speedups:**
  - Built-in deterministic multi-core & per-core benchmark (`SmuCtl bench --all-cores`) replaces mandatory multi-hour Cinebench runs.
  - **Killer-First Phase 4 Stage Ordering:** When a core fails a workload and backs off, the next CO attempt runs that failing workload *first* instead of wasting time re-running already-passing stages.
  - **Fast-Fail Screening Slices:** Long profiles (`Overnight`/`FullWeek`) run a 45-second `Prime95 SSE Huge` + `y-cruncher Kizuna` pre-screen on new candidates before committing to 30–45 minute stages.
- **Live Web Control Center (`http://127.0.0.1:8484`):** Built-in zero-dependency local web dashboard with live phase progress & ETA, per-core CO/CCD tables, temperature & clock sparklines, live event feed, Pre-Flight Doctor results, one-click profile launching, and **graceful cross-elevation Stop** (writes `state\stop.requested` so non-elevated UI cleanly pauses elevated/`SYSTEM` runs with `CO = 0` reset). Hardened with loopback-only binding, DNS-rebinding `Host` validation, CSRF checks, `X-Frame-Options: DENY`, and `Content-Security-Policy` headers.
- **AM5 Pre-Flight System Doctor:** Checks PawnIO, conflicting OC utilities (`Ryzen Master`, `AI Suite 3`, `MSI Center`, `Gigabyte Control Center`, `CoreCycler`, `Hydra`, etc.), S3 Sleep timeout, DDR5 Dual-Rank advisories, BitLocker pre-boot PINs, X3D thermal caps, and non-zero BIOS CO before you start.
- **X3D & Dual-CCD Hardware Safety:** Automatically clamps thermal limits to **`87°C` on Zen 4 7000X3D** (TjMax 89°C), **`90°C` on Zen 5 9000X3D** (TjMax 95°C), and **`92°C` on non-X3D AM5** — watching `max(Tctl, CCD0, CCD1)` alongside exact hardware x2APIC ID mapping (`CPUID` leaf `0x0B`/`0x1F`) so dual-CCD WHEA errors always blame the exact physical core.
- **Multi-Vendor BIOS Guides & A620/OEM Boot Auto-Apply:** Generates tailored BIOS entry instructions for **ASUS, MSI, Gigabyte, and ASRock**, plus an optional `Install-BootOverclock.ps1` silent `SYSTEM` boot-profile applier with a **3-minute anti-bootloop guard** for A620 / locked OEM boards without BIOS Curve Optimizer menus.

---

## Supported Hardware & Requirements

| Requirement | Details |
|---|---|
| **CPU** | AMD AM5 Ryzen 7000 / 7000X3D, 8000G / 8000F, 9000 / 9000X3D (6–16 cores, single- or dual-CCD, SMT On/Off) |
| **Motherboard** | Any AM5 chipset (X870E, X870, X670E, X670, B850, B840, B650E, B650, A620) from ASUS, MSI, Gigabyte, ASRock, or OEM |
| **Operating System** | Windows 10 / Windows 11 (64-bit) |
| **Runtime** | PowerShell 7 (`pwsh`) and Administrator privileges for live SMU reads/writes (signed **PawnIO** driver installed automatically; prebuilt `bin\SmuCtl\SmuCtl.exe` runs out of the box — **`.NET 10 SDK` is ONLY needed if rebuilding `SmuCtl` from source** via `-ForceRebuild`; missing 7-Zip is auto-fetched via standalone `7zr.exe`) |
| **Optional** | Cinebench 2024 (skipped cleanly unless running `FullWeek` or passing `-IncludeCinebench`) |

---

## Speed Profiles

Pick the profile that matches your schedule and stability target *(durations below are for **6C–8C** CPUs; per-core Phases 2–4 scale roughly linearly with core count on **12C–16C Dual-CCD** processors)*:

| Profile | Est. Duration (6C–8C) | 12C–16C Scaling | Safety Buffer | Cinebench | Best For |
|---|---:|---:|---:|---|---|
| **`Express`** | ~25–35 min | ~50–70 min | `+2` CO | Off (fast built-in bench) | Quick first tune, sanity check, or testing new hardware |
| **`Standard`** *(Recommended)* | ~1.8–2.5 hrs | ~3.5–5 hrs | `+2` CO | Off (optional `-IncludeCinebench`) | Daily-driver sweet spot with strong per-core validation |
| **`Overnight`** | ~8–10 hrs | ~14–18 hrs | `+1` CO | Off (optional `-IncludeCinebench`) | Enthusiast tune while you sleep |
| **`FullWeek`** | ~5–6 days | ~6–8 days | `+1` CO | On (if installed) | Maximum-performance multi-day thermal & idle-transient soak |

*(A legacy `Quick` profile is also retained for script compatibility. You can override Cinebench on any profile with `-IncludeCinebench`, or refine an existing BIOS/SMU tune without resetting to 0 using `-StartFromCurrentCo`.)*

---

## Quick Start

### 1. BIOS Pre-Flight (5 Minutes)
Follow [`docs/BIOS_PREFLIGHT_CHECKLIST.md`](docs/BIOS_PREFLIGHT_CHECKLIST.md) for your motherboard vendor (**ASUS, MSI, Gigabyte, or ASRock**):
- Enable your daily **EXPO / XMP** memory profile *before* tuning CPU Curve Optimizer.
- Configure **PBO Limits** (`Motherboard` / `Advanced`) and optional **Boost Clock Override** (`+200 MHz` on non-X3D or supported 9000X3D; `Auto` on 7000X3D).
- Keep **BIOS Curve Optimizer at `Disabled` / `0`** during fresh discovery so any hard crash boots straight back to stock voltage.
- Keep **Global C-state Control = `Enabled`** so idle-transient crashes are caught during testing.

### 2. One-Time Setup & Pre-Flight Doctor
Double-click **`Run-UndervoltFinder.bat`** → Option **`1`**, or run in an elevated PowerShell 7 terminal:
```powershell
pwsh -File .\scripts\Setup-Environment.ps1 -AutoElevate
```
Setup automatically installs the signed **PawnIO** driver, reuses the prebuilt `bin\SmuCtl\SmuCtl.exe` (only invoking `.NET 10 SDK` when building from source or passing `-ForceRebuild`), fetches/stages `y-cruncher` and `Prime95` (auto-downloading standalone `7zr.exe` if 7-Zip is not installed), creates a Windows System Restore Point, configures unattended BSOD reboot + AC Sleep protection, registers the lock-screen **`SYSTEM` `AtStartup` `-ResumeOnly`** crash-recovery task (`UndervoltFinder-Resume`), verifies SMU communication with `SmuCtl.exe selftest --safe-write`, and runs the **AM5 Pre-Flight System Doctor**.

You can also run the System Doctor standalone anytime (no Admin required for read-only checks; run elevated for full live SMU & BIOS CO diagnostics):
```powershell
pwsh -File .\scripts\Test-SystemDoctor.ps1
pwsh -File .\scripts\Test-SystemDoctor.ps1 -Json
```

### 3. Launch via the Web Control Center or CLI
**Option A — Live Web Control Center (Recommended):**
Double-click **`Run-UndervoltFinder.bat`** → Option **`2`**, or run:
```powershell
pwsh -File .\scripts\Start-WebDashboard.ps1
```
Opens `http://127.0.0.1:8484` in your browser so you can inspect Doctor checks, pick a profile (`Express`, `Standard`, `Overnight`, `FullWeek`), toggle `-StartFromCurrentCo` or `-IncludeCinebench`, watch live telemetry, ETA, and per-core curves update in real time, and click **Stop** anytime to gracefully pause an elevated or `SYSTEM` run (`CO = 0` reset + safe `PAUSED` state).

**Option B — Interactive Launcher (`Run-UndervoltFinder.bat`):**
- `1` — One-Time Setup & Pre-Flight Doctor
- `2` — Open Live Web Control Center (`http://127.0.0.1:8484`)
- `3` — Start / Resume `Express` (~30m, `+2` buffer)
- `4` — Start / Resume `Standard` (~2.5h, Recommended, `+2` buffer)
- `5` — Start / Resume `Overnight` (~8–10h, `+1` buffer)
- `6` — Start / Resume `FullWeek` (~5–6d, `+1` buffer + Cinebench)
- `7` — Start **FRESH** Run (interactive profile picker + Refine from current BIOS CO option)
- `8` — Install / Manage Boot Overclock Profile (for A620 / locked OEM boards)
- `9` — Cleanup & Restore System Settings
- `D` — Run AM5 Pre-Flight System Doctor

**Option C — Direct PowerShell 7 CLI (Elevated):**
```powershell
# Recommended daily-driver run (~2-2.5 hours)
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -SkipBootGrace

# Fast ~30-minute Express run
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Express -Fresh -SkipBootGrace

# Refine an existing BIOS/SMU Curve Optimizer tune instead of starting from 0
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -StartFromCurrentCo -SkipBootGrace

# Live CLI status table + refresh offline HTML report
pwsh -File .\scripts\Show-Status.ps1 -OpenDashboard
```

### 4. Apply Your Verified Tune & Clean Up
When the run completes, open **`reports\FINAL_REPORT.md`** or **`reports\dashboard.html`**:
- **Standard AM5 Boards (ASUS / MSI / Gigabyte / ASRock):** Enter the verified per-core Curve Optimizer values permanently in your BIOS using the vendor-specific menu path printed in `FINAL_REPORT.md`.
- **A620 / Locked OEM Boards (No BIOS CO Menu):** Install the silent boot-time applier with anti-bootloop protection (`Run-UndervoltFinder.bat` → Option **`8`**):
  ```powershell
  pwsh -File .\scripts\Install-BootOverclock.ps1 -Install
  ```
- **Cleanup:** Remove the discovery resume task, unpause Windows Update, and restore power settings (`Run-UndervoltFinder.bat` → Option **`9`**):
  ```powershell
  pwsh -File .\scripts\Restore-SystemSettings.ps1
  ```
  *(Pass `-KeepSmuProfile` if you installed `UndervoltFinder-ApplyBootProfile` for an A620/OEM board and want to keep it active.)*

---

## How the 8-Phase Discovery Pipeline Works (Phases 0–7)

All thresholds and guardrails are configurable in [`config/config.json`](config/config.json):

| Phase | Goal | Key Techniques |
|---|---|---|
| **Phase 0: RAM Gate & Baseline** | Verify stock (`CO = 0`) RAM/IMC stability & record ground truth | Runs stock y-cruncher + Prime95 RAM/IMC gate first (aborts immediately with `ABORTED_BASELINE_UNSTABLE` if memory is unstable); records fast built-in `SmuCtl bench --all-cores`, per-core microbench, y-cruncher, and optional Cinebench 2024 |
| **Phase 1: PBO Envelope** | Find optimal PPT / TDC / EDC & FMax | Sweeps Eco (`88W`) through Uncapped limits (dynamically appending `High_200W` / `Uncapped_230W` on Dual-CCD or `>140W` TDP CPUs) & FMax steps (automatically skipping FMax writes on fused Zen 4 7000X3D); picks fastest throughput within your thermal target (`max(Tctl, CCD0, CCD1)`) |
| **Phase 2: Isolated Binary Search** | Bracket each core's rough crash frontier safely | **Isolated testing** (`targetCore = CO`, all other cores `= 0`), gradual downward steps (`<= 10`), fast battery: y-cruncher `Kizuna` + Prime95 `SSE Huge` + `SmuCtl pulse` |
| **Phase 3: Clock-Stretch Map** | Eliminate silent **clock stretching** | Sweeps `0 → roughLimit` per core, sampling deterministic throughput + MSR `APERF/MPERF` effective-to-reported clock ratio; caps each core at its peak-performance knee |
| **Phase 4: Deep Isolated Gauntlet** | Refine each core to 1-unit precision | 5-stage isolated gauntlet per core: y-cruncher `Kagari` (AVX2 high-boost), `Kizuna` (AVX-512), Prime95 `SSE Huge` (peak FMax), Prime95 `AVX2 Small` (max current), & `SmuCtl pulse` (C6 sleep-wake transients) — accelerated by **Killer-First stage ordering** & **Fast-Fail pre-screening** |
| **Phase 5: Combined All-Core** | Catch shared-rail vDroop & cross-core coupling | Applies **all cores simultaneously**; runs all-core y-cruncher & Prime95 Blend, partial-load sweeps, and per-core rotation with all COs active; backs off the exact offending core via hardware x2APIC WHEA attribution |
| **Phase 6: Idle & Thermal Soak** | Catch sneaky idle & thermal-transition crashes | Applies profile safety buffer (`+2` for Express/Standard, `+1` for Overnight/FullWeek) and alternates C-state idle bursts, rotating peak-boost SSE, and hot/cold thermal cycles |
| **Phase 7: Final Verification & Report** | Verify real performance gains & produce outputs | Re-runs baseline benchmarks; generates `reports/FINAL_REPORT.md` (with vendor-specific BIOS path), offline `reports/dashboard.html`, `reports/Apply-FinalOverclock.ps1`, and `reports/CoreCycler-Export.ini`; disables the discovery resume task |

---

## Safety Architecture

- **Volatile SMU-Only Discovery:** During tuning, Curve Optimizer values are written only to volatile SMU registers while BIOS stays at `CO = 0`. Every hard crash reboots cleanly to stock voltage.
- **Zero-AutoLogon `SYSTEM` Boot Recovery (`-ResumeOnly` Guard):** `UndervoltFinder-Resume` triggers at boot (`AtStartup`, 20s delay) as `NT AUTHORITY\SYSTEM` with **`-ResumeOnly`**, resuming active runs behind your lock screen with zero plaintext passwords and zero AutoLogon error popups. If no run is actively `RUNNING` (e.g., fresh after Setup, `PAUSED`, or `COMPLETED`), `-ResumeOnly` exits `0` immediately with zero side effects — it will never launch an unrequested stress run on boot. *(Note: If your OS drive uses BitLocker with a **pre-boot PIN**, suspend BitLocker protection during unattended tuning so reboots can reach Windows without manual PIN entry. Legacy `Configure-AutoLogon.ps1` remains available only if you explicitly want an interactive console on boot.)*
- **Graceful Cross-Elevation Pause/Stop:** Clicking **Stop** in the local Web Control Center (`POST /api/stop`) writes `state\stop.requested`, which the elevated/`SYSTEM` orchestrator and watchdog poll continuously — terminating child stress tools, resetting volatile SMU CO to `0`, marking `status = PAUSED`, disabling `UndervoltFinder-Resume`, and exiting `0` cleanly so you can resume anytime.
- **Anti-Bootloop Protection & Ceiling Guard:** `state\state.json` is flushed atomically (`Flush($true)` + retry-hardened atomic rename) before every test step. Repeated core failures clamp upward safely toward `0` (never pulling positive COs downward), and any failure at `coMax` (`+5`) immediately aborts (`ABORTED_BASELINE_UNSTABLE`) instead of looping indefinitely.
- **X3D & Dual-CCD Thermal Cutoff:** Automatically enforces `87°C` on Zen 4 7000X3D, `90°C` on Zen 5 9000X3D, and `92°C` on non-X3D AM5 across `max(Tctl, CCD0, CCD1)` via the 5-second background watchdog, alongside zero-tolerance WHEA Event ID 18/19/20/46/47 monitoring. Generated `reports\Apply-FinalOverclock.ps1` scripts also apply `--tctl` matching your verified thermal cap and resolve `SmuCtl.exe` relative to `$PSScriptRoot`.
- **S3 Sleep Protection:** Many AM5 motherboards can hang on S3 Sleep/Resume (e.g., Q-Code `00` requiring Clear CMOS) even at stock `CO = 0`. Both discovery and `Restore-SystemSettings.ps1` keep Windows AC System Sleep set to `Never` (`standby-timeout-ac 0`) by default — use Monitor Turn-Off instead.
- **A620 / OEM Boot-Profile Anti-Bootloop Sentinel:** `Install-BootOverclock.ps1` writes a timestamp sentinel to `state\boot_apply_guard.json` before applying your final CO on boot and clears it after 3 minutes of uptime — if the PC ever crashes within 3 minutes of boot, the next startup skips applying CO automatically.

---

## Architecture

```text
undervolt-finder/
├── Run-UndervoltFinder.bat           # Interactive menu launcher (Setup, Web UI, Profiles, Doctor, Boot Profile)
├── config/config.json                # Safety guardrails, PBO candidates, Express/Standard/Overnight/FullWeek profiles
├── docs/BIOS_PREFLIGHT_CHECKLIST.md  # Universal AM5 BIOS checklist (ASUS, MSI, Gigabyte, ASRock, X3D & DDR5 tips)
├── src/SmuCtl/                       # Native .NET 10 C# CLI wrapping ZenStates-Core + PawnIO
│   ├── SmuCtl.csproj                 #   - Zen 4 & Zen 5 AM5 SMU bridge (6C–16C, single/dual-CCD, SMT On/Off)
│   └── Program.cs                    #   - CO read/write, x2APIC IDs, CCD0/CCD1 temps, APERF/MPERF, pulse & all-core bench
├── scripts/
│   ├── Setup-Environment.ps1         # Elevated setup (PawnIO, auto-7zr, build SmuCtl, SYSTEM startup task, Doctor)
│   ├── Test-SystemDoctor.ps1         # AM5 Pre-Flight System Doctor (interactive CLI & -Json API mode)
│   ├── Start-WebDashboard.ps1        # Loopback-only (127.0.0.1:8484) Live Web Control Center SPA + JSON API
│   ├── Start-OverclockFinder.ps1     # Crash-resilient 8-phase state machine orchestrator (Killer-First + Refine mode)
│   ├── Show-Status.ps1               # Live CLI status table + CCD/ETA summary + refreshes offline HTML dashboard
│   ├── Install-BootOverclock.ps1     # Silent SYSTEM boot-profile applier with 3-min anti-bootloop guard (A620/OEM)
│   ├── Configure-AutoLogon.ps1       # Optional legacy AutoLogon helper (not required in v2; clears stale LSA secrets)
│   ├── Restore-SystemSettings.ps1    # One-command cleanup (resume task, optional boot profile, power & WU restore)
│   └── lib/
│       ├── Config.ps1                # Config loader, dynamic CoreCycler fallback, atomic JSON writer, JSONL/CSV logs
│       ├── SmuBridge.ps1             # SmuCtl CLI bridge + X3D/Dual-CCD/multi-vendor hardware simulator (-Simulate)
│       ├── Watchdog.ps1              # 5s WHEA x2APIC forensics, multi-CCD thermal watchdog, X3D cap enforcement
│       ├── StressRunners.ps1         # y-cruncher (Kagari/Kizuna), Prime95, Pulse, All-Core & 1T MicroBench, Cinebench
│       └── ReportGenerator.ps1       # Multi-vendor BIOS guide, FINAL_REPORT.md, offline dashboard.html, export scripts
└── tests/
    └── Invoke-TestSuite.ps1          # Automated verification suite (no Admin required)
```

---

## Running the Automated Verification Suite (No Admin Required)

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-TestSuite.ps1
```

Validates PowerShell AST syntax across all scripts, pure-ASCII launcher encoding, zero personal path leaks, `-ResumeOnly` unsolicited auto-start protection, verified `Express` (<=40m) & `Standard` (<=160m) 6C/8C nominal duration math, Phase 0 `VT3`-first RAM gate (`<=10s` per test on 20s Express), `SmuCtl.exe` CLI (`bench --all-cores`, `bench --core`, `pulse`, `--threads-per-core 1` SMT-off pinning, and exit 4 `INVALID_CORE` validation), `Express` and `Quick` simulated 8-phase runs, graceful `USER_STOP -> PAUSED -> resume` flow, two-process crash-reboot recovery, Killer-First Phase 4 stage ordering & Overnight Fast-Fail pre-screening, Dual-CCD x2APIC WHEA core attribution & high-TDP PBO scaling, X3D `87°C` auto thermal clamping, non-zero BIOS CO detection & `-StartFromCurrentCo` Refine mode, Multi-Vendor BIOS guide generation (`ASUS`, `MSI`, `Gigabyte`, `ASRock`), `</script>` XSS JSON escaping & `--tctl` boot-apply scripts, `Invoke-BootProfileSafe.ps1` StrictMode + anti-bootloop guard (`ARMED -> TRIPPED`), Phase 0 RAM gate & `coMax (+5)` ceiling guards, `Test-SystemDoctor.ps1 -Json`, and `Start-WebDashboard.ps1 -SelfTest` (DNS-rebinding `Host` 403, CSRF 403, CSP/XFO headers, `POST /api/stop` sentinel) — all in isolated temp directories with zero pollution of your repo state.

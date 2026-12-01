# undervolt-finder

An automated, crash-resilient **7-day AMD Ryzen Per-Core Overclock & Undervolt Finder** (PBO2 + Per-Core Curve Optimizer + Boost Override & Power Limits), built specifically for modern AM5 Ryzen processors (tested & engineered for **AMD Ryzen 5 8400F / Phoenix**, Zen 4 & Zen 5) on Windows.

Unlike naive undervolt scripts that only push negative Curve Optimizer until the first crash, `undervolt-finder` combines **isolated fault attribution**, **live APERF/MPERF clock-stretching detection**, **multi-workload Zen 4 AVX2 + AVX-512 + SSE + C-state idle-transient stress testing**, and **automatic post-crash reboot recovery** with Windows WHEA Event ID 18/19 APIC-ID forensics.

---

## What It Optimizes & How the 7-Phase Pipeline Works

Default settings are tuned for **Enthusiast / Max Performance (`+1` CO safety buffer, `92°C` thermal ceiling)** and configurable in [`config/config.json`](config/config.json).

| Phase | Goal | Key Techniques |
|---|---|---|
| **Phase 0: Baseline** | Establish stock (`CO = 0`) ground truth | Cinebench 2024 Multi & Single, y-cruncher 250m/50m, per-core deterministic throughput & effective clocks |
| **Phase 1: PBO Envelope** | Find optimal PPT / TDC / EDC & FMax | Sweeps Stock (`88W`) through Uncapped (`160W`) + FMax steps; picks fastest throughput within thermal target (`90°C`, hard cap `92°C`) |
| **Phase 2: Binary Search** | Bracket each core's rough crash frontier quickly | **Isolated testing** (`targetCore = CO`, all other cores `= 0`), fast battery: y-cruncher `Kizuna (BKT+BBP+VT3)` + Prime95 `SSE Huge` + `SmuCtl pulse` |
| **Phase 3: Clock-Stretch Map** | Prevent silent **clock stretching** | Sweeps `0 → roughLimit` per core, sampling deterministic throughput + MSR `APERF/MPERF` effective-to-reported ratio; caps each core at its peak-performance knee |
| **Phase 4: Deep Isolated Gauntlet** | Refine each core to 1-unit precision | 5-stage isolated gauntlet per core: y-cruncher `Kagari` (AVX2 high-boost), `Kizuna` (AVX-512), Prime95 `SSE Huge` (peak FMax), Prime95 `AVX2 Small` (max current), & `SmuCtl pulse` (C6 sleep-wake transients) |
| **Phase 5: Combined All-Core** | Catch shared-rail vDroop & cross-core coupling | Applies **all cores simultaneously**; runs all-core y-cruncher & Prime95 Blend, partial-load mid-curve sweeps (`2C/3C/4C`), and per-core rotation with all COs active; backs off offending core via WHEA APIC ID |
| **Phase 6: Multi-Day Soak** | Catch sneaky overnight & idle crashes | Applies `+1` Enthusiast buffer and runs ~42h alternating C-state idle bursts, rotating peak-boost SSE, and cold-to-hot-to-cold thermal cycles |
| **Phase 7: Final Verification & Report** | Measure real gains & produce BIOS entry guide | Re-runs full Phase 0 benchmarks; generates `reports/FINAL_REPORT.md`, interactive `reports/dashboard.html`, `reports/Apply-FinalOverclock.ps1`, and `reports/CoreCycler-Export.ini`; disables startup task |

---

## Architecture

```text
undervolt-finder/
├── Run-UndervoltFinder.bat           # Double-click interactive launcher menu
├── config/config.json                # Safety guardrails, PBO candidates, Quick/Overnight/FullWeek profiles
├── docs/BIOS_PREFLIGHT_CHECKLIST.md  # Tailored ASUS ROG STRIX X870E-E + 8400F BIOS checklist
├── src/SmuCtl/                       # Native .NET 10 C# CLI wrapping ZenStates-Core v1.93.770 + PawnIO
│   ├── SmuCtl.csproj                 #   - Phoenix 8400F core-fuse aware per-core CO read/write + readback verify
│   └── Program.cs                    #   - PBO limits, FMax, APERF/MPERF effective clock telemetry, pulse & bench
├── scripts/
│   ├── Setup-Environment.ps1         # Elevated one-time setup (PawnIO, build SmuCtl, Restore Point, Scheduled Task)
│   ├── Configure-AutoLogon.ps1       # Encrypted Sysinternals Autologon64.exe enable/disable helper
│   ├── Start-OverclockFinder.ps1     # Crash-resilient 7-phase state machine orchestrator
│   ├── Show-Status.ps1               # Live CLI status table + refreshes HTML dashboard
│   ├── Restore-SystemSettings.ps1    # One-command post-week cleanup (task, AutoLogon, power plan, Windows Update)
│   └── lib/
│       ├── Config.ps1                # Config loader, atomic fsync JSON state writer, JSONL & CSV loggers
│       ├── SmuBridge.ps1             # SmuCtl CLI bridge + deterministic hardware simulator (-Simulate)
│       ├── Watchdog.ps1              # Live 5s WHEA 18/19 APIC-ID watcher, crash forensics, 92°C thermal cutoff
│       ├── StressRunners.ps1         # y-cruncher (Kagari/Kizuna), Prime95, Pulse, MicroBench, Cinebench 2024
│       └── ReportGenerator.ps1       # Markdown report, offline interactive HTML dashboard, BIOS & apply scripts
└── tests/
    └── Invoke-TestSuite.ps1          # Automated end-to-end tests (SmuCtl, crash-reboot recovery, clock-stretch cap)
```

---

## Quick Start (Before Your 7-Day Unattended Run)

1. **BIOS Pre-Flight (5 min):** Follow [`docs/BIOS_PREFLIGHT_CHECKLIST.md`](docs/BIOS_PREFLIGHT_CHECKLIST.md) (enable EXPO if desired, set PBO `Motherboard` + Boost Override `+200 MHz`, and keep BIOS Curve Optimizer at **`Disabled / 0`** during discovery).
2. **One-Time Elevated Setup:** Double-click **`Run-UndervoltFinder.bat`** → Option **`1`** (or run elevated):
   ```powershell
   pwsh -File .\scripts\Setup-Environment.ps1 -AutoElevate
   ```
   This installs the signed **PawnIO** driver, builds `bin\SmuCtl\SmuCtl.exe`, stages y-cruncher & Prime95, creates a Windows System Restore Point, configures unattended power/BSOD-reboot settings, registers the elevated logon resume task, and runs `SmuCtl.exe selftest --safe-write` to verify live SMU communication on your CPU.
3. **Enable Unattended Crash-Resume AutoLogon:** Option **`2`** (or elevated):
   ```powershell
   pwsh -File .\scripts\Configure-AutoLogon.ps1 -Enable
   ```
   *(Uses official Microsoft Sysinternals `Autologon64.exe` — password is encrypted in Windows LSA Secrets, never stored in plaintext or in this repo.)*
4. **Launch the 7-Day Run:** Option **`3`** (or elevated):
   ```powershell
   pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile FullWeek -Fresh -SkipBootGrace
   ```
   *(Tip: Run `-Profile Quick` first if you'd like a ~2–4 hour test drive before leaving for the week!)*
5. **Check Progress Anytime (Even Mid-Week):**
   ```powershell
   pwsh -File .\scripts\Show-Status.ps1 -OpenDashboard
   ```
6. **When You Return (7 Days Later):**
   - Open `reports\FINAL_REPORT.md` and `reports\dashboard.html`.
   - Enter the verified per-core Curve Optimizer values permanently in BIOS.
   - Clean up AutoLogon, the startup task, power settings, and Windows Update pause in one command (Option **`9`** in `Run-UndervoltFinder.bat`; use Option **`6`** if you only want to pause AutoLogon temporarily to switch accounts):
     ```powershell
     pwsh -File .\scripts\Restore-SystemSettings.ps1
     ```

---

## Safety Architecture

- **Volatile SMU-Only Testing:** During the 7-day search, Curve Optimizer is ONLY applied via volatile SMU writes while BIOS stays at `CO = 0`. Every hard crash boots back to 100% stock stability.
- **Anti-Bootloop Protection:** Before every stress step, `state\state.json` is flushed atomically (`Flush($true)` + atomic rename). If a core triggers repeated crashes, it is automatically backed off and clamped safely to `0`.
- **15-Second Boot Abort Window:** After any reboot, the logon resume task waits 25s for services to settle and gives a 15-second `[Q]` countdown to pause if you sit down at the PC.
- **Zero-Tolerance WHEA & 92°C Thermal Cutoff:** The background watchdog polls `Microsoft-Windows-WHEA-Logger` (Event IDs 18/19/20/46/47) and SMU Tctl/Tdie every 5 seconds and aborts immediately on any hardware error or sustained `>= 92°C`.

---

## Running the Automated Verification Suite (No Admin Required)

```powershell
pwsh -File .\tests\Invoke-TestSuite.ps1
```
Verifies `SmuCtl.exe` build & pulse/bench determinism, live y-cruncher/Prime95 runner checks, full 7-phase simulated optimization (including clock-stretch knee detection & combined all-core backoff), and a **two-process crash-reboot-and-resume recovery test**.

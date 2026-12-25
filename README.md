<div align="center">

# ⚡ Undervolty

### Stop guessing all-core `-20`. Automated Per-Core Curve Optimizer & PBO2 Discovery for AMD AM5.

**Ryzen 7000 • 7000X3D • 8000G/F • 9000 • 9000X3D** *(6C–16C, Single- & Dual-CCD, SMT On/Off)*<br/>
**ASUS • MSI • Gigabyte • ASRock • A620 / Locked OEM Boards**

<p>
  <a href="https://github.com/NessDan/Undervolty/releases/latest/download/Undervolty-Setup.msi"><img src="https://img.shields.io/badge/Download-Undervolty--Setup.msi-22C55E?style=for-the-badge&logo=windows&logoColor=white" alt="Download Undervolty-Setup.msi" /></a>
  <img src="https://img.shields.io/badge/Platform-AMD%20AM5%20Zen%204%20%26%20Zen%205-ED1C24?style=for-the-badge&logo=amd&logoColor=white" alt="AMD AM5 Zen 4 & Zen 5" />
  <img src="https://img.shields.io/badge/3D%20V--Cache-7000X3D%20%26%209000X3D%20Safe-F59E0B?style=for-the-badge" alt="7000X3D & 9000X3D Safe" />
  <img src="https://img.shields.io/badge/Footprint-~7%20MB%20RAM%20%7C%200%25%20Idle%20CPU-38BDF8?style=for-the-badge" alt="~7 MB RAM" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-64748B?style=for-the-badge" alt="MIT License" /></a>
  <a href="https://undervolty-api.undervolty.workers.dev/stats"><img src="https://img.shields.io/badge/Live%20AM5%20Stats-Silicon%20Lottery-A855F7?style=for-the-badge" alt="Live AM5 Stats" /></a>
</p>

<p>
  <a href="#-3-step-quick-start">Quick Start</a> •
  <a href="#-why-undervolty">Why Undervolty</a> •
  <a href="#-verified-4233-hour-real-hardware-results">Real Hardware Proof</a> •
  <a href="#-built-for-daily-drivers">Profile Vault &amp; Cloud</a> •
  <a href="#-speed-profiles">Speed Profiles</a> •
  <a href="https://undervolty-api.undervolty.workers.dev/stats">Live Community Stats</a>
</p>

<br/>

<img src="docs/assets/native-tray-app.png" alt="Undervolty Native Dark Windows Desktop & System Tray App showing Dual-CCD 9950X3D per-core curve matrix and Safety Margin Dial" width="100%" />

<sub><em>Native Windows Desktop &amp; System Tray Control Center (<code>~7 MB</code> RAM, <code>0%</code> idle CPU) — Dual-CCD <code>V-Cache</code> / <code>Freq</code> curve matrix, interactive Safety Margin Dial, Saved Profiles, and Task Manager Startup Guard.</em></sub>

</div>

---

## 🚀 3-Step Quick Start

### 1. Guided 3-Step First-Run BIOS Setup
On first launch, Undervolty automatically checks your live AM5 hardware (`DDR5 EXPO / 1:1 UCLK`, `VSOC`, `PBO`, `CO`, and Dual-CCD `3D V-Cache` parking) and walks you through your exact board's BIOS prep (**ASUS, MSI, Gigabyte & ASRock**) — with an interactive **Phone BIOS Pocket Checklist QR** so your steps stay open on your phone while rebooting! *(Full reference in [`docs/BIOS_PREFLIGHT_CHECKLIST.md`](docs/BIOS_PREFLIGHT_CHECKLIST.md).)*

### 2. Install Undervolty
- **Windows Installer *(Recommended)*:** Download **[`Undervolty-Setup.msi`](https://github.com/NessDan/Undervolty/releases/latest/download/Undervolty-Setup.msi)** — installs per-user with no UAC prompt, adds Start Menu & Desktop shortcuts, uninstalls cleanly from Windows Settings, and stores your saved profiles safely in `%LOCALAPPDATA%\Undervolty` across updates.
- **1-Line PowerShell Installer *(SHA-256 Verified)*:**
  ```powershell
  irm https://raw.githubusercontent.com/NessDan/Undervolty/main/install.ps1 | iex
  ```
- **WinGet *(pending Microsoft review — coming soon)*:** `winget install NessDan.Undervolty`
- **Portable ZIP:** Download [`Undervolty-Portable-win-x64.zip`](https://github.com/NessDan/Undervolty/releases/latest), extract anywhere, and launch `Undervolty.bat` or `Run-Undervolty.bat`.

> *Requirements: Windows 10/11 64-bit, any AMD AM5 CPU (6C–16C), and Administrator rights for live SMU tuning. PowerShell 7, the signed PawnIO driver, `y-cruncher`, and `Prime95` are set up automatically on your first run.*

### 3. Discover & Apply Your Tune
- Launch **Undervolty**, pick **`Express` (~30 min)** for a fast first tune or **`Standard` (~2 hrs, Recommended)** for daily-driver validation, and let the 8-phase pipeline run unattended.
- When finished, choose **1-Click Windows Startup Auto-Apply** (works on every AM5 board, including A620 & locked OEMs) or scan the **Phone BIOS QR Code** to keep your exact per-core numbers on your phone while entering them permanently in UEFI BIOS.
- Run `Restore-SystemSettings.ps1` *(or `Run-Undervolty.bat` → `R`)* afterward for one-command cleanup of discovery tasks.

---

## 🎯 Why Undervolty?

| Capability | All-Core BIOS (`-20`) | Ryzen Master Auto-CO | Manual CoreCycler | **⚡ Undervolty** |
|---|:---:|:---:|:---:|:---:|
| **True Per-Core Discovery** | ❌ Limited by weakest core | ⚠️ Often optimistic | ✅ Manual | ✅ **Automated binary + 1-unit refinement** |
| **Silent Clock-Stretching Detection** | ❌ Blind to FPS loss | ❌ None | ❌ None | ✅ **Live effective-clock & throughput knee** |
| **Multi-Vector Stress Gauntlet** | ❌ Usually 1 workload | ⚠️ Light load | ⚠️ Manual edits | ✅ **AVX-512 + AVX2 + Peak-FMax SSE + `100%→0%` Cliff-Drop** |
| **Zen 5 Curve Shaper (Ryzen 9000)** | ❌ Manual BIOS | ⚠️ Manual only | ❌ None | ✅ **Auto-tuned & Windows boot-applied (`Med`/`High`/`Max` bands)** |
| **Unattended Crash-Reboot Recovery** | ❌ Manual BIOS reset | ❌ Stops on crash | ❌ Manual logs | ✅ **Auto-resumes behind Windows lock screen** |
| **3D V-Cache Thermal Protection** | ❌ Manual | ⚠️ Static | ❌ Manual | ✅ **Auto `87°C` (7000X3D) / `90°C` (9000X3D)** |
| **Dual-CCD WHEA Core Attribution** | ❌ Guesswork | ❌ None | ⚠️ Thread guesses | ✅ **Hardware x2APIC → exact physical core** |
| **Named Profiles & Cloud Backup** | ❌ Single BIOS slot | ❌ Local only | ❌ Text files | ✅ **Profile Vault + anonymous Board+CPU cloud** |
| **A620 / Locked OEM Board Support** | ❌ No BIOS CO menu | ❌ Blocked | ❌ N/A | ✅ **Boot auto-apply + anti-bootloop guard** |

---

## 🔥 Verified 42.33-Hour Real Hardware Results

Unmodified results from a full **42.33-hour real hardware soak** (`AMD Ryzen 5 8400F` on `ASUS ROG STRIX X870E-E GAMING WIFI`, `FullWeek` profile — **3 hard reboots & 7 math rounding errors caught and recovered completely unattended**):

| Metric | Stock (`CO = 0`) | Tuned Per-Core CO | Real-World Improvement | Peak Temp Change |
|---|---:|---:|---:|---:|
| **Cinebench 2024 Multi-Core** | `752.0 pts` | **`804.4 pts`** | **`+6.97%` faster** | `76.0°C` → **`62.75°C` (`-13.25°C` cooler)** |
| **Cinebench 2024 Single-Core** | `104.7 pts` | **`106.7 pts`** | **`+1.91%` faster** | `64.75°C` → **`50.25°C` (`-14.50°C` cooler)** |
| **y-cruncher Pi 250M Multi** | `6.719 s` | **`5.917 s`** | **`+11.94%` faster** | `75.88°C` → **`62.00°C` (`-13.88°C` cooler)** |
| **y-cruncher Pi 50M Single** | `5.231 s` | **`5.165 s`** | **`+1.26%` faster** | `63.62°C` → **`54.25°C` (`-9.37°C` cooler)** |
| **Discovered Per-Core Curve** | `[0, 0, 0, 0, 0, 0]` | **`[-29, -37, -37, -38, -38, -36]`** | **9-unit spread across cores!** | `42.33h` zero-error soak verified |

> **Why all-core undervolting fails:** On this chip, an all-core `-30` crashes Core 0 under AVX-512 — while an all-core `-25` leaves **11 to 13 units of free headroom** unused on Cores 1–5.

<div align="center">
  <img src="docs/assets/verified-results-dashboard.png" alt="Offline interactive results dashboard from the verified 42.33-hour AM5 hardware soak" width="100%" />
  <sub><em>Offline <code>reports/dashboard.html</code> generated from the verified 42.33-hour run — per-core convergence chart, full error audit trail, and tailored vendor BIOS steps.</em></sub>
</div>

---

## ✨ Built for Daily Drivers

- **Simple & Expert Modes + 5-Minute RAM/IMC Certifier:** Clean beginner-friendly **Simple Mode** (`My Curve`, `Tune`, `Profiles`, `BIOS Guide`) keeps first-time users focused without text overload, while **Expert Mode** unlocks live AM5 platform health (`1:1 UCLK/FCLK`, `VSOC` sweet-spot check, Async `eCLK/BCLK2`, Dual-CCD V-Cache parking, Zen 5 Curve Shaper) and a 1-click **5-minute `Test RAM & IMC`** certifier (`-VerifyRamImcOnly`) that validates memory/VSOC tweaks at stock `CO = 0` before restoring your curve.
- **Lightweight Native App & System Tray (`~7 MB` RAM, `0%` idle CPU):** Closing the window hides silently to your System Tray with zero idle CPU usage and natively honors Windows **Task Manager → Startup Apps** — disabling startup pauses boot-time Curve Optimizer safely at stock `CO = 0` without deleting your tune.
- **Named Profile Vault & Portable Importer:** Save, label, and compare `BCLK2` or BIOS tuning variants side by side with live `% ops/s` performance deltas. Switch profiles in 1 click (or with `+2 Safe`) right from the app or tray menu, import existing portable folders or `.uvprofile.json` files, and rest easy knowing completed tunes are auto-saved before any fresh run.
- **Free Opt-In Cloud Profile Backup & Silicon Lottery Rank:** Back up your profiles anonymously using a one-way **Motherboard + CPU** hardware hash that **survives Windows reinstalls** — strictly opt-in, zero usernames, zero local paths, and zero IP logging. Opting in also unlocks your **Silicon Lottery Percentile** (`Diamond` / `Gold` / `Silver` / `Bronze`) alongside our **[Live AM5 Community Stats](https://undervolty-api.undervolty.workers.dev/stats)**.

<div align="center">
  <img src="docs/assets/profile-vault-and-cloud.png" alt="Undervolty Profile Vault comparing BCLK2 variants with ops/s deltas and CPU-scoped Cloud Backups" width="100%" />
  <sub><em>Named Profile Vault &amp; Opt-In Cloud Backup — compare <code>BCLK2</code> variants by live <code>% ops/s</code> delta, lock incompatible tunes with <code>Other CPU</code> protection, and restore Motherboard + CPU backups after any Windows reinstall.</em></sub>
</div>

- **Safety Margin Dial & Post-Crash Startup Guard:** Dial all cores uniformly safer (`+0 / +1 / +2 / +3 / +5 / Stock 0`) or nudge individual cores `- / +` without overwriting your discovered curve. If Windows ever experiences an unexpected BSOD or WHEA crash after applying a boot profile, the next startup holds safely at stock `CO = 0` and pops a **Crash Recovery Dialog** (`+2 All Cores`, `+2 Blamed Core Only`, `Re-Apply`, or `Stay at Stock 0`), reinforced by a 3-minute anti-bootloop guard and 4-layer CPU-swap protection.
- **Silent Clock-Stretching Detection & 3D V-Cache Thermal Protection:** Sweeps every core's deterministic throughput alongside hardware effective-to-reported clock ratios to cap each core right at its peak-performance knee before gaming 1% lows regress. Automatically enforces **`87°C` on Zen 4 7000X3D**, **`90°C` on Zen 5 9000X3D**, and **`92°C` on non-X3D** across `max(Tctl, CCD0, CCD1)`, with exact BIOS menu guides for **ASUS, MSI, Gigabyte, and ASRock**.

<div align="center">
  <img src="docs/assets/clock-stretch-and-bios-guide.png" alt="Ryzen 7 9800X3D clock-stretching knee detection and Gigabyte BIOS entry guide" width="100%" />
  <sub><em>Clock-stretching protection on a Ryzen 7 9800X3D — Core 0 peaks at <code>CO -28</code> and is capped automatically before effective clock ratio drops below <code>0.965</code>.</em></sub>
</div>

- **Unattended Lock-Screen Recovery & Phone Live Monitor:** Discovery runs strictly via volatile SMU writes while BIOS stays at `CO = 0`, auto-resuming after hard crashes behind your normal Windows lock screen (no AutoLogon passwords, plus AM5 S3 Sleep protection). Scan the terminal QR code from your phone on the same Wi-Fi to watch live temps, clocks, and progress at `http://<LAN-IP>:8484` — even while your PC sits at the lock screen.

<div align="center">
  <img src="docs/assets/web-control-center-hero.png" alt="Undervolty Live Web Control Center for desktop and same-LAN phone monitoring" width="100%" />
  <sub><em>Live Web Control Center (<code>localhost:8484</code> &amp; same-LAN phone monitor) — Dual-CCD live telemetry sparklines, Pre-Flight System Doctor, and remote safe pause/stop.</em></sub>
</div>

---

## 💾 Undervolty USB (Layer-0 RAM-Boot Appliance — Zero Windows SSD Risk)

Want **zero NTFS / WinRE crash risk** while preserving full **`+200 MHz` PBO boost** (`5,950 MHz` on `9950X3D` + async `BCLK2`)? **Undervolty USB** boots a ~45 MB RAM-resident Linux 6.14+ appliance + custom Ring-0 x86-64 kernel module (`undervolty_smu.ko`) straight from a USB stick without ever mounting your Windows NVMe drives (`modprobe.blacklist=nvme`).

- **Ring-0 AM5 Engine:** Direct `RSMU`/`MP1` SMU mailbox (Zen 4/5 CO + Zen 5 `Med`/`High`/`Max` Curve Shaper with dual per-core ceilings), pinned C0 warm-handoff bridge, interrupt-disabled `< 0.05%` `APERF`/`MPERF`/`TSC` micro-stretch detection, `20–200 µs` `MONITORX`/`MWAITX` resonant VRM-droop sweeps, AMD SMCA `#MC` bank inspection, `amd_3d_vcache` mode control, and `sp5100_tco` hardware watchdog.
- **Seamless Export:** Live Monitor TUI + Phone LAN/Wi-Fi Control Center (`:8484`), 1-key **Reboot straight into UEFI BIOS**, Phone BIOS Cheat-Sheet QR, offline `UV1:...` codes, 8-char Cloud Transfer Codes, and 1-command Windows import (`.\scripts\Import-UndervoltyUsb.ps1`).

👉 **Full build, flash, boot & usage guide:** [`docs/UNDERVOLTY_USB.md`](docs/UNDERVOLTY_USB.md)

---

## ⏱️ Speed Profiles

Choose how fast or how deep to validate *(estimates for **6C–8C** CPUs; per-core phases scale linearly on **12C–16C Dual-CCD** chips)*:

| Profile | 6C–8C Est. | 12C–16C Est. | Safety Buffer | Best For |
|---|---:|---:|---:|---|
| **`Express`** | **~25–35 min** | ~50–70 min | `+2` CO | Fast first tune, sanity check, or testing a new `BCLK2` / BIOS config |
| **`Standard`** *(Recommended)* | **~1.8–2.5 hrs** | ~3.5–5 hrs | `+2` CO | Daily-driver sweet spot with deep per-core & combined validation |
| **`Overnight`** | **~8–10 hrs** | ~14–18 hrs | `+1` CO | Enthusiast tune while you sleep *(with Fast-Fail pre-screens)* |
| **`FullWeek`** | **~5–6 days** | ~6–8 days | `+1` CO | Maximum-performance multi-day soak + Cinebench 2024 *(if installed)* |

> **Progressive Deepening (`Express` → `Standard` → `Overnight` → `FullWeek`):** Start fast with a 30-minute `Express` run — when you deepen later, Undervolty keeps your Phase 0–3 baseline, PBO envelope, and clock-stretch knees and jumps straight into Phase 4 instead of starting over from `CO = 0`.

---

<details>
<summary>Advanced CLI &amp; Developer Notes</summary>

### Useful CLI Commands
```powershell
# Start or deepen a tuning run directly from PowerShell
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -SkipBootGrace
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -UpgradeFromPrevious -SkipBootGrace
pwsh -File .\scripts\Start-OverclockFinder.ps1 -Profile Standard -Fresh -StartFromCurrentCo -SkipBootGrace

# Named Profile Vault, Portable Importer & Opt-In Cloud Backup
pwsh -File .\scripts\Manage-Profiles.ps1 -List
pwsh -File .\scripts\Manage-Profiles.ps1 -Save -Name "BCLK2 105.5 Max" -BclkMhz 105.5 -SyncCloud
pwsh -File .\scripts\Manage-Profiles.ps1 -Load -Id bclk2-105-5-max -AddSafetyMargin 2
pwsh -File .\scripts\Manage-Profiles.ps1 -Import -Path ".\Undervolty-Portable"
pwsh -File .\scripts\Manage-Profiles.ps1 -CloudLookup
pwsh -File .\scripts\Manage-Profiles.ps1 -CloudRestore -Slug auto-overnight -AddSafetyMargin 2 -Activate

# Standalone 5-Minute RAM / IMC / VSOC Certification (tests at stock CO=0, then restores your active curve)
pwsh -File .\scripts\Start-OverclockFinder.ps1 -VerifyRamImcOnly -RamVerifyMinutes 5

# Pre-Flight Doctor, Telemetry Preview & System Cleanup
pwsh -File .\scripts\Test-SystemDoctor.ps1
pwsh -File .\scripts\Submit-Telemetry.ps1 -Preview
pwsh -File .\scripts\Restore-SystemSettings.ps1 -KeepSmuProfile
```

### Project Layout & Automated Tests
- **`src/UndervoltyApp/`** — Native Windows Desktop & System Tray application (`Undervolty.exe`).
- **`src/SmuCtl/`** — Native AM5 SMU bridge, PDH effective-clock sampler, x2APIC topology & built-in microbench (`SmuCtl.exe`).
- **`scripts/`** — 8-phase orchestrator (`Start-OverclockFinder.ps1`), Profile Vault (`Manage-Profiles.ps1`), Boot Auto-Apply (`Install-BootOverclock.ps1`), Live Web UI (`Start-WebDashboard.ps1`), Pre-Flight Doctor, and WiX v5 MSI packager (`Build-UndervoltyInstaller.ps1`).
- **`cloud/undervolty-telemetry/`** — Open-source Cloudflare Workers + D1 backend for anonymous Silicon Lottery stats and Cloud Profile Vault.
- **`config/config.json` & `docs/`** — Profile timings, safety guardrails, and AM5 BIOS checklists.

Run the full isolated verification suite (no Admin required for unit/simulation checks):
```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-TestSuite.ps1
node .\cloud\undervolty-telemetry\scripts\test-vault.mjs
```

</details>

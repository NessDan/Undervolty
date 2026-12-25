# Undervolty — Universal AMD AM5 BIOS Pre-Flight Checklist

Complete this **5-minute one-time BIOS check** before running **Undervolty** on any AMD AM5 motherboard (**ASUS, MSI, Gigabyte, ASRock, or A620/OEM**).

> [!IMPORTANT]
> **Why BIOS prep matters on AM5 (Ryzen 7000 / 7000X3D / 8000G/F / 9000 / 9000X3D):**
> 1. **BIOS Curve Optimizer MUST be `Disabled` / `0` during a fresh discovery run!** Keeping BIOS CO at `0` guarantees that whenever an aggressive volatile Windows SMU offset causes a hard crash/reboot, the system boots straight back to safe stock voltages (`CO = 0`) instead of bootlooping. *(If you are intentionally tuning on top of an existing BIOS CO, pass `-StartFromCurrentCo` instead of running a fresh reset.)*
> 2. **Enable your daily DDR5 EXPO/XMP profile first.** Faster memory lowers CPU stalls and raises IPC, current draw, and IMC noise — an undervolt tuned at 4800 MT/s JEDEC can become unstable after enabling EXPO 6000 MT/s later.
> 3. **Boost Clock Override must be set at boot in BIOS** if you want to raise FMax (e.g., `+200 MHz`). `SmuCtl` can then sweep or trim FMax downward dynamically if thermals require it.

---

## 1. CPU Family Guidelines (Zen 4, Zen 5, & X3D Thermal Caps)

**Undervolty** automatically inspects your CPU via `SmuCtl info` and enforces silicon-safe thermal ceilings across `max(Tctl, CCD0, CCD1)`:

| AM5 CPU Family | Architecture | TjMax | Auto Watchdog Cap | Boost Clock Override Recommendation |
|---|---|---:|---:|---|
| **Ryzen 7000** (7600–7950X) | Zen 4 (`Raphael`) | 95°C | **92°C** | `+200 MHz` (or `+100 MHz` on modest coolers) |
| **Ryzen 7000X3D** (7800X3D, 7900X3D, 7950X3D) | Zen 4 V-Cache | 89°C | **87°C** *(auto-clamped)* | **`Auto` / `Disabled`** *(7000X3D boost clock is fused/locked by AMD)* |
| **Ryzen 8000G / 8000F** (8400F, 8500G–8700G) | Zen 4 (`Phoenix` / `HawkPoint`) | 95°C | **92°C** | `+200 MHz` |
| **Ryzen 9000** (9600X–9950X) | Zen 5 (`GraniteRidge`) | 95°C | **92°C** | `+200 MHz` |
| **Ryzen 9000X3D** (9800X3D, 9900X3D, 9950X3D) | Zen 5 2nd-Gen V-Cache | 95°C | **90°C** *(auto-clamped)* | `+200 MHz` *(unlocked on 9000X3D — verify cooling first)* |

> [!TIP]
> **Dual-CCD Chips (7900X / 7950X / 7900X3D / 7950X3D / 9900X / 9950X / 9900X3D / 9950X3D):**
> **Undervolty** automatically maps every logical core's true hardware x2APIC ID (via `CPUID` leaf `0x0B`/`0x1F`) and monitors **both `CCD0` and `CCD1` temperatures**, so WHEA errors on CCD1 (where APIC IDs jump to `16+`) always attribute to the exact physical core.

---

## 2. Where to Find PBO2 & Curve Optimizer by Motherboard Vendor

> [!NOTE]
> **Avoid duplicate PBO menus!** Most AM5 BIOSes expose Precision Boost Overdrive in *two* places: the motherboard vendor's overclocking tab and `Advanced → AMD Overclocking`. Configure PBO in **one** place (your vendor's primary menu below) and leave the duplicate menu on **`Auto`** so they never conflict.

| Vendor | Enter BIOS | Primary PBO2 / Curve Optimizer Menu Path | Memory Profile (EXPO / XMP) |
|---|---|---|---|
| **ASUS** | `Del` / `F2` → `F7` Advanced | `Ai Tweaker → Precision Boost Overdrive` | `Ai Tweaker → Ai Overclock Tuner` (`EXPO I` or `EXPO II`) |
| **MSI** | `Del` → `F7` Advanced | `OC → Advanced CPU Configuration → AMD Overclocking → Precision Boost Overdrive` | `OC → EXPO` / `A-XMP` |
| **Gigabyte** | `Del` → `F2` Advanced | `Tweaker → Advanced CPU Settings → AMD Overclocking → Precision Boost Overdrive` | `Tweaker → Extreme Memory Profile (X.M.P.) / EXPO` |
| **ASRock** | `Del` / `F2` → `F6` Advanced | `OC Tweaker → AMD Overclocking → Precision Boost Overdrive` | `OC Tweaker → DRAM Profile Configuration` |
| **Generic / Other AM5** | `Del` / `F2` | `Advanced → AMD Overclocking → Precision Boost Overdrive` | `Memory / DRAM Configuration → EXPO / XMP` |
| **A620 / Locked OEM** | `Del` / `F2` | BIOS PBO/CO menus are typically hidden or locked — leave BIOS at stock and use **`Install-BootOverclock.ps1`** after discovery! | Enable EXPO/XMP if exposed |

---

## 3. Recommended BIOS Settings During Discovery

Configure the following settings in your vendor's PBO menu before starting:

| Setting | Value During Discovery | Why |
|---|---|---|
| **Precision Boost Overdrive** | `Advanced` or `Manual` | Unlocks PBO power limits & boost override |
| **PBO Limits** | `Motherboard` *(or `Manual` with generous headroom)* | Allows `SmuCtl` to sweep Stock through Uncapped limits cleanly in Phase 1 |
| **PBO Scalar Ctrl** | `Auto` (`1x`) | Best for silicon longevity; high scalars push extra voltage/heat |
| **CPU Boost Clock Override** | `Enabled (Positive)` → `+200 MHz` *(or `Auto` on 7000X3D)* | Sets the boot-time FMax ceiling (`SmuCtl` can tune downward if thermally bound) |
| **Platform Thermal Throttle Limit** | `Auto` *(or `Manual`: `87` on 7000X3D, `90` on 9000X3D, `92` on non-X3D)* | Hardware thermal backstop matching the software watchdog |
| **Curve Optimizer** | **`Disabled`** *(or `All Cores = 0`)* | **CRITICAL for fresh runs:** ensures hard crashes always reboot safely to `CO = 0` |
| **Global C-state Control** *(under `AMD CBS → CPU Common Options`)* | **`Enabled`** | **Required** so Phase 4–6 idle-transient tests catch low-voltage C6 sleep/wake crashes |
| **Core / DF Watchdog Timer** *(under `AMD CBS → CPU Common Options` & `DF Common Options`)* | **`Enabled`** *(~1.3s–2.7s / Auto; optional)* | Turns silent undervolt deadlocks (frozen black screen without reboot) into automatic hardware resets so `Undervolty-Resume` recovers unattended |
| **Power Supply Idle Control** | `Auto` *(or `Typical Current Idle` only if PSU trips at low load)* | Ensures realistic idle load behavior |
| **Restore on AC Power Loss** *(under `Advanced → APM / Power Management / ACPI Configuration`)* | **`Power On`** *(recommended for `Overnight` / `FullWeek`)* | Automatically powers the PC back on if a hard crash triggers a full power-off or PSU trip instead of a warm reboot |

*(SMT Enabled vs. Disabled: Leave SMT at whichever setting you intend to use daily. **Undervolty** detects 1T vs. 2T per core dynamically via `GetLogicalProcessorInformationEx`.)*

---

## 4. DDR5 & Dual-Rank Memory Stability Tips (CRITICAL!)

Phase 0 runs an automatic stock (`CO = 0`) **RAM / IMC stability gate** (`y-cruncher VT3` + `Prime95`) and aborts cleanly (`ABORTED_BASELINE_UNSTABLE`) if memory errors occur before CPU tuning begins. Save yourself time by checking these first:

- **Single-Rank (`2×16 GB` / `2×24 GB`):** Roughly 95%+ of AM5 CPUs run `EXPO 6000 MT/s` right out of the box. Just make sure EXPO is enabled *before* running Undervolty (running at stock 4800 JEDEC and enabling EXPO later can invalidate your CPU undervolt).
- **Dual-Rank DDR5 (`2×32 GB` / `2×48 GB`):** AMD's official guaranteed Dual-Rank IMC spec is `DDR5-5200` (Zen 4 / 8000) and `DDR5-5600` (Zen 5). Dual-Rank puts roughly 2× the load on the memory controller — ~65–75% of chips pass `6000 MT/s`, while ~25–35% hit an IMC wall under `y-cruncher VT3`.
  - **Important (`EXPO I` vs `EXPO II`):** Both `EXPO I` and `EXPO II` default to the kit's full `6000 MT/s` clock (`EXPO II` uses the RAM manufacturer's SPD sub-timings instead of tighter board sub-timings). If Phase 0 fails at `6000 MT/s`, keep **`EXPO II` enabled** and **manually lower `DRAM Frequency` to `DDR5-5600` or `DDR5-5400`** (keeping `VSOC <= 1.25V`).
- **4-Stick Configurations (`4×16 GB` / `4×32 GB`):** AMD's official 4-DIMM spec drops to `DDR5-3600`. Virtually all 4-stick AM5 builds require manually lowering `DRAM Frequency` to `4800–5400 MT/s` instead of `6000 MT/s`.
- **Pair Memory Context Restore (MCR) & Power Down Enable (PDE):** Under your DRAM Timing Control menu, keep **Memory Context Restore** and **Power Down Enable** matched (**both `Enabled`** for fast boot, or **both `Disabled`** for maximum stability). Mismatched MCR/PDE on AM5 is a notorious cause of BSODs and wake hangs.

---

## 5. S3 Sleep Protection, BitLocker & Windows Pre-Flight

> [!WARNING]
> **AM5 S3 Sleep → Hang / Q-Code `00` Protection:**
> Many AM5 motherboards (particularly X670E and X870E boards) can fail the Windows S3 Sleep suspend/resume handshake and lock up (for example, Q-Code `00` requiring Clear CMOS) even at completely stock `CO = 0`.
> Keep Windows **AC System Sleep set to `Never` (`powercfg /change standby-timeout-ac 0`)** and use **Monitor Turn-Off** instead. Both `Start-OverclockFinder.ps1` and `Restore-SystemSettings.ps1` preserve `AC Sleep = Never` by default.

- **No AutoLogon Needed in v2 (`-ResumeOnly` Safe):** Crash-reboot recovery runs under `NT AUTHORITY\SYSTEM` at startup (`AtStartup`, 20-second delay) with **`-ResumeOnly`**. Your PC stays securely locked behind your Windows Hello PIN / Microsoft Account — you do **not** need to configure Windows AutoLogon or remove your login password, and rebooting when no run is actively `RUNNING` exits cleanly with zero side effects.
- **Restore on AC Power Loss / AC Back → `Power On` (Unattended Overnight/FullWeek Tip):** On any AM5 motherboard (**ASUS** `Advanced → APM Configuration → Restore AC Power Loss`, **MSI** `Settings → Advanced → Power Management Setup → Restore after AC Power Loss`, **Gigabyte** `Settings → Platform Power → AC Back`, **ASRock** `Advanced → ACPI Configuration → Restore on AC/Power Loss`, or **Biostar/OEM** `Power Management / ACPI`), setting this to **`Power On`** (or **`Always On`**) ensures the PC automatically powers itself back on if an aggressive undervolt triggers a full power-off instead of a warm reset, allowing `Undervolty-Resume` to recover unattended.
- **Rapid-Reboot WinRE & UEFI Boot-Guard Protection (v2.6.0):** Whenever 2 or more hard crashes occur within a rolling 10-minute window, Undervolty automatically enters a **90-second safe `CO = 0` cooldown** before launching the next test. This prevents back-to-back unexpected resets from tripping Windows `bootstat.dat` (Automatic Repair / WinRE) or motherboard UEFI boot-guard counters on any vendor. `Test-SystemDoctor.ps1` also includes a strictly read-only **Windows Boot Recovery Policy** check inspecting `AutoReboot` and `bcdedit /enum "{current}"` (with optional reversible `bootstatuspolicy IgnoreAllFailures` guidance for multi-hour unattended runs).
- **`.NET 10 SDK` Requirement:** When cloning from GitHub source, Setup uses `.NET 10 SDK` (`winget install --id Microsoft.DotNet.SDK.10 -e`) + `git` to build `bin\SmuCtl\SmuCtl.exe` automatically; if a prebuilt `bin\SmuCtl\SmuCtl.exe` is already present, Setup reuses it without requiring an SDK.
- **BitLocker Pre-Boot PIN Check:** If your OS drive uses BitLocker with a **TPM + Pre-Boot PIN** prompt before Windows loads, pause BitLocker protection temporarily (`Suspend-BitLocker -MountPoint "C:" -RebootCount 0` in elevated PowerShell) for unattended runs (`Overnight` / `FullWeek`), otherwise a crash reboot will wait at the pre-boot PIN screen. Standard TPM-only BitLocker (no pre-boot PIN) resumes unattended automatically.
- **Close Conflicting OC Software:** Before starting, exit **AMD Ryzen Master**, **ASUS AI Suite 3 / Armoury Crate tuning**, **MSI Center**, **Gigabyte Control Center**, **CoreCycler**, and **Hydra** so nothing overwrites SMU registers mid-test. (`Test-SystemDoctor.ps1` checks for these automatically!)
- **Fan Curve Sanity Check:** Verify your CPU cooler fan curve ramps smoothly to 90–100% by `80–85°C` so discovery measures silicon headroom rather than an overly quiet fan curve.

---

## 6. Save, Reboot & Verify in Windows

1. Press **`F10`** to Save & Exit BIOS.
2. Double-click **`Run-Undervolty.bat`** and pick your tuning speed directly — **`1) Express`** (~25–35 min on 6C–8C; ~50–70 min on 12C–16C), **`2) Standard`** (~1.8–2.5 hrs, recommended), **`3) Overnight`**, or **`4) FullWeek`**. On your first run, Undervolty **automatically installs PawnIO, builds `SmuCtl.exe`, stages stress tools, configures crash recovery, and opens the Live Web Dashboard (`http://localhost:8484` + same-LAN phone link `http://<LAN-IP>:8484`)**.
3. You can also press **`D`** anytime to run the 11-point AM5 System Health Check, or **`W`** to open the Live Web Dashboard.
4. After completion:
   - **Standard AM5 Boards:** Follow the vendor-tailored BIOS table in **`reports\FINAL_REPORT.md`** to enter your permanent per-core Curve Optimizer values in BIOS, then press **`R`** (`Restore-SystemSettings.ps1`) to clean up.
   - **A620 / Locked OEM Boards:** Press **`B`** (`Install-BootOverclock.ps1 -Install`) to auto-apply your verified per-core CO silently at boot with a 3-minute anti-bootloop guard, then run `Restore-SystemSettings.ps1 -KeepSmuProfile`.

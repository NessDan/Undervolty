# BIOS Pre-Flight Checklist — ASUS ROG STRIX X870E-E GAMING WIFI + Ryzen 5 8400F

Complete this **5-minute one-time BIOS check** before starting the 7-day unattended overclock run.

> **Why BIOS prep matters on AMD AM5 (Phoenix / Ryzen 5 8400F):**
> 1. **Boost Clock Override (`+200 MHz`)** raises the SMU's boot-time FMax ceiling from `4750 MHz` to `4950 MHz`. It must be enabled in BIOS once at boot; `SmuCtl` can then sweep/tune downward from that ceiling if thermals require it.
> 2. **BIOS Curve Optimizer MUST be `0` / `Disabled` during discovery!** Keeping BIOS CO at `0` guarantees that whenever an aggressive Windows SMU offset triggers a hard crash/reboot, the motherboard reboots cleanly to safe stock voltages (`CO = 0`) instead of bootlooping.

---

## Detected Hardware on This System

| Component | Detected Value |
|---|---|
| **CPU** | AMD Ryzen 5 8400F (6C / 12T, Zen 4 Phoenix, CPUID `0x00A70F52`) |
| **Motherboard** | ASUS ROG STRIX X870E-E GAMING WIFI |
| **BIOS Version** | `2503` (2026-09-17) |
| **Memory** | 2 × 32 GB G.Skill `F5-6000J3040G32G` (currently running at **4800 MT/s** JEDEC!) |
| **GPU** | NVIDIA GeForce RTX 5080 |

---

## Step-by-Step BIOS Settings (Press `Del` / `F2` at Boot -> `F7` Advanced Mode)

### 1. Memory Profile (IMPORTANT!)
Your G.Skill kit is rated for **DDR5-6000 CL30**, but is currently running at **4800 MT/s**.
- **If you intend to run EXPO 6000 MT/s daily**, enable **Ai Overclock Tuner = `EXPO I`** (or `EXPO II`) **BEFORE** running the 7-day CPU tuner!
- *Why?* Faster memory reduces CPU memory stalls, which increases core IPC, current draw, and FCLK/IMC noise — an undervolt tuned at 4800 MT/s can become unstable once you turn EXPO on later.
- **ASUS X870E-E DDR5 Context Pairing:** Under **Ai Tweaker → DRAM Timing Control**, keep **Memory Context Restore** and **Power Down Enable** matched (**both `Enabled`** or **both `Disabled`**). Mismatched MCR/PDE on AM5 is a well-known cause of BSODs and sleep/wake Q-Code `00` hangs.
- *(Note: If you enable EXPO now, verify quick RAM stability for 10 minutes with y-cruncher VT3 at CO=0 so you aren't chasing RAM instability while tuning CPU CO.)*

> [!WARNING]
> **ASUS ROG STRIX X870E-E S3 Sleep → Q-Code `00` Protection:**
> AM5 / ASUS X870E boards can fail the S3 Sleep suspend/resume handshake and lock on **Q-Code `00`** (requiring Clear CMOS) even at stock `CO = 0`. Keep Windows **AC System Sleep set to `Never` (`powercfg /change standby-timeout-ac 0`)** permanently on this board — use Monitor Turn-Off only. Both `Start-OverclockFinder.ps1` (via Win32 `SetThreadExecutionState` + `powercfg`) and `Restore-SystemSettings.ps1` now keep AC Sleep disabled by default.

### 2. Precision Boost Overdrive (PBO2)
Navigate to **Ai Tweaker → Precision Boost Overdrive** *(avoid setting conflicting values in both `Ai Tweaker` and `Advanced → AMD Overclocking` — use `Ai Tweaker` and leave the AMD Overclocking duplicate on `Auto`)*:

| Setting | Value for Discovery Week | Why |
|---|---|---|
| **Precision Boost Overdrive** | `Manual` or `Advanced` | Unlocks PBO limits & boost override |
| **PBO Limits** | `Motherboard` | Lets `SmuCtl` sweep Stock (`88W`) through Uncapped (`160W`) cleanly |
| **Precision Boost Overdrive Scalar Ctrl** | `Auto` (1x) | Safest for silicon longevity; higher scalar pushes extra voltage/heat |
| **CPU Boost Clock Override** | `Enabled (Positive)` | Raises single/multi boost ceiling |
| **Max CPU Boost Clock Override (+)** | `200 MHz` | Raises 8400F FMax ceiling from 4750 MHz → **4950 MHz** |
| **Platform Thermal Throttle Ctrl** | `Auto` (or `Manual` → `92`) | Hardware safety backstop matching our 92°C software watchdog |
| **Curve Optimizer** | **`Disabled`** (or `All Cores = 0`) | **CRITICAL:** Ensures hard crashes always reboot cleanly to safe voltage |

### 3. Idle & C-State Stability Settings (Catch Sneaky Idle Crashes!)
Navigate to **Advanced → AMD CBS → CPU Common Options**:
- **Global C-state Control**: `Enabled` *(MUST be Enabled so our Phase 4–6 transient & idle tests catch low-voltage C6 sleep/wake crashes!)*
- **Power Supply Idle Control**: `Auto` (or `Typical Current Idle` only if your PSU ever trips at very low load)

### 4. Fan Curve Sanity Check
- Open **Q-Fan Control (`F6`)** and ensure your CPU cooler fan ramps cleanly to 90–100% by `80–85°C` so the 7-day run measures true silicon headroom rather than a silent fan curve bottleneck.

### 5. Save & Exit (`F10`)
Once back in Windows:
1. Double-click **`Run-UndervoltFinder.bat`** → Option **`1`** (One-Time Setup & Hardware Self-Test).
2. Confirm **`SmuCtl.exe selftest --safe-write`** reports `"ok": true` (verifies PawnIO driver, Phoenix 8400F core fuse map, and live CO read/write/restore roundtrip).
3. Option **`2`** to enable encrypted Sysinternals **AutoLogon** for unattended crash recovery.
4. Option **`3`** to launch the **Full 7-Day Run** (or Option **`4`** for a 2–4 hour `Quick` validation run first!).
5. Need to switch back to your main Windows account mid-week? Use Option **`6`** (**Pause AutoLogon ONLY** — keeps the Resume Scheduled Task and Sleep protection intact).
6. After the run finishes, follow **`reports\FINAL_REPORT.md`** Section 4 to enter your permanent per-core CO values directly into BIOS, then run Option **`9`** (`Restore-SystemSettings.ps1`) to remove the startup task, disable AutoLogon, and unpause Windows Update.

# Undervolty USB — Layer-0 AMD AM5 RAM-Boot Tuning Appliance

**Undervolty USB** is a ~45 MB bootable RAM-resident Linux x86-64 appliance + custom Ring-0 kernel module (`undervolty_smu.ko`) for discovering and validating per-core Curve Optimizer (CO) and Zen 5 Curve Shaper limits on AMD AM5 processors (Ryzen 7000 / 8000 / 9000, single- & dual-CCD, X3D & non-X3D).

## Why Boot From Undervolty USB?

- **100% Zero Windows SSD Risk (`modprobe.blacklist=nvme`):** The entire OS runs in RAM (`initramfs`/`tmpfs`), explicitly blacklists the Linux `nvme` driver, and **never mounts any internal Windows NVMe/SATA drive**. Hard crashes during undervolt discovery can never corrupt NTFS or trigger Windows `WinRE` Automatic Repair loops.
- **Full `+200 MHz` PBO Boost (`5,950 MHz` on `9950X3D`, plus async `BCLK2`):** Uses mainline Linux 6.14+ / 7.0+ HWE `amd_pstate=active` (`amd-pstate-epp` with `performance` EPP & CPPC preferred-core rankings), deterministic `amd_3d_vcache` (`amd_x3d_mode`) mode control, per-core `3.8 GHz` soft-landing frequency clamping during negative SMU CO transitions, and `irqaffinity=0` / `nohz_full=1-N` / `rcu_nocbs=1-N` tickless isolation so OS/TUI/HTTP threads, IRQs, and RCU callbacks stay on housekeeping CPU `0` while all-core `mprime` / `y-cruncher` load-balance across 100% of cores and single-core boosts hit peak clocks without OS jitter.
- **9950X3D-Hardened Tuning Methodology (Full Parity with Windows Undervolty):**
  - **Pre-Flight BIOS & Rig Readiness Wizard (`IDLE` Boot Screen):** Verifies stock `CO = 0` / `CS = 0` baseline, DDR5 EXPO/XMP readiness, PBO `+200 MHz` Boost Override + vendor BIOS path, UEFI `Core Watchdog Timer = 2.68s`, and opt-in Silicon Lottery Auto-Rank before you start — and strictly auto-skips during crash-recovery `AUTO_RESUMING` boots.
  - **CPPC-Aware Decelerating Phase 2 + Inline Micro-Stretch Gate + C0 Warm-Handoff Bridge:** Identifies the top-2 CPPC preferred cores per CCD and steps gently (`-3` down to `-12`, then `-2`) while stepping non-preferred cores (`-5` down to `-15`, `-3` down to `-27`, then `-2`), sampling Ring-0 `stretchPpm` (`< 0.05%`) and `IRPERF/APERF` (`ipcMilli` drop `>= 0.7%` vs `CO=0` baseline) inline to stop before voltage cliffs. A parent-bound `uv-hwctl hold-c0 --max-sec 0` warm-handoff bridge keeps the tested core awake in C0 across `isolate_co → y-cruncher (24-ZN5 ~ Komari / BKT-second) → mprime → reset_co` handoffs (pausing cleanly while stressers execute and around intentional `MWAITX`/cliff-drop tests) so process spawns never create accidental VRM undershoot cliffs.
  - **Phase 5 Per-CCD Subset Sweeps + Reboot-Persistent Binary Bisect & Cool-First 1T A/B:** Isolates `CCD 1` and `CCD 0` independently before full all-core validation, persists binary bisect state (`CCD → 4 → 2 → 1` core) across hard crashes replaying the exact failing subtest (`:BKT` / `:VT3`), and runs Cool-First 1T A/B on the top-CPPC boost core (plus tied-#1 / deepest-tuned secondary candidates) before hot all-core load.
  - **Zen 5 Curve Shaper Medium-Frequency Polish + Dual Per-Core & Phase 5 Ceiling Invariants:** Polishes **Band 0: Medium Frequency** (`med:0,val,val`) with cliff-drop transient pulses and folds unattributed all-core Phase 5 failures into `effectiveMaxNegMed` before clamping global **High** / **Max** bands strictly against every core's dual live-probe & post-backoff failure invariants (`failedOffsets` + `crashHistory`, absolute `-36` Dual-CCD / `-38` Single-CCD limits, `+200 MHz` PBO `Max` caps, and 0-yield quantization normalization). If Phase 6 soak hits instability while Curve Shaper is active, Undervolty resets Curve Shaper toward `0` first before relaxing per-core CO.
  - **Progressive Profile Deepening & Multi-BCLK V/F Shift Seeding:** Upgrade completed runs along `Express → Standard → Overnight → FullWeek` at matching BCLK (skipping Phases 0–3 directly into deeper validation) or seed cross-BCLK (`eCLK`) runs conservatively via the shared empirical `vf_demand_basis_co(bclk)` curve.
  - **Dual-CCD `+200 MHz` PBO Safety Buffer:** Automatically adds `+1` CO safety margin (`Express`/`Standard`: `+3`, `Overnight`/`FullWeek`: `+2`) on Dual-CCD non-7000X3D CPUs running `+200 MHz` PBO Boost Override (e.g., `9950X3D` @ `5,950 MHz`).
  - **Native Opt-In Silicon Lottery Leaderboard & Experimental GPU Lab:** Optionally upload anonymous completed results directly over Ethernet/Wi-Fi for a live global cohort rank (with automatic Windows `Undervolty.exe` sync fallback for offline runs), and probe PCI GPUs or export cross-ecosystem `.uvgpu.json` profiles directly to `UVDATA`.
- **Custom Ring-0 AM5 Kernel Module (`undervolty_smu.ko`):**
  - Direct AM5 `RSMU` & `MP1` SMU mailbox control (Zen 4 Raphael / Phoenix / Hawk Point, Zen 5 Granite Ridge / Strix / Krackan, per-core CO `-50..+50`, Zen 5 5×3 Curve Shaper, PBO PPT/TDC/EDC/FMax/Scalar, SMN `Tctl`/`CCD0`/`CCD1` thermals).
  - Interrupt-disabled (`local_irq_save`) `APERF`/`MPERF`/`TSC`/`IRPERF` micro-stretch sampling (`< 0.05%` / `500 ppm` precision).
  - Ring-0 `MONITORX`/`MWAITX` resonant VRM-droop & C-state burst sweeps (`20–200 µs`).
  - Direct Ring-0 AMD SMCA `#MC` / CMCI error-bank inspection (`LS`, `IF`, `L2`, `DE`, `EX`, `FP`, `L3`, `UMC`, `CS`, `PIE`, `SMU`) catching corrected/deferred silicon errors before a hard crash.
  - AMD `sp5100_tco` hardware watchdog supervision so hard freezes automatically reset & recover overnight.
- **~8–12s Crash-Reboot Recovery on USB (`UVDATA`):** Pre-commit crash markers are atomically `fsync`'d to the writable `UVDATA` USB partition before every SMU step. After an unexpected reboot, Undervolty boots straight back into RAM, blames the exact core/offset, backs off adaptively, and resumes automatically.
- **Seamless Return to UEFI BIOS & Windows Undervolty:**
  - Press **`[X]`** (or tap **Reboot to BIOS** on your phone) to set UEFI `OsIndications` and boot directly into UEFI BIOS.
  - Scan the on-screen **Phone BIOS Cheat-Sheet QR** (`/b?...`), copy the offline **`UV1:...`** transfer code, generate an opt-in **8-char Cloud Transfer Code**, or run `.\scripts\Import-UndervoltyUsb.ps1` in Windows to import the finished `.uvprofile.json` directly from the USB stick.

---

## Step-by-Step: How to Build, Flash, Boot & Run

### Step 1 — Prerequisites on Windows
1. **PowerShell 7+** (`pwsh`) and **WSL2 Ubuntu 24.04+** (`wsl --install -d Ubuntu` if not already installed).
2. A blank **USB flash drive** (1 GB or larger; **all existing data on that USB drive will be erased**).

### Step 2 — Build the Bootable ISO & Dual-Partition USB Image (1 Command)
From the repository root in PowerShell 7:

```powershell
# First time (installs Linux 6.14+/7.0+ HWE kernel/headers, ISO tools, and QEMU inside WSL2 Ubuntu):
.\scripts\Build-UndervoltyUsb.ps1 -InstallDeps

# Optional: include targeted AM5 Wi-Fi 6E/7 firmware blobs (MT7925/Intel/Qualcomm/Realtek),
# bundle local Linux y-cruncher/mprime binaries, build the RAM-loadable Linux NVIDIA GPU Runtime Pack (gpu-runtime.sqfs),
# and run the automated OVMF UEFI + QEMU verification:
.\scripts\Build-UndervoltyUsb.ps1 -InstallDeps -IncludeWifiFirmware -IncludeGpuRuntime -BundleStressers -RunQemuTest
.\scripts\Build-UndervoltyUsb.ps1 -StressersDir "C:\path\to\linux-stressers" -RunQemuTest
```

Outputs are written to `usb-os\dist\`:
- `undervolty-usb-x86_64.iso` (~80 MB Hybrid UEFI + Legacy BIOS RAM-boot ISO)
- `undervolty-usb-x86_64.img` (~200 MB Dual-Partition GPT UEFI USB image with `UVBOOT` + writable `UVDATA`)
- `usb-boot-files\` (standalone UEFI boot payload used by `New-UndervoltyUsb.ps1`)
- `gpu-runtime.sqfs` (optional RAM-loadable SquashFS pack built with `-IncludeGpuRuntime`: `nvidia-open` kernel modules matching target Linux 7.0 kernel, GSP firmware, `libnvidia-ml.so.1`, `libcuda.so.1` + PTX JIT, and Vulkan 1.4 ICD + RT Core libs; stored on `UVDATA:\undervolty\gpu-runtime.sqfs` so `UVBOOT` stays under 256 MB)
- `SHA256SUMS.txt`

### Step 3 — Create Your Bootable Undervolty USB Stick

#### Option A: Built-in 1-Click Windows Creator (Recommended — No Rufus Needed!)
Open an **Administrator** PowerShell 7 window:

```powershell
# 1. List eligible removable USB sticks (internal NVMe/SATA drives are strictly excluded):
.\scripts\New-UndervoltyUsb.ps1 -ListDrives

# 2. Preview safely with -WhatIf, then flash (replace 2 with your USB DiskNumber):
.\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2 -WhatIf
.\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2

# Optional: pre-seed Wi-Fi so the Phone Control Center comes online automatically on boot:
.\scripts\New-UndervoltyUsb.ps1 -DiskNumber 2 -WifiSsid "MyWiFi" -WifiPassword "MyPassword"
```

This creates two partitions on the USB stick:
- `UVBOOT` (hidden 256 MB FAT32 UEFI System Partition)
- `UVDATA` (visible FAT32 drive in Windows Explorer where `undervolty\profiles\`, `exports\`, `reports\`, and `tools\` live!)

#### Option B: Rufus / balenaEtcher / Ventoy
- **balenaEtcher / Rufus (`.img` / DD Image mode ONLY):** Flash `usb-os\dist\undervolty-usb-x86_64.img` directly (or choose **Write in DD Image mode** if Rufus prompts) to get both `UVBOOT` and writable `UVDATA` automatically with our `--disable-shim-lock` EFI bootloader intact.
  - **Important for Rufus users:** Do **not** flash the `.iso` in Rufus's default *ISO Image mode* — Rufus can rewrite the EFI bootloader with a shim-locked GRUB build that fails with `error: shim_lock protocol not found.` Always flash `undervolty-usb-x86_64.img` (or use `New-UndervoltyUsb.ps1` above).
- **Ventoy:** Copy `undervolty-usb-x86_64.iso` onto your Ventoy USB drive (Undervolty will automatically persist to a writable FAT32/exFAT USB partition).

#### Optional: Adding Native Linux `y-cruncher`, `mprime`, or Extra Wi-Fi Firmware
- **Stressers:** Undervolty USB ships with its own compiled native C AVX/FMA checksummed benchmark, Ring-0 `MONITORX`/`MWAITX` resonant droop sweeper, and cliff-drop stresser out of the box. For maximum AM5 stress coverage, extract official Linux x64 `y-cruncher` (including its `Binaries/24-ZN5 ~ Komari` for Zen 5, `Binaries/22-ZN4 ~ Kizuna` for Zen 4, and `Binaries/19-ZN2 ~ Kagari` profiles) and/or `mprime` into `UVDATA:\undervolty\tools\` (or build with `-StressersDir <path>` / `-BundleStressers`). Undervolty auto-discovers them, auto-selects `24-ZN5 ~ Komari` on Zen 5 with `BKT`-second subtest ordering (`VT3`, `BKT`, `N63`, `BBP`), generates official `stress_run.cfg` / `prime.txt` configs, and pins them cleanly to each tested core.
- **Wi-Fi Firmware:** Wired Ethernet (Realtek 2.5G/5G, Intel I225/I226, Aquantia 10GbE, USB-C Ethernet) works out of the box. For onboard AM5 Wi-Fi 6E/7 without Ethernet, either build with `-IncludeWifiFirmware` or drop matching Linux firmware files into `UVDATA:\undervolty\firmware\` (staged into `/lib/firmware/` automatically on boot).

### Step 4 — BIOS Prep & Booting From USB
1. **Disable Secure Boot enforcement temporarily** in UEFI BIOS (required so Linux does not enter `integrity` kernel lockdown and block the locally compiled `undervolty_smu.ko` Ring-0 driver — no Windows Secure Boot keys need to be deleted!):
   - **ASUS AM5 (ROG / TUF / ProArt / Prime):** Press `Del` or `F2` → `F7` (Advanced Mode) → **`Boot`** → **`Secure Boot`** → **`OS Type`** = **`Other OS`** → `F10` Save & Exit. *(Your Windows Secure Boot keys stay intact — simply switch `OS Type` back to `Windows UEFI mode` when done!)*
   - **MSI / Gigabyte / ASRock:** Enter BIOS → `Security` or `Boot` → **`Secure Boot`** = **`Disabled`** → `F10` Save & Exit (re-enable afterward).
   - *(If Secure Boot is accidentally left active, Undervolty USB still boots and shows a clear red Kernel Lockdown banner in both the TUI and Phone Web UI pointing straight to these steps.)*
2. Recommended AM5 BIOS starting settings (same as Windows Undervolty):
   - **EXPO:** Enabled (1:1 `UCLK = MEMCLK`, `VDDCR_SOC <= 1.25V`)
   - **PBO:** Enabled / Motherboard limits + **`+200 MHz`** Boost Clock Override (non-7000X3D)
   - **Curve Optimizer:** `0` / Disabled (clean starting baseline)
   - **Core Watchdog Timer (Recommended Unattended Guard):** `Advanced` → `AMD CBS` → `CPU Common Options` → `Core Watchdog` → `Enabled` (`~2.68s`) — zero normal-operation overhead; turns rare deep-CO hangs into automatic clean resets (see `docs/SILICON_FINDINGS.md` Sections 5 & 12)
   - **Dual-CCD X3D (`7900X3D` / `7950X3D` / `9900X3D` / `9950X3D`):** CPPC Dynamic Preferred Cores = `Auto` (or `Driver`)
3. Reboot and press your motherboard's **UEFI Boot Menu** key:
   - **ASUS:** `F8` | **MSI:** `F11` | **Gigabyte:** `F12` | **ASRock:** `F11`
4. Select **`UEFI: <Your USB Drive>`** and press Enter on the default GRUB entry (*Undervolty USB — AM5 Layer-0 Tuning Appliance*).
5. In ~8–12 seconds, the live Monitor TUI appears on screen and the Mobile Control Center starts on port **`8484`**.

### Step 5 — Controlling Your Run (Monitor TUI or Phone!)
- **On Your PC Monitor (TUI Hotkeys):**
  - `[S]` Start Fresh tuning run using the selected profile (`[M]` cycles `Express` / `Standard` / `Overnight` / `FullWeek`)
  - `[P]` Pause / Resume (shared lock with Phone Web UI; resets SMU safely to `CO = 0` whenever paused)
  - `[R]` Pre-Flight DDR5/EXPO/IMC Stability Gate only
  - `[B]` A/B Stock `CO=0` vs Tuned Benchmark Summary
  - `[W]` Interactive Wi-Fi Scanner & Connect (select SSID by number, hidden password entry; wired Ethernet auto-connects via DHCP)
  - `[Q]` Full-Screen Scannable QR Codes (Live Phone Control Center + Phone BIOS Cheat-Sheet)
  - `[U]` Generate Opt-In 8-Char Cloud Transfer Code (`XXXX-XXXX`)
  - `[0]` Emergency SMU Reset (`CO = 0` on all cores)
  - `[X]` then `[Y]` **Reboot Directly into UEFI BIOS** (sets EFI `OsIndications` so you land straight in BIOS!)
- **On Your Phone (Same LAN / Wi-Fi):**
  - Press `[Q]` on the PC screen and scan the QR code (or open `http://<LAN_IP>:8484`).
  - Review the **Pre-Flight BIOS & Rig Readiness Wizard** on the `IDLE` screen, pick a profile (or seed from a completed CPU profile for Progressive Deepening / Multi-BCLK V/F Shift), toggle optional Silicon Lottery Auto-Rank, or expand the Experimental GPU Lab panel.
  - Monitor live `Tctl`/`CCD0`/`CCD1` temps, per-core CO, Ring-0 micro-stretch %, SMCA error count, and pause/resume/export from your phone.

### Step 6 — Bring Your Verified Profile Back to BIOS or Windows Undervolty
When the run completes, all results are atomically saved on `UVDATA:\undervolty\`:
1. **Option 1 — Permanent UEFI BIOS Entry (No Windows App Needed — Works on Any OS):**
   - Ideal for Linux, SteamOS, or BIOS-only Windows setups. Scan the **Phone BIOS Cheat-Sheet QR** (`[Q]` on monitor, or `/?view=bios` on your phone), then press **`[X]`** (or tap **Reboot to BIOS**) to land straight in UEFI BIOS and enter each core's verified offset once.
   - Full text & HTML copies are also saved in `UVDATA:\undervolty\reports\BIOS_CHEAT_SHEET.txt`, `FINAL_REPORT.md`, and `dashboard.html`.
2. **Option 2 — Windows Undervolty App (1-Click Software Apply, GPU Lab Import & Cloud Lottery):**
   - Boot back into Windows with your Undervolty USB still plugged in: **`Undervolty.exe`** auto-detects the USB stick for 1-click import of both CPU profiles (`.uvprofile.json`) and any Experimental GPU Lab profiles (`.uvgpu.json` into `<DataRoot>\profiles\gpu\`), and automatically syncs offline USB runs to the live Silicon Lottery leaderboard when telemetry opt-in is enabled.
   - Or run the CLI importer directly:
     ```powershell
     .\scripts\Import-UndervoltyUsb.ps1 -Activate
     ```
   - You can also copy the offline **`UV1:...`** transfer code from `UVDATA:\undervolty\exports\transfer_code.txt` (or the 8-char Cloud Transfer Code) into Windows Undervolty's Profile Vault.

---

## Appliance Workflows & New Capabilities

### 1. Pre-Flight BIOS & Rig Readiness Wizard (`IDLE` Screen)
Before launching a new tuning run, the `IDLE` screen in both the Phone Web UI (`http://<LAN_IP>:8484`) and the `tty1` Monitor TUI presents a structured **Pre-Flight BIOS & Rig Readiness** checklist built from live hardware telemetry:
1. **Stock Curve Baseline (`CO = 0`, `CS = 0`):** Confirms clean zero initial Curve Optimizer and Zen 5 Curve Shaper registers at boot, warning immediately if non-zero BIOS offsets are already active.
2. **DDR5 EXPO / XMP Enabled:** Reminds you to enable EXPO I / XMP before Phase 0 so memory and IMC validation tests real daily settings.
3. **PBO & `+200 MHz` Boost Override:** Displays active FMax / PPT readings alongside your motherboard vendor's exact BIOS navigation path.
4. **UEFI `Core Watchdog Timer = 2.68s` (Recommended Unattended Guard):** Displays the AGESA path (`Advanced → AMD CBS → CPU Common Options → Core Watchdog → 2.68s`) so rare deep-CO freezes reset cleanly in `~2.68s` instead of hanging overnight.
5. **Anonymous Silicon Lottery Leaderboard Auto-Rank:** Interactive opt-in toggle (`Auto-rank my CPU globally when Wi-Fi is connected`) saved to `UVDATA:\undervolty\state\telemetry_consent.json`.

> **Unattended Crash-Recovery Auto-Skip Guarantee:** The Pre-Flight Wizard is rendered **only on `IDLE`**. Whenever Undervolty USB boots into crash-recovery `AUTO_RESUMING` (active `precommit_marker.json`), `RUNNING`, `PAUSED`, `LOCKDOWN`, `RO_USB`, or `ABORTED_*`, the wizard is strictly skipped so overnight recovery loops resume unattended without ever pausing for confirmation.

### 2. Native Opt-In Silicon Lottery Leaderboard Upload & Live Global Rank
Undervolty USB supports native anonymous leaderboard uploads directly over Ethernet or Wi-Fi — no Windows host required:
- **Explicit Opt-In & Transparency:** Controlled from the `IDLE` Pre-Flight Wizard or Phone Web UI (`/api/telemetry/consent` and `/api/telemetry/sync`), persisted in `UVDATA:\undervolty\state\telemetry_consent.json`. Before sending, an inspectable copy of the exact anonymized payload is saved to `UVDATA:\undervolty\state\telemetry_last_payload.json`.
- **Hardware-Anchored Anonymous Identity:** Computes a deterministic 32-hex `chipHash` locally (`SHA256("Undervolty-SiliconLottery-v1|" + dmi_uuid_or_board_serial + "|" + cpuid + "|" + cpuName)[:32]` using `/sys/class/dmi/id/product_uuid` or `board_serial`), stripping all raw UUIDs, serial numbers, hostnames, and filesystem paths prior to upload.
- **Automatic Live Rank Upgrade:** When opted in and online, Undervolty automatically submits completed runs (`POST /api/v1/telemetry`) at the end of Phase 7 (`COMPLETED`) and standalone A/B Bench, updating `state.json` and `.uvprofile.json` from `Offline AM5 Prior` (`"offline-am5-prior"`) to **`Live Global Cohort (N chips)`** (`"live-d1-cohort"`) with exact global percentile, top %, and tier on the `COMPLETED` screen.
- **Offline USB Sync Fallback:** If a run finishes with no network connected, USB records the local `Offline AM5 Prior` estimate. You can either connect Wi-Fi later on USB and sync, or simply boot into Windows with the USB plugged in — `Undervolty.exe` (when opted in) and `.\scripts\Import-UndervoltyUsb.ps1` automatically upload the imported USB profile and write the live global cohort rank back into your saved profile.

### 3. Progressive Profile Deepening & Multi-BCLK V/F Shift Seeding
Undervolty USB automatically scans `UVDATA:\undervolty\profiles\*.uvprofile.json` for completed profiles matching your live CPU (`cpuid`, `cpuName`, `physicalCores`) and surfaces a seed selector right in the `IDLE` launch controls (`/api/start` `seedProfileId` + `seedMode`, and in the Monitor TUI):
- **Progressive Profile Deepening (`seedMode = "deepen"`):** Promote a completed tune along **`Express → Standard → Overnight → FullWeek`** at the same BCLK (`|live_bclk - seed_bclk| <= 0.5 MHz`). Seeds per-core `roughLimit`, `perfKnee`, `deepIsolatedLimit`, and `combinedCandidate` from the shallower run, records `upgradedFromProfile`, and **skips Phases 0–3** directly into Phase 4 / 5 / 6 deeper soak and validation.
- **Multi-BCLK V/F Shift Seeding (`seedMode = "bclk_shift"`):** When external clock-generator `BCLK2` (`eCLK`) changes by `> 0.5 MHz` relative to a saved profile (for example, stepping from `100.0 MHz` to `103.0 MHz`), Undervolty computes the empirical V/F demand offset via:
  ```text
  vf_demand_basis_co(bclk) = 8.0 * (bclk - 100.0) + 0.45 * max(0, bclk - 102.5)^2
  ```
  and shifts Phase 2 starting seeds conservatively by `round(vf_demand_basis_co(live_bclk) - vf_demand_basis_co(seed_bclk))` (clamped to `[coMin, 0]`), converging rapidly at the new BCLK without redundant early crashes.

### 4. Automated 5-Phase GPU Undervolt Finder & Multi-Engine Stress Lab (`undervolty_gpu_orchestrator.py` + `uv-gpustress`)
Undervolty USB includes a full 5-phase GPU Undervolt Finder with feature parity with Windows Undervolty — controlled from both the Phone Web UI (`/api/gpu/status`, `/api/gpu/start`, `/api/gpu/stop`, `/api/gpu/reset`, `/api/gpu/stress`, `/api/gpu/export`) and the `tty1` Monitor TUI (`[G]`):
- **Native Multi-Engine Stress Binary (`usb-os/tools/uv-gpustress.c` -> `/usr/local/bin/uv-gpustress`, `-Werror`):**
  - **CUDA PTX Compute & Tensor Cores (`libcuda.so.1`):** Runs FP32 FMA + INT32 ALU + `sm_80+` Hardware Tensor Core (`mma.sync.aligned.m16n8k16`) with bit-exact 64-bit FNV-1a checksum verification (automatic `sm_75` fallback).
  - **GDDR7 / VRAM Bandwidth-Knee & Bitflip Engine:** Allocates two 192 MB buffers (`384 MB` working set > RTX 5080 64 MB L2 cache), runs `>= 180 ms` warmup, measures **5 × 19.3 GB bursts** with CUDA hardware events (`cuEventElapsedTime`, 75th percentile), and verifies a full-buffer FNV-1a checksum to catch silent bitflips and ECC-retry throttling.
  - **Vulkan 1.2 Headless Offscreen 3D Rasterizer (`libvulkan.so.1`):** Renders a 224-iteration transcendental fractal fragment shader onto an offscreen `1536×1536` `R8G8B8A8_UNORM` target (zero X11/Wayland needed — exact Linux equivalent of Windows D3D11) with bounded fence hang detection.
  - **Vulkan 1.2 Hardware RT Core BVH Traversal (`VK_KHR_ray_query` + `VK_KHR_acceleration_structure`):** Builds a 4-layer 8,192-triangle BLAS+TLAS and traces `524,288` rays/dispatch with deterministic 64-bit FNV-1a hit verification.
  - **Vulkan Compute Fallback:** Automatic SPIR-V FMA+INT32 and VRAM bandwidth/checksum engines for AMD `amdgpu` / Vulkan-only GPUs.
- **5-Phase Automated Discovery (`SweetSpot` / `Quiet` / `MaxFps` × `Quick` / `Standard` / `Overnight`):**
  - **Phase 0:** Stock `0 / 0` warm baseline & deterministic reference checksum capture.
  - **Phase 1:** Decelerating Core V/F curve sweep (`+45 → +30 → +15 MHz`) with out-of-process worker isolation, Linux `NVRM: Xid` / `amdgpu` fault detection, NVML session refresh, and USB `fsync`'d `gpu_precommit_guard.json` reboot safety.
  - **Phase 2:** `P8 Idle ↔ P0 100%` transient cliff-drop gate (`450–650 ms` sharp valleys + `1800 ms` deep P-state valleys every 3rd pulse).
  - **Phase 3:** GDDR7 memory bandwidth-knee sweep (`+250 MHz` steps at uncapped stock Core) with **3 spaced re-probes (`900 ms` apart)** rejecting transient dips while stopping reliably on confirmed ECC-retry throttling or checksum errors.
  - **Phase 4:** Applies `-15 MHz Core / -250 MHz Mem` safety margin, releases GPU contexts cleanly before locking combined clocks, respawns a fresh post-apply worker, runs combined steady + transient + GDDR7 soak & final Stock-vs-Tuned A/B (Core-only `-15 MHz` backoff on pure non-XID math/stretch failures), and exports schemaVersion 1 `.uvgpu.json` + `GPU_REPORT.md` to `UVDATA`.
- **RAM-Loadable Linux GPU Runtime Pack (`gpu-runtime.sqfs`):**
  - Build with `.\scripts\Build-UndervoltyUsb.ps1 -IncludeGpuRuntime` and update an existing USB stick non-destructively via `.\scripts\New-UndervoltyUsb.ps1 -DiskNumber <N> -UpdateBootOnly -SyncGpuRuntime`.
  - At boot, `init` copies `UVDATA:\undervolty\gpu-runtime.sqfs` into RAM (`/run/gpu-stage`) before loop-mounting at `/opt/undervolty/gpu-runtime` (zero open FDs on `UVDATA`, preserving clean read-only USB quiesce on reboot!), loads `nvidia.ko` / `nvidia-uvm.ko` / `nvidia-modeset.ko` / `nvidia-drm.ko` + GSP firmware, creates `/dev/nvidia*` nodes, and activates NVML + CUDA + Vulkan 3D/RT automatically.
- **USB-to-Windows `.uvgpu.json` Import Workflow:**
  1. Completed USB GPU Finder runs (or manual profiles crafted in the GPU Lab) save directly to `UVDATA:\undervolty\profiles\<slug>.uvgpu.json` (`schemaVersion: 1`, `sourcePlatform: "UndervoltyUSB-Linux"`).
  2. Boot into Windows with the USB stick plugged in — `Undervolty.exe` or `.\scripts\Import-UndervoltyUsb.ps1` (supports both combined CPU+GPU and GPU-only USB sticks!) imports all `*.uvgpu.json` files into `<DataRoot>\profiles\gpu\`.
  3. Inspect, compare, dry-run, or activate via Windows Undervolty GPU tab / Smart Auto-Pilot / `scripts/lib/GpuTuner.ps1`.

---

## Automated Verification & Developer Tests

```powershell
# 1. Cross-ecosystem Python <-> PowerShell UV1, ProfileVault import, Cloud BIOS URL & safety tests:
.\tests\Test-UndervoltyUsb.ps1

# 2. Full WSL2 kernel module build + ISO/IMG build + Headless QEMU x86-64 boot & NVMe-safety test:
.\tests\Test-UndervoltyUsb.ps1 -IncludeWslBuildAndQemu
```

## Repository Layout (`usb-os/`)

| Path | Purpose |
|---|---|
| `usb-os/kmod/undervolty_smu.c` & `undervolty_smu_uapi.h` | Ring-0 Linux kernel module (`RSMU`/`MP1` SMU, IRQ-off `APERF/MPERF/TSC` micro-stretch, `MONITORX/MWAITX` sweep, AMD SMCA `#MC` inspector) |
| `usb-os/tools/uv-hwctl.c` | Native C CPU hardware controller (`-Werror`), soft-landing frequency clamp, `amd_3d_vcache` + `amd-pstate-epp` tuner, native bench & cliff pulse |
| `usb-os/tools/uv-gpustress.c` & `uv_gpu_shaders.h` | Native C multi-engine GPU stress worker (`-Werror`): CUDA PTX FP32/INT32 + sm_80+ Tensor Cores, 384 MB GDDR7 hardware-event bandwidth + FNV-1a checksum, Vulkan 1.2 headless 3D rasterizer, Vulkan RT Core BVH traversal, & Vulkan compute fallback |
| `usb-os/app/undervolty_orchestrator.py` | Crash-resilient 8-phase AM5 discovery & validation orchestrator with USB `fsync` pre-commit markers, Phase 5/6 bisect, Progressive Deepening & Multi-BCLK V/F seeding |
| `usb-os/app/undervolty_gpu_orchestrator.py` | Automated 5-phase GPU Undervolt Finder (`SweetSpot`/`Quiet`/`MaxFps`), out-of-process `uv-gpustress` client, XID fault recovery, Phase 3 3× dip confirmation, Phase 4 Core-only math backoff, & `.uvgpu.json` / `GPU_REPORT.md` export |
| `usb-os/app/undervolty_web.py` | Mobile-first LAN/Wi-Fi HTTP Control Center (`:8484`), `IDLE` Pre-Flight Wizard, telemetry consent/sync APIs, GPU Undervolt Finder & Stress Lab UI, & SSR BIOS Pocket Guide (`/?view=bios`), pinned to housekeeping CPU `0` |
| `usb-os/app/undervolty_tui.py` | Live console/framebuffer Monitor TUI with Pre-Flight checklist, GPU Undervolt Finder menu (`[G]`), Unicode half-block QR codes, Wi-Fi wizard, and Reboot-to-BIOS |
| `usb-os/app/undervolty_qr.py` & `undervolty_transfer.py` | Pure-Python ISO/IEC 18004 QR encoder (V1–V12), exact `UV1:...` codec, `.uvprofile.json` v1 exporter, hardware-anchored Silicon Lottery leaderboard uploader, & Cloud Transfer Code uploader |
| `usb-os/app/undervolty_gpu.py` | Pure-Python (`ctypes` + PCI sysfs + `/dev/kmsg`) GPU backend: Blackwell NVML `nvmlClockOffset_v1_t` (`0x01000018`), live telemetry/apply/reset/session-refresh, AMD `amdgpu` `pp_od_clk_voltage`, Linux XID fault detector, & `.uvgpu.json` v1 export |
| `usb-os/init/init` & `usb-os/build/build-iso.sh` | Zero-NVMe RAM-boot PID 1 init & reproducible Hybrid ISO + Dual-Partition GPT USB image builder |
| `usb-os/tests/test_undervolty_usb.py` & `test-qemu-boot.sh` | Automated unit/integration suite & headless QEMU end-to-end boot verification |

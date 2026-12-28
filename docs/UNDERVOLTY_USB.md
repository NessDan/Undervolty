# Undervolty USB — Layer-0 AMD AM5 RAM-Boot Tuning Appliance

**Undervolty USB** is a ~45 MB bootable RAM-resident Linux x86-64 appliance + custom Ring-0 kernel module (`undervolty_smu.ko`) for discovering and validating per-core Curve Optimizer (CO) and Zen 5 Curve Shaper limits on AMD AM5 processors (Ryzen 7000 / 8000 / 9000, single- & dual-CCD, X3D & non-X3D).

## Why Boot From Undervolty USB?

- **100% Zero Windows SSD Risk (`modprobe.blacklist=nvme`):** The entire OS runs in RAM (`initramfs`/`tmpfs`), explicitly blacklists the Linux `nvme` driver, and **never mounts any internal Windows NVMe/SATA drive**. Hard crashes during undervolt discovery can never corrupt NTFS or trigger Windows `WinRE` Automatic Repair loops.
- **Full `+200 MHz` PBO Boost (`5,950 MHz` on `9950X3D`, plus async `BCLK2`):** Uses mainline Linux 6.14+ / 7.0+ HWE `amd_pstate=active` (`amd-pstate-epp` with `performance` EPP & CPPC preferred-core rankings), deterministic `amd_3d_vcache` (`amd_x3d_mode`) mode control, per-core `3.8 GHz` soft-landing frequency clamping during negative SMU CO transitions, and `irqaffinity=0` / `nohz_full=1-N` / `rcu_nocbs=1-N` tickless isolation so OS/TUI/HTTP threads, IRQs, and RCU callbacks stay on housekeeping CPU `0` while all-core `mprime` / `y-cruncher` load-balance across 100% of cores and single-core boosts hit peak clocks without OS jitter.
- **9950X3D-Hardened Tuning Methodology (Full Parity with Windows Undervolty):**
  - **CPPC-Aware Decelerating Phase 2 + Inline Micro-Stretch Gate + C0 Warm-Handoff Bridge:** Identifies the top-2 CPPC preferred cores per CCD and steps gently (`-3` down to `-12`, then `-2`) while stepping non-preferred cores (`-5` down to `-15`, `-3` down to `-27`, then `-2`), sampling Ring-0 `stretchPpm` (`< 0.05%`) and `IRPERF/APERF` (`ipcMilli` drop `>= 0.7%` vs `CO=0` baseline) inline to stop before voltage cliffs. A pinned `uv-hwctl hold-c0` warm-handoff bridge keeps the tested core awake in C0 across `isolate_co → y-cruncher → mprime → reset_co` handoffs (pausing cleanly around intentional `MWAITX`/cliff-drop tests) so process spawns never create accidental VRM undershoot cliffs.
  - **Zen 5 Curve Shaper Medium-Frequency Polish + Dual Per-Core Ceiling Invariants:** Polishes **Band 0: Medium Frequency** (`med:0,val,val`) before clamping global **High** / **Max** bands strictly against every core's dual live-probe & post-backoff failure invariants (`failedOffsets` + `crashHistory` including unattributed Phase 5 & `>= 0` failures, absolute `-36` Dual-CCD / `-38` Single-CCD limits, `+200 MHz` PBO `Max` caps, and 0-yield quantization normalization). If Phase 6 soak hits instability while Curve Shaper is active, Undervolty resets Curve Shaper toward `0` first before relaxing per-core CO.
  - **Dual-CCD `+200 MHz` PBO Safety Buffer:** Automatically adds `+1` CO safety margin (`Express`/`Standard`: `+3`, `Overnight`/`FullWeek`: `+2`) on Dual-CCD non-7000X3D CPUs running `+200 MHz` PBO Boost Override (e.g., `9950X3D` @ `5,950 MHz`).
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
# bundle local Linux y-cruncher/mprime binaries, and run the automated OVMF UEFI + QEMU verification:
.\scripts\Build-UndervoltyUsb.ps1 -InstallDeps -IncludeWifiFirmware -RunQemuTest
.\scripts\Build-UndervoltyUsb.ps1 -StressersDir "C:\path\to\linux-stressers" -RunQemuTest
```

Outputs are written to `usb-os\dist\`:
- `undervolty-usb-x86_64.iso` (~45 MB Hybrid UEFI + Legacy BIOS RAM-boot ISO)
- `undervolty-usb-x86_64.img` (~200 MB Dual-Partition GPT UEFI USB image with `UVBOOT` + writable `UVDATA`)
- `usb-boot-files\` (standalone UEFI boot payload used by `New-UndervoltyUsb.ps1`)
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
- **Stressers:** Undervolty USB ships with its own compiled native C AVX/FMA checksummed benchmark, Ring-0 `MONITORX`/`MWAITX` resonant droop sweeper, and cliff-drop stresser out of the box. For maximum AM5 stress coverage, extract official Linux x64 `y-cruncher` (including its `Binaries/22-ZN4 ~ Kizuna` and `Binaries/19-ZN2 ~ Kagari` profiles) and/or `mprime` into `UVDATA:\undervolty\tools\` (or build with `-StressersDir <path>` / `-BundleStressers`). Undervolty auto-discovers them, generates official `stress_run.cfg` / `prime.txt` configs, and pins them cleanly to each tested core.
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
  - Monitor live `Tctl`/`CCD0`/`CCD1` temps, per-core CO, Ring-0 micro-stretch %, SMCA error count, and pause/resume/export from your phone.

### Step 6 — Bring Your Verified Profile Back to BIOS or Windows Undervolty
When the run completes, all results are atomically saved on `UVDATA:\undervolty\`:
1. **Permanent UEFI BIOS Entry (Recommended):**
   - Scan the **Phone BIOS Cheat-Sheet QR** (`[Q]` on monitor, or `/?view=bios` on your phone), then press **`[X]`** to reboot straight into UEFI BIOS and punch in each core's verified offset!
   - Full text & HTML copies are also saved in `UVDATA:\undervolty\reports\BIOS_CHEAT_SHEET.txt`, `FINAL_REPORT.md`, and `dashboard.html`.
2. **Import into Windows Undervolty (1 Command):**
   Boot back into Windows with your Undervolty USB still plugged in and run:
   ```powershell
   .\scripts\Import-UndervoltyUsb.ps1 -Activate
   ```
   Or copy the offline **`UV1:...`** transfer code from `UVDATA:\undervolty\exports\transfer_code.txt` (or the 8-char Cloud Transfer Code) into Windows Undervolty's Profile Vault!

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
| `usb-os/tools/uv-hwctl.c` | Native C hardware controller (`-Werror`), soft-landing frequency clamp, `amd_3d_vcache` + `amd-pstate-epp` tuner, native bench & cliff pulse |
| `usb-os/app/undervolty_orchestrator.py` | Crash-resilient 8-phase AM5 discovery & validation orchestrator with USB `fsync` pre-commit markers |
| `usb-os/app/undervolty_web.py` | Mobile-first LAN/Wi-Fi HTTP Control Center (`:8484`) & SSR BIOS Pocket Guide (`/?view=bios`), pinned to housekeeping CPU `0` |
| `usb-os/app/undervolty_tui.py` | Live console/framebuffer Monitor TUI with Unicode half-block QR codes, Wi-Fi wizard, and Reboot-to-BIOS |
| `usb-os/app/undervolty_qr.py` & `undervolty_transfer.py` | Pure-Python ISO/IEC 18004 QR encoder (V1–V12), exact `UV1:...` codec, `.uvprofile.json` v1 exporter, Cloud Transfer Code uploader |
| `usb-os/init/init` & `usb-os/build/build-iso.sh` | Zero-NVMe RAM-boot PID 1 init & reproducible Hybrid ISO + Dual-Partition GPT USB image builder |
| `usb-os/tests/test_undervolty_usb.py` & `test-qemu-boot.sh` | Automated unit/integration suite & headless QEMU end-to-end boot verification |

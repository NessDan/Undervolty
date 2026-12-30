# Undervolty — Agent & Developer Guide

Automated Per-Core Curve Optimizer & PBO2 discovery suite for AMD AM5 (Ryzen 7000/8000/9000, single- & dual-CCD, X3D & non-X3D). Public handle: `NessDan`.

## Architecture

- `scripts/Start-OverclockFinder.ps1` — 8-phase per-core tuning orchestrator with unattended crash-reboot recovery.
- `scripts/Start-GpuUndervoltFinder.ps1` — Automated 5-phase Windows GPU Undervolt Finder CLI wrapper (`SweetSpot` / `Quiet` / `MaxFps`, zero MSI Afterburner).
- `scripts/Start-WebDashboard.ps1` — Embedded HTTP server (`HttpListener`, port `8484` + LAN) serving the live SPA control center (CPU + GPU tabs) and SSR BIOS Pocket Guide (`/?view=bios`).
- `scripts/lib/` — Core PowerShell modules:
  - `Config.ps1` (profiles, `Get-DataRoot`, `Get-ActiveRunInfo`, atomic JSON I/O)
  - `ReportGenerator.ps1` (offline HTML dashboard `reports/dashboard.html` & BIOS artifacts)
  - `GpuTuner.ps1` (NVIDIA NVML v1 `0x01000018` + NVAPI `0x465F9BCF` core mV probe/apply/reset & cross-ecosystem `.uvgpu.json` bridge)
  - `HardwareAdvisor.ps1`, `SmuBridge.ps1`, `StressRunners.ps1`, `ProfileVault.ps1`, `SiliconIntelligence.ps1`, `Telemetry.ps1`, `Watchdog.ps1`, `QrCode.ps1`
- `src/UndervoltyApp/` — Native Windows desktop & system tray app (`Undervolty.exe`), including the native GPU Undervolt subsystem (`GpuModels.cs`, `GpuNvmlNvapi.cs`, `GpuStressEngine.cs`, `GpuStateService.cs`, `GpuDiscoveryEngine.cs`, `GpuCliRunner.cs`, `GpuTabPanel.cs`).
- `src/SmuCtl/` — Native AM5 SMU bridge, PDH effective-clock sampler, x2APIC topology & microbench (`SmuCtl.exe`).
- `cloud/undervolty-telemetry/` — Cloudflare Workers + D1 anonymous Silicon Lottery stats & Cloud Profile Vault.
- `tests/Invoke-TestSuite.ps1` — Isolated end-to-end PowerShell verification suite (includes `Start-WebDashboard.ps1 -SelfTest` and `tests/Invoke-WebUiAudit.mjs`).
- `tests/Invoke-WebUiAudit.mjs` — Zero-dependency shift-left headless Edge/Chrome CDP layout, anti-flicker, and mobile regression audit.
- `usb-os/` — Layer-0 RAM-boot Linux x86-64 AM5 tuning appliance (`kmod/undervolty_smu.c` Ring-0 SMU/stretch/MWAITX/SMCA driver, native C `tools/uv-hwctl.c` + `hold-c0`, 8-phase Python orchestrator/TUI/mobile web UI, zero NVMe mounts via `modprobe.blacklist=nvme`) + companion scripts `scripts/Build-UndervoltyUsb.ps1`, `scripts/New-UndervoltyUsb.ps1`, `scripts/Import-UndervoltyUsb.ps1` (`docs/UNDERVOLTY_USB.md`).
- `tests/Test-UndervoltyUsb.ps1` — Cross-ecosystem Python ↔ PowerShell `UV1` transfer, ProfileVault import, BIOS QR, Disk 0 safety block (full & `-UpdateBootOnly`), headless USB Phone Web UI audit (`tests/Invoke-UsbWebUiAudit.mjs`), and WSL2/QEMU OVMF boot verification (`usb-os/tests/test-qemu-boot.sh`).
- `tests/Invoke-UsbWebUiAudit.mjs` — Zero-dependency shift-left headless Edge/Chrome CDP layout, anti-flicker, red abort banner, and mobile regression audit for `usb-os/app/undervolty_web.py` across all 9 appliance states + SSR BIOS.
- `docs/SILICON_FINDINGS.md` — Permanent AM5 Zen 4 / Zen 5 / Dual-CCD X3D silicon, SMU/UEFI firmware, RAM-boot Linux Ring-0, and Windows engineering knowledge base.

## Live-Run & DataRoot Safety Rules (Critical)

- **Separation of installs and user data:** MSI installs live in `%LOCALAPPDATA%\Programs\Undervolty`, while persistent user state/profiles/logs live in `%LOCALAPPDATA%\Undervolty` (resolved via `Get-DataRoot` + `install_manifest.json`).
- **Never disrupt an active tuning run:** Before restarting any local Undervolty process or deploying updated scripts to `%LOCALAPPDATA%\Programs\Undervolty`, always check running `Win32_Process` entries and `%LOCALAPPDATA%\Undervolty\state\active_run.json`.
  - Never terminate `Start-OverclockFinder.ps1`, `SmuCtl.exe`, `y-cruncher`, or `prime95`.
  - Never edit, reset, or delete files inside `%LOCALAPPDATA%\Undervolty`.
  - When restarting the local web server, stop and relaunch **only** `Start-WebDashboard.ps1` (detached via `Win32_Process.Create` with `-Port 8484 -NoBrowser`).
- **Test isolation:** Automated tests must always use temp paths / `-RuntimeRootOverride` and never mutate repo `state\` / `logs\` or `%LOCALAPPDATA%\Undervolty`.

## Mandatory Shift-Left Web UI & Mobile Verification

Do **not** ship changes to `scripts/Start-WebDashboard.ps1` or `scripts/lib/ReportGenerator.ps1` based only on static HTML/CSS reading or regex checks. Always run the real headless browser audit **and visually inspect rendered screenshots** before committing or deploying:

```powershell
# 1. Server-side route, security headers (CSP/XFO/CSRF), and SSR BIOS check
$ssrPath = Join-Path ([System.IO.Path]::GetTempPath()) 'undervolty-ssr-bios.html'
$shotDir = Join-Path ([System.IO.Path]::GetTempPath()) 'undervolty-ui-shots'
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\Start-WebDashboard.ps1 -SelfTest -SelfTestDumpBiosPath $ssrPath

# 2. Headless Edge/Chrome mobile (360/390/412), LAN mobile, desktop (1280), sync anti-flicker, & SSR BIOS audit
node .\tests\Invoke-WebUiAudit.mjs --ssr-bios $ssrPath --screenshots $shotDir
```

Then visually inspect the rendered PNGs in `$shotDir` (`running-top-412.png`, `running-core-matrix-412.png`, `running-history-412.png`, `running-history-rank-412.png`, `completed-top-412.png`, `bios_final-top-412.png`, `running-desktop-1280.png`) and remove scratch temp output when done. Never commit scratch screenshots to the repo.

What `tests/Invoke-WebUiAudit.mjs` gates automatically:
- Zero horizontal overflow (`scrollWidth <= innerWidth`) and zero viewport clipping across `360px`, `390px`, `412px`, `1280px`, and simulated LAN mobile (`127.0.0.2`).
- Zero 1-char vertical text crushes, zero multi-line pill/badge wrapping (including CCD badges and Tune History Rank pills), and zero runaway table cell heights.
- Strict zero layout shift (`<= 1.5px`) across Live → Syncing → single transient failure → sustained failure → Recovered → Paused poll transitions; single transient fetch failures never flash an amber/yellow pill; `Pause Run` stays on one row with `Pull`.
- Authentic Undervolty SVG brand logo, structured CPU/Board hardware strip, unambiguous `Pause Run` labeling, and zero uncaught JS/console errors.

## Mandatory Shift-Left Undervolty USB Verification

Do **not** ship or flash changes to `usb-os/` or `scripts/*UndervoltyUsb*.ps1` based only on static reading or happy-path `SelfTest`. Always run the full USB shift-left gates **before** updating `UVBOOT` or committing:

```powershell
# 1. Cross-ecosystem Python bare-metal invariants + PowerShell UV1/import + Headless USB Phone Web UI audit + Disk 0 safety block
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-UndervoltyUsb.ps1

# 2. Strict headless browser audit with screenshots when editing usb-os/app/undervolty_web.py
$usbShotDir = Join-Path ([System.IO.Path]::GetTempPath()) 'undervolty-usb-ui-shots'
node .\tests\Invoke-UsbWebUiAudit.mjs --require-browser --screenshots $usbShotDir

# 3. Full WSL2 kernel module + uv-hwctl (-Werror) + ISO/IMG build + OVMF & Secure-Boot-OVMF QEMU end-to-end boot verification
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\Build-UndervoltyUsb.ps1 -IncludeWifiFirmware -BundleStressers -RunQemuTest
```

What the Undervolty USB shift-left suite gates automatically:
- **C0 Warm-Handoff & Stresser Contention:** Verifies `hold-c0` defaults to `--max-sec 0` (no 180s premature death during `Overnight`/`FullWeek` Phase 4), pauses once `y-cruncher`/`mprime` is running (100% uncontested execution so weak CCD1 cores are caught individually), re-arms right before process exit/termination, prevents 64 KB stdout pipe deadlocks, and catches premature `mprime` crashes (`SIGSEGV`/non-zero exit).
- **Multi-Reboot Progression & Anti-Bootloop Fingerprint:** Runs multi-reboot Dual-CCD `9950X3D` campaigns verifying Phase 5 & Phase 6 pre-commit markers store exact `coMap` + `csSpec` fingerprints so progressing backoffs never trip `BOOTLOOP_GUARD`, while stuck identical offsets trip `BOOTLOOP_GUARD` on strike 2.
- **Monotonic Phase 6 Soak Floor Across Reboots:** Verifies Phase 6 soft-error `+1` backoffs sync `combinedLimit` / soak floor cleanly across reboots (including near-zero clamp `comb=-1, buf=3 -> 0 -> +1`) without ever clobbering prior backoffs or jumping into positive overvolt.
- **Abort Banner & Mobile Layout Parity (`tests/Invoke-UsbWebUiAudit.mjs`):** Renders `usb-os/app/undervolty_web.py` in headless Edge/Chrome across `360px`/`390px`/`412px`/`1280px` and all 9 appliance states (`IDLE`, `RUNNING`, `PAUSED`, `AUTO_RESUMING`, `LOCKDOWN`, `RO_USB`, `COMPLETED`, `ABORTED_BOOTLOOP`, `ABORTED_THERMAL`) plus SSR `/?view=bios`, gating zero overflow, zero layout shift, and unmistakable red `abortReason` banners on both TUI and Phone Web UI.
- **Bare-Metal Build & Safety Contracts:** Enforces LF-only (`\n`) on all `usb-os/` files, `--disable-shim-lock` on both `grub-mkrescue` & `grub-mkstandalone`, zero `set prefix=($root)`, `modprobe.blacklist=nvme`, `nohz_full=1-N` + `rcu_nocbs=1-N` + `irqaffinity=0` (zero `nohz_full=1-63` / `isolcpus=...,domain`), `usbhid`, `fsck.fat`, native `gcc -O2 -Wall -Wextra -Werror` compilation of `uv-hwctl.c`, and real OVMF UEFI + `OVMF_CODE_4M.secboot.fd` QEMU boot tests with zero-byte-change NVMe SHA-256 verification.
- **Non-Destructive USB Boot Updates:** When updating an already-flashed USB stick with preserved user data on `UVDATA`, use `.\scripts\New-UndervoltyUsb.ps1 -DiskNumber <N> -UpdateBootOnly` (strictly updates Partition 1 `UVBOOT` with SHA-256 verification and never touches Partition 2 `UVDATA` or Disk 0).

## Verification Commands

- **Fast targeted Web UI + SelfTest** (run after UI/dashboard edits):
  ```powershell
  pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\Start-WebDashboard.ps1 -SelfTest -SelfTestDumpBiosPath "$env:TEMP\uv-ssr-bios.html"
  node .\tests\Invoke-WebUiAudit.mjs --ssr-bios "$env:TEMP\uv-ssr-bios.html"
  ```
- **Full PowerShell isolated suite** (also runs `Invoke-WebUiAudit.mjs` against generated static reports + SSR BIOS):
  ```powershell
  pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-TestSuite.ps1 -SkipLiveBench
  ```
- **Native .NET desktop/tray app build (warnings as errors):**
  ```powershell
  dotnet build src/UndervoltyApp/UndervoltyApp.csproj -c Release -p:TreatWarningsAsErrors=true --nologo
  ```
- **Cloud telemetry worker tests:**
  ```powershell
  node .\cloud\undervolty-telemetry\scripts\test-vault.mjs
  ```
- **Undervolty USB cross-ecosystem & WSL2/QEMU OVMF suite:**
  ```powershell
  pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-UndervoltyUsb.ps1
  pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\Build-UndervoltyUsb.ps1 -IncludeWifiFirmware -BundleStressers -RunQemuTest
  ```

## Gotchas & Engineering Conventions

- **Keep `/api/status` fast:** Never run uncached WMI/CIM queries (`Win32_OperatingSystem`, `Win32_BaseBoard`, `Win32_PhysicalMemory`, task scheduler scans) or read full log/CSV files inside the hot `/api/status` loop. Use the boot-lifetime hardware caches (`Get-CachedOsLastBootUtc`, `Get-CachedMotherboardInfo`, `Get-CachedRamAdvisory`), file-mtime-keyed `Get-CachedBootAutoApplyStatus` (300s TTL + instant invalidation on file/API change), startup cache pre-warming, and `Read-TailLinesShared` so mobile clients polling every few seconds never stall or flicker.
- **Release CI:** `.github/workflows/release.yml` runs on `windows-latest` for `v*` tags / manual dispatch and gates releases on the `.NET` build, Web Dashboard SelfTest + `Invoke-WebUiAudit.mjs --require-browser`, MSI/Portable packaging, and end-to-end MSI install/selftest/uninstall verification.
- **Undervolty USB (`usb-os/`):** Keep all `usb-os/` files LF-only (`\n`, enforced by `.gitattributes`). Always build GRUB EFI images (`grub-mkstandalone` / `grub-mkrescue`) with `--disable-shim-lock` and never override `prefix` away from `(memdisk)/boot/grub`. Built ISO/IMG outputs live in gitignored `usb-os/dist/`.
- **Keep `CLAUDE.md` as one line:** `@AGENTS.md`.

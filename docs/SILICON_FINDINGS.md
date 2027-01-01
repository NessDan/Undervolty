# AM5 Silicon, Firmware, & OS Engineering Findings

Permanent engineering reference of hardware, SMU/UEFI firmware, Linux Ring-0, Windows platform, and cross-platform GPU NVML/`amdgpu` behaviors verified on AMD AM5 (Zen 4 *Raphael*, Zen 4 *Phoenix/Hawk Point*, and Zen 5 *Granite Ridge* — single- & dual-CCD, X3D & non-X3D) and discrete GPUs during Undervolty (`NessDan`) development.

---

## 1. Dual-CCD `5,700 MHz` 2-CCD SMU Boost Wall & `CCD 0` / `CPU 0` Silence

### Symptom & Failure Mode
On Dual-CCD AM5 processors with asymmetric boost dies (e.g., `Ryzen 9 9950X3D` with `+200 MHz` PBO FMax ceiling at `5,950 MHz` on `CCD 1`), single-core microbenchmarks and clock-stretching probes pinned strictly to `CCD 1` plateau around **`~5,700 MHz` effective clock** — `235–250 MHz` below the fused single-core ceiling — causing Phase 3 stretch discovery and Phase 7 A/B validation to miss the top `250 MHz` of the V/F curve where silicon marginality is steepest.

### Root Cause
AMD's SMU firmware enforces distinct single-CCD vs. dual-CCD active boost tables:
1. **`amd-pstate-epp` `performance` governor floor clamp:** Setting Linux `scaling_governor=performance` programs `MSR_AMD_CPPC_REQ` (`0xC00102B3`) with `Min_Perf == Des_Perf == Max_Perf == highest_perf` across all logical CPUs on **both** CCDs. Idle cores on `CCD 0` are forbidden from requesting nonlinear idle performance states, locking the package into the 2-CCD active boost ceiling (`~5,700 MHz`) and holding idle die temperatures artificially high.
2. **Housekeeping `CPU 0` package-C6 wakeups:** Even with `scaling_governor=powersave` + `energy_performance_preference=performance`, `CPPC Max_Perf=0xFF` (`255`, unlocking `+200 MHz` PBO overdrive above `amd_pstate_highest_perf`), and `UV_CPPC_FLAG_RELAX_MIN_PERF` (relaxing `MSR_AMD_CPPC_REQ[15:8]` `Min_Perf` down to `MSR_AMD_CPPC_CAP1` `0xC00102B0` `Lowest_Nonlinear_Perf`), periodic user-space activity on `CPU 0` (`CCD 0`) — `1 Hz` TUI/Web status polls, `2s` `/dev/watchdog` writes, or mid-benchmark PCI `00:00.0` (`0xB8`/`0xBC`) SMN thermal reads — wakes `CCD 0` out of deep `CC6` sleep often enough for the SMU to throttle `CCD 1` back toward the 2-CCD ceiling.

### Mitigation
- Boot the Linux tuning environment with dynamic tickless housekeeping isolation `nohz_full=1-N rcu_nocbs=1-N irqaffinity=0` (where `N = logical_cpus - 1`), `amd_3d_vcache` `amd_x3d_mode=frequency`, `powersave` + `EPP=performance`, and Ring-0 `CPPC Max_Perf=0xFF` + `UV_CPPC_FLAG_RELAX_MIN_PERF`.
- Hold a RAM-backed `/tmp/undervolty_quiet_bench.lease` across 1T stretch and A/B probes to pause TUI/Web hardware polling, widen watchdog keepalive slices to `10s`, and skip mid-run PCI SMN thermal reads on short (`<= 10s`) 1T windows.
- When probing any core outside `CPU 0` (and its SMT sibling), temporarily drop `CPU 0` (+ SMT sibling) `energy_performance_preference` to `power` immediately before the launcher blocks in `pthread_join()`, restoring `performance` upon wakeup.
- **Verified Bare-Metal Result (`9950X3D`):** `CCD 0` enters deep `CC6` sleep (`> 22°C` cooler than loaded `CCD 1`), unlocking **`5,935–5,938 MHz` effective `APERF/MPERF` clock** (`99.8%` of `5,950 MHz` PLL FMax).

---

## 2. C0 Warm-Handoff (`hold-c0`) vs. Stresser Contention & C6 Wake Droop

### Symptom & Failure Mode
1. **Load-to-C6 VRM undershoot cliffs:** Writing volatile SMU Curve Optimizer registers or abruptly terminating an AVX2/AVX-512 stresser lets active cores drop from high current directly into `C6` power-gating (`0V`) — or jump from `C6` straight to peak `1T` boost before VRM load-line transient response settles — causing hard resets at stage boundaries rather than during steady stress.
2. **Concurrent spinner contention:** Leaving a user-space C0 warm-hold loop spinning on target cores *while* `y-cruncher` or `mprime`/`Prime95` runs steals ~`50%` of scheduler time per logical CPU, starving vector units and masking weak `CCD 1` cores.
3. **Fixed `180s` helper timeout:** Giving `hold-c0` a fixed `180s` watchdog cap causes premature self-exit during `Overnight` / `FullWeek` Phase 4 probes (`240s–600s+`), leaving process teardown unprotected against C6 cliffs.
4. **64 KB stdout pipe deadlock:** Launching verbose stressers with unread OS pipes (`subprocess.PIPE`) blocks stresser output threads once the `64 KB` kernel pipe buffer fills, producing false `PASS` timeouts with zero compute load.

### Mitigation
- **Unlimited parent-bound lifetime (`--max-sec 0`):** Default `hold-c0` to `--max-sec 0` and bind helper lifetime strictly to parent process survival via Linux `prctl(PR_SET_PDEATHSIG, SIGKILL)` + `getppid() == 1` polling (or Win32 Job Objects with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` + parent process handle wait).
- **Pause-while-running / re-arm-before-exit lifecycle:**
  1. Hold target cores warm in `C0` across SMU CO register updates and stresser startup (`~200 ms` overlap).
  2. Signal `SIGUSR1` (`PAUSE`) once the stresser is executing so `hold-c0` worker threads block in `pthread_cond_wait()` with `SIGUSR1`/`SIGUSR2` masked on worker threads (`0 Hz` wakeups on `nohz_full` cores; `100%` uncontested stresser execution).
  3. Signal `SIGUSR2` (`RESUME`) `~1.5s` before natural completion or immediately before `SIGTERM`/process kill, paired with a temporary `3.8 GHz` `scaling_max_freq` soft-landing clamp (re-asserting `CPPC Max_Perf=0xFF` immediately on release).
- **Pipe-free output capture:** Redirect stresser `stdout`/`stderr` to unbuffered RAM-backed `tempfile.TemporaryFile` handles and classify unexpected non-zero exits / `SIGSEGV` as `CALC_ERROR`.

---

## 3. Zen 5 `y-cruncher` `24-ZN5 ~ Komari` `BKT` Sensitivity vs. `VT3`

### Symptom & Failure Mode
On Zen 5 (`Family 1Ah`, *Granite Ridge*), running `22-ZN4 ~ Kizuna` or short `VT3`-only probes lets marginal high-boost cores pass isolated testing at `-30` to `-35` CO without soft errors, deferring failure into unattributed multi-core hard resets. Separately, `y-cruncher` terminal output embeds ANSI CSI color/cursor escape codes inside status lines, and an `8s` per-subtest floor drops secondary subtests from `< 16s–24s` probes and binary-bisect steps.

### Root Cause
- `VT3` heavily exercises floating-point vector transforms, L3/IMC traffic, and Infinity Fabric bandwidth, which can slightly thermally/power-throttle peak core clocks.
- Zen 5 native `24-ZN5 ~ Komari` (full 512-bit AVX-512 datapath) **`BKT`** stresses dense integer/carry chains at higher effective core frequencies, catching marginal high-boost `CCD 1` cores **softly** in user space (`CALC_ERROR`: `Coefficient is too large` / basecase mismatch) around `-16` to `-27` CO without wedging the kernel or rebooting the machine.

### Mitigation
- Auto-select `24-ZN5 ~ Komari` on Zen 5 (`Family 1Ah`) whenever AVX-512 is present (`22-ZN4 ~ Kizuna` on Zen 4; `19-ZN2 ~ Kagari` fallback if AVX-512 is disabled).
- Prioritize subtests as **`["VT3", "BKT", "N63", "BBP"]`** with a **`4s` per-subtest floor** (`max_tests = max(1, total_sec // 4)`) so every `>= 8s` Phase 2 probe, `12s–18s` bisect probe, and `30s` CCD subset executes **both `VT3` and `BKT`**.
- Strip ANSI CSI sequences (`\x1b\[[0-?]*[ -/]*[@-~]`) before regex evaluation, scrub benign zero-count substrings (`0 failed`, `0 error(s)`), parse the exact `failedSubtest` (`BKT`, `VT3`, etc.), and replay `ycruncher_komari:<SUBTEST>` during binary bisect so `100%` of the bisect window targets the failing kernel.

---

## 4. Zen 5 Curve Shaper `Med` Band vs. Safety-Buffer Cancellation & Upper-32-Bit AGU Transient Proof

### Symptom & Failure Mode
A Zen 5 system passes all-core AVX-512 (`y-cruncher`, `Prime95`/`mprime`) and isolated per-core stress cleanly with a `+3` CO safety buffer (`finalCo[i] = combinedLimit[i] + 3`). Phase 5b clamps `High` and `Max` Curve Shaper bands to `0` due to per-core failure ceilings, but applies a global Medium-Frequency offset (`Med / High-Temp = -3`, probed at `-6` with `+3` backoff). Under sustained heavy all-core load the system remains stable, yet sporadic single-thread user-space access violations (`0xC0000005` / `SIGSEGV`) occur during bursty desktop / JIT compilation transitions.

### Root Cause & Silicon Fault Signature
1. **Safety-Buffer Cancellation:** Zen 5 Curve Shaper offsets sum additively with per-core CO (`effectiveCo(f, T) = finalCo[i] + CS(f, T)`). When `finalCo[i] = combinedLimit[i] + 3`, applying `Med = -3` reduces effective margin across medium-frequency states (`~3.5–4.7 GHz`) to:
   $$\text{effectiveCo}_{\text{Med}}[i] = (\text{combinedLimit}[i] + 3) + (-3) = \text{combinedLimit}[i] + 0$$
   This silently cancels `100%` of the `+3` per-core safety buffer right in the mid-curve transit band traversed thousands of times per second by interactive and JIT workloads.
2. **Upper-32-Bit AGU Forwarding Fault Proof:** Register-level crash forensics on Zen 5 isolated a characteristic Address Generation Unit (AGU) 64-bit effective-address timing fault during `C6 -> Med -> High` voltage/frequency transitions. On 64-bit stack or base+index memory operations (such as `RSP - 8` pushes/calls or `RBX + RDI` indexed loads), the **lower 32 bits** of the computed virtual address matched `RSP - 8` / `RBX + RDI` bit-for-bit, while the **upper 32 bits** latched into fault address register `CR2` retained corrupted/stale high-order bits from an adjacent 64-bit forwarding path — raising an immediate user-mode page fault without triggering an uncore hang or WHEA/SMCA bank fatal error.

### Mitigation
- Enforce dual per-core failure-floor invariants across Curve Shaper bands so neither raw probing nor post-backoff settings violate recorded per-core failure floors:
  - **Live probe floor:** `finalCo[i] + probe >= maxNegFailed[i] + 1`
  - **Locked output floor:** `finalCo[i] + (probe + csBackoff) >= maxNegFailed[i] + safetyBuffer + 1`
- Fold **unattributed all-core Phase 5 failures** (`core == null` / `None`) directly into `effectiveMaxNegMed` (preserving the CO safety buffer after `+csBackoff`) and run Band 0 `Med` cliff-drop transient pulses on every probed `Med` step, while keeping attributed single-core rotation crashes governed by the absolute `Med` cap.
- Keep all **Low-Temp** Curve Shaper tiers fixed at `0`, cap `Max` under `+200 MHz` PBO (`0` when Dual-CCD preferred cores show marginality, or `-3` Dual-CCD / `-6` Single-CCD ceiling), and back off Curve Shaper **first** (`CS -> 0`) on any Phase 6 soak or transient error before touching per-core CO.

---

## 5. UEFI Hardware `Core Watchdog Timer` (`2.68s`) vs. OS Software Watchdogs

### Symptom & Failure Mode
During deep negative CO exploration, an unstable core occasionally freezes the system on a black screen with fans spinning indefinitely instead of rebooting, halting unattended overnight tuning until manual power cycling.

### Root Cause
When core `VDDCR` droops below sequential logic latch margin or triggers an Infinity Fabric sync-flood, instruction retirement and local APIC / NMI interrupt delivery halt on the wedged core. Software-dependent recovery paths cannot execute cleanly:
- Windows `WHEA_UNCORRECTABLE_ERROR` (`BugCheck 0x124`) requires a functioning BSP path and storage stack to persist Event ID `18`/`19` to NTFS before reset.
- Linux `sp5100_tco` (`/dev/watchdog`, `60s` timeout) provides a chipset fallback, but adds a full minute of dead time per crash and cannot extract per-core state once the fabric is wedged.

### Mitigation
- Enable AMD's silicon-level hardware watchdog in UEFI:
  - `AMD CBS -> CPU Common Options -> Core Watchdog Timer Enable = Enabled`
  - `Core Watchdog Timer Interval = ~2.68s` (`1.34s–2.68s` window)
  - `AMD CBS -> DF Common Options -> DF Watchdog Timer Interval` (keep active)
- Because the hardware watchdog runs in core/DF silicon independent of OS interrupts, any wedged pipeline forces a deterministic warm reset in `~2.68s`.
- Pair hardware reset with pre-commit crash markers flushed to non-volatile storage *before* SMU register writes (fixed-2048-byte `precommit_marker.json` + `syncfs()` on USB; atomic `state.json` `activeTest` + Session-0 `Undervolty-Resume` task on Windows), keyed by exact `coMap + csSpec` fingerprints so progressing backoffs never trip false `BOOTLOOP_GUARD` aborts while stuck identical offsets trip `BOOTLOOP_GUARD` on strike 2.

---

## 6. Per-CCD `physicalSlot` (`0..7`), SMN Die-Harvesting Fuse Topology, & Dual-CCD Core Attribution

### Symptom & Failure Mode
1. **Die-harvested SMU bitmask mismatch:** On 6-core (`7600X`, `9600X`) and 12-core (`7900X`, `9900X`, `9900X3D`) AM5 processors, two physical cores per 8-core CCD are fused off at manufacture — often non-contiguously (e.g., active physical slots `[0, 1, 3, 4, 6, 7]` with slots `2` and `5` disabled). Naive `logicalCore % 8` addressing writes SMU CO offsets to dead silicon slots while leaving active cores unadjusted.
2. **Global vs. per-CCD `physicalSlot` encoding:** SMU per-core CO mailbox masks encode `((ccd & 0xF) << 28) | ((slot & 0x7) << 20)` where `slot` is strictly **`0..7` within each CCD**. Storing global `0..15` indices breaks cross-platform `UV1` `slotMapSpec` hardware identity checks (`CPU_SWAP_DETECTED`).
3. **Non-contiguous Dual-CCD x2APIC IDs:** On `2×6` 12-core SKUs with SMT, `CCD 0` uses x2APIC IDs `0..11`, while `CCD 1` starts at x2APIC ID **`16..27`** (skipping `12..15`). Heuristic `ApicId >> 1` arithmetic misattributes `CCD 1` WHEA/MCE events to core `8..13` (out of range) instead of `6..11`.

### Mitigation
- **Direct SMN fuse topology discovery:** Query PCI host bridge `00:00.0` SMN index/data (`0xB8`/`0xBC`) in Ring-0 to read `ccdEnableMap` (`0x5D3BC` / `0x5D3C0`) and per-CCD `coreDisableMap`:
  - **Zen 4 (*Raphael*):** `0x30081CD0` + per-CCD stride
  - **Zen 5 (*Granite Ridge*):** `0x304A03DC` with per-CCD SMN stride `1 << 25` (`0x02000000`)
  - **Monolithic APU (*Phoenix / Hawk Point*):** `0x5D528 >> 7`
  Map enabled wafer bits in order to OS logical cores (`CPUID` leaf `0x0B`/`0x1F` x2APIC table) and normalize `physicalSlot` strictly to `0..7` per CCD.
- **Four-layer multi-core fault attribution:**
  1. **Zero-IPI Ring-0 SMCA capture (`MCE_PRIO_EARLY`):** Register an early `mce_register_decode_chain` callback that records `status`, `addr`, `synd`, `ipid`, `bank`, and `apicid` into a lockless ring buffer without cross-CPU IPIs, supplemented by post-reboot early-boot `dmesg` MCE scraping classifying SMCA `HWID 0x0B0` core-private banks (`LS`, `IF`, `L2`, `DE`, `EX`, `FP`) vs. `L3` CCD-wide vs. uncore (`UMC`, `CS`, `PIE`).
  2. **Per-worker affinity mapping:** Parse `mprime` `AffinityVerbosityTorture=2` hex cpuset worker bindings (`[Worker #N ... affinity ...]` -> logical core).
  3. **Per-CCD subset sweeps (`CCD 1` / `CCD 0`):** Probe each CCD independently (highest-CPPC CCD first) before full 16-core coupling.
  4. **Reboot-persistent binary bisect (`CCD -> 4 -> 2 -> 1 core`):** Persist `pendingBisect` state across hard crashes and replay the exact failing stresser + subtest (`:BKT` / `:VT3`) while holding non-suspect cores at safe CO, isolating 1 weak core out of 16 without penalizing 15 healthy siblings.

---

## 7. Ambient Temperature & V/F Curve Physics on AM5 PBO2

### Symptom & Failure Mode
Zero-margin CO curves tuned in a warm room (`28–30°C` ambient) can suffer light-load `1T` transient faults on cold mornings (`16–18°C` ambient), whereas profiles tuned in cold winter conditions can hit sustained-load instability during summer gaming when GPU exhaust raises intake temperatures.

### Root Cause
AM5 Precision Boost 2 operates across two competing temperature-dependent physical regimes:
1. **Cold-ambient `1T` boost extension (steep upper V/F slope):** Lower coolant/die temperatures expand PB2 thermal and FIT headroom, allowing opportunistic `1T`/`2T` boost to climb **`+50–100 MHz` higher** than during a warm tune. Above `~5.5 GHz`, the silicon V/F curve is super-linear (`dV/df` steepens sharply near `5.75–5.95 GHz`), pushing cold cores onto top-end FID multipliers whose shifted VID was never exercised in warm ambient conditions.
2. **Warm-ambient subthreshold leakage & IR drop (sustained all-core load):** At `85–95°C` junction temperature, subthreshold leakage current scales exponentially with temperature, increasing `EDC`/`TDC` current draw and `VDDCR` package `I*R` drop while tightening latch timing margins at fixed VID.

### Mitigation
- Never apply negative Curve Shaper offsets to **Low-Temp** rows (keep Low-Temp = `0` across all frequency bands to protect cold-boot and low-ambient `1T` boost spikes).
- Combine hot all-core soak validation with cold C6-to-1T transient sweeps (`MONITORX`/`MWAITX` `20–200 µs` resonant droop windows) and cool-first `1T` verification.
- Maintain a default `+2` to `+3` CO safety buffer (`~6–15 mV`) above the raw combined stability floor, and add `+1` to `+2` CO seasonal margin when room ambient shifts by `>= 8–10°C`.

---

## 8. Asynchronous `BCLK2` (`eCLK`) Mechanics & V/F Curve Shift

### Mechanics & Failure Mode
Motherboards equipped with an external clock generator decouple `BCLK2` (`eCLK`, driving CPU core PLLs) from `BCLK1` (`100.0 MHz`, driving PCIe, NVMe, USB, and DDR5/FCLK). Because AMD's SMU PBO FMax limit clamps only the digital FID multiplier (`stockFmax + 200 MHz`, e.g., `5,950 MHz` multiplier), raising `BCLK2` scales true core clock linearly past the digital wall:
$$f_{\text{actual}} = f_{\text{SMU\_multiplier}} \times \frac{\text{BCLK2}}{100.0}$$
For example, `5,950 MHz` multiplier at `BCLK2 = 103.0 MHz` reaches **`6,128.5 MHz`**.

### Root Cause of Deep CO Shift
The SMU indexes its internal SVI3 V/F lookup table by the **digital multiplier**, completely unaware that `BCLK2 > 100.0 MHz` is clocking the core `3–5%` faster at that exact VID. Every `+1.0 MHz` of `BCLK2` therefore acts as an implicit global undervolt across the entire V/F curve, shifting required per-core CO shallower (toward `0` and into **positive `+1..+15` CO**) following an empirical non-linear demand curve:
$$\Delta\text{CO}(\text{BCLK2}) \approx 8.0 \cdot (\text{BCLK2} - 100.0) + 0.45 \cdot \max(0,\, \text{BCLK2} - 102.5)^2$$

### Mitigation
- Raise SMU discovery ceilings into positive CO (`coMax = +5` to `+15`, within AMD's `+30` SMU spec) whenever `BCLK2 >= 101.0 MHz` so preferred high-boost cores can request positive voltage compensation above `6.0 GHz`.
- Disable negative Zen 5 Curve Shaper bands whenever any core requires non-negative CO (`finalCo >= 0`).
- Partition saved profiles by `BCLK2` bucket and enforce a **`>= 0.5 MHz` boot BCLK drift guard**: if CMOS reset or BIOS edits change live `BCLK2` relative to the profile's tuned `bclkMhz`, block automatic boot CO application.

---

## 9. RAM-Boot Linux Appliance Reliability Lessons

### 1. GRUB 2.12 UEFI `shim_lock` & `(memdisk)` Prefix Preservation
- **Failure mode:** Distro GRUB 2.12 builds register a shim lock verifier that aborts booting custom unsigned kernels with `error: shim_lock protocol not found` even when UEFI Secure Boot is disabled. Separately, writing `set prefix=($root)/boot/grub` in an embedded bootstrap config overrides `(memdisk)/boot/grub` and breaks dynamic module loading on standalone EFI images.
- **Fix:** Pass `--disable-shim-lock` to **both** `grub-mkrescue` and `grub-mkstandalone`, bake all required GRUB modules (`normal`, `part_gpt`, `fat`, `iso9660`, `search`, `linux`, `test`, `reboot`, `efi_gop`) into `BOOTX64.EFI`, and preserve `prefix=(memdisk)/boot/grub`.

### 2. Linux 7.0 `nohz_full` CPU Range Validation (`1-N` vs. `1-63`)
- **Failure mode:** Passing a static `nohz_full=1-63 rcu_nocbs=1-63` kernel parameter on a 16-core / 32-thread (`nr_cpu_ids = 32`) CPU causes Linux 7.0 `housekeeping_nohz_full_setup()` to reject the entire range (`Housekeeping: nohz_full= incorrect CPU range`) because `63 >= nr_cpu_ids`, silently leaving zero CPUs tickless. Conversely, adding `isolcpus=...,domain` detaches cores from the SMP scheduler domain and breaks multi-threaded stresser worker balancing.
- **Fix:** Emit `nohz_full=1-N rcu_nocbs=1-N irqaffinity=0` matched to active logical CPUs (`N = nr_cpus - 1`), omitting `isolcpus=domain`.

### 3. Zero-NVMe Storage Isolation
- **Fix:** Pass `modprobe.blacklist=nvme,nvme_core` on the kernel command line, strip `nvme*.ko` from `initramfs`, and verify `0` `/dev/nvme*` mounts at boot so intentional undervolt crash loops have zero physical path to host OS drives.

### 4. FAT32 Dirty-Bit (`0x01`) & Linux VFS `sb->s_writecount` Mechanics
- **Failure mode:** After tuning finishes and the PC boots back into Windows, Explorer flags the USB `UVDATA` FAT32 partition with *"There's a problem with this drive. Scan the drive now and fix it."*
- **Root cause:** Linux `fs/fat` sets `FAT_STATE_DIRTY` on the first write and clears it **only** on clean `umount` or `mount -o remount,ro`. However, the Linux VFS refuses `mount -o remount,ro` with `EBUSY` whenever `sb->s_writecount > 0` — meaning *any* open writable file descriptor on `/mnt/usb` (such as background stdout redirection `>> /mnt/usb/.../web.log` or an open PID `flock` file) blocks dirty-bit clearance right up until `reboot -f` cuts power.
- **Fix:**
  1. Run `fsck.fat -a -w` on `UVDATA` *before* mounting on every boot to clear any dirty bit left by an earlier hard silicon reset.
  2. Place all runtime daemon logs (`web.log`, `boot_resume.log`) and `flock` lockfiles in RAM (`/tmp`), never on FAT32.
  3. Pre-allocate a fixed `2048`-byte space-padded `precommit_marker.json` updated in-place (`r+b` + `fsync()` + `syncfs()`) to avoid FAT cluster/directory allocation churn right before crash-prone probes.
  4. Before clean reboot/shutdown, close or terminate every process holding FDs on `/mnt/usb`, run `sync`, and verify `mount -o remount,ro /mnt/usb` succeeds (`0` writable handles) before issuing `reboot`.

---

## 10. Windows Logon Automation & WinForms DWM Repaint Lessons

### 1. `CUI` (`pwsh.exe -WindowStyle Hidden`) Logon Console Flash vs. `GUI` (`WinExe`) Gate
- **Failure mode:** A Windows `AtLogOn` Scheduled Task configured to run `pwsh.exe -NoProfile -WindowStyle Hidden -File ...` flashes a visible black console window for `~150–250 ms` on every desktop sign-in, even when no tuning run is active and the script exits immediately.
- **Root cause:** `pwsh.exe` is compiled with PE subsystem `IMAGE_SUBSYSTEM_WINDOWS_CUI` (`3`). Windows `csrss.exe` / `conhost.exe` (or Windows Terminal) allocates and paints a console window **before** PowerShell's managed `.NET` host initializes and executes `-WindowStyle Hidden` (`ShowWindow(SW_HIDE)`).
- **Fix:** Target `AtLogOn` triggers at a native `IMAGE_SUBSYSTEM_WINDOWS_GUI` (`2`, `<OutputType>WinExe</OutputType>`) executable (`Undervolty.exe --logon-check`). The `WinExe` gate checks `active_run.json` / `state.json` headlessly in `< 15 ms` with zero console allocation, and when background work is actually required, spawns `pwsh.exe` with `ProcessStartInfo.CreateNoWindow = true` (`CREATE_NO_WINDOW = 0x08000000`).

### 2. WinForms `WS_CLIPCHILDREN` `WM_MOVE` Inter-Card Ghosting
- **Failure mode:** In custom owner-drawn dark WinForms views, collapsing a top notification banner and shifting `DoubleBufferedPanel` cards upward (`card.Top -= delta`) leaves stale "ghost" horizontal strips inside newly exposed `12 px` inter-card gaps — or freezes unpainted regions behind a modal UAC elevation prompt.
- **Root cause:** Scrollable WinForms `Panel` containers enable Win32 `WS_CLIPCHILDREN` (`0x02000000`), excluding child control rectangles from parent `WM_PAINT` regions. Moving a child control sends `WM_MOVE` (not `WM_SIZE`), so `ControlStyles.ResizeRedraw` does **not** trigger, and asynchronous `Invalidate()` calls are starved if a synchronous modal dialog or UAC prompt immediately suspends the UI message pump.
- **Fix:** Override `OnLocationChanged` on `DoubleBufferedPanel` to invalidate both the moved child (`Invalidate(true)`) and parent background (`Parent.Invalidate(false)`), and flush synchronous subtree repainting via Win32 `RedrawWindow(hwnd, IntPtr.Zero, IntPtr.Zero, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_UPDATENOW)` upon banner layout transitions and immediately prior to UAC elevation prompts.

---

## 11. NVIDIA Blackwell (`RTX 5080`, `10DE:2C02`) Cross-Platform NVML GPU Undervolting Architecture

### Empirical Blackwell ABI Findings (Verified Live on Driver `616.56`)
Direct NVML probing against a retail **NVIDIA GeForce RTX 5080** (`PCI 10DE:2C02`, Driver `616.56`) established the exact public NVML C ABI required for Blackwell (RTX 50-series) V/F curve undervolting:
1. **Legacy VF offset APIs rejected:** `nvmlDeviceGetGpcClkVfOffset` and `nvmlDeviceGetMemClkVfOffset` return **`rc = 3` (`NVML_ERROR_NOT_SUPPORTED`)** on Blackwell RTX 50-series GPUs.
2. **Versioned `nvmlClockOffset_v1_t` API succeeds (`rc = 0`):** The official versioned `nvmlDeviceGetClockOffsets` / `nvmlDeviceSetClockOffsets` calls using the 24-byte `nvmlClockOffset_v1_t` struct succeed cleanly with **`rc = 0` (`NVML_SUCCESS`)**:
   - **Struct size & version word:** `24` bytes (`6 × int32`/`uint32`: `version`, `type`, `pstate`, `clockOffsetMHz`, `minClockOffsetMHz`, `maxClockOffsetMHz`), with `version = NVML_STRUCT_VERSION(ClockOffset, 1) = (1 << 24) | 24 = 0x01000018`.
   - **Graphics clock (`type = 0`, `pstate = 0`):** Verified adjustable range **`[-1000..+1000 MHz]`**.
   - **Memory clock (`type = 2`, `pstate = 0`):** Verified adjustable range **`[-2000..+6000 MHz]`**.
3. **Power & locked-clock controls:**
   - `nvmlDeviceGetPowerManagementLimitConstraints` reports **`250–400 W`** (`250000–400000 mW`), with default board power limit **`360 W`** (`360000 mW`).
   - `nvmlDeviceSetGpuLockedClocks(dev, minMhz, maxLockedClockMhz)` and `nvmlDeviceResetGpuLockedClocks(dev)` provide clean, reversible upper frequency clamping (keeping `minMhz = 210` so idle P8 downclocking remains intact).
4. **Live Read-Only Core Rail Voltage via `nvapi64.dll` (`0x465F9BCF`):**
   - Public consumer NVML (`nvml.dll`) does not expose live core voltage (`mV`) on GeForce / Blackwell.
   - Resolving `nvapi64.dll` via `nvapi_QueryInterface` (`NvAPI_Initialize = 0x0150E828`, `NvAPI_EnumPhysicalGPUs = 0xE5AC921F`, `NvAPI_GPU_GetBusId = 0x1BE0B8E5` matched to NVML `nvmlPciInfo_t.bus` for multi-GPU safety, and core rail sensor **`0x465F9BCF`**) reads live microvolts cleanly using a **76-byte v1 struct** (`version = (1 << 16) | 76 = 0x0001004C` at offset `+0`), returning **`currVolt_uV`** (`uint32`, sanity-checked `(0, 2_500_000]`) at **byte offset `+40`** (`mV = currVolt_uV / 1000.0`).
   - Pairing read-only NVAPI core voltage telemetry with public NVML v1 clock/power controls provides full `MHz / mV / W / °C` A/B validation with zero MSI Afterburner dependency and zero private voltage-table writes.

### Live Blackwell Stress, Transient, GDDR7, & NVML Ordering Engineering Findings (Verified on RTX 5080)
Live validation of the zero-dependency CUDA PTX JIT + D3D11 3D discovery engine on the retail **RTX 5080** surfaced four critical hardware/driver invariants:
1. **PTX Unbounded FMA `Infinity`/`NaN` XOR-Zero Checksum Trap vs. Bounded Coupled Chaotic Logistic FMA:**
   - *Trap:* Unbounded iterative FP32 FMA chains rapidly overflow IEEE-754 single precision (`> 3.4e38`) to `+Infinity` (`0x7F800000`) or quiet `NaN` (`0x7FC00000`). Reducing lanes or even thread counts with bitwise `XOR` cancels identical `Inf`/`NaN` words to **`0x00000000`**, creating a degenerate checksum blind to undervolt arithmetic corruption.
   - *Fix:* Run an 8-lane **coupled bounded chaotic logistic FMA** recurrence initialized strictly inside `[-1.5, +1.5)` (`t_i = 0.03 * f_{(i+1) mod 8} + 1.86` in `[1.802, 1.918]`; `f_i = fma(-f_i, f_i, t_i)` in `[-1.884, +1.918] ⊂ [-1.92, +1.92]`), paired with 4 INT32 ALU mixing lanes and non-commutative **FNV-1a** (`2166136261` basis, `16777619` prime) per-thread and per-block reduction. The map is mathematically closed (zero `Inf`/`NaN` at arbitrary iteration counts) yet Lyapunov-chaotic so any single-ULP silicon bitflip cascades across lanes. Verified live on RTX 5080 at **`15.3–15.7 TFLOPS`** concurrent with offscreen D3D11 3D pixel shaders (`~300 W` board draw) with bit-exact deterministic checksums.
2. **RTX 5080 Load-Release Transient Decay Curve & Steady-State Clock-Stretch Gating:**
   - *Measurement:* After releasing a `~300 W` P0 3D + CUDA burst on Blackwell, clocks and `VDD` decay in two distinct stages: short **`450–650 ms`** idle valleys stress sharp `di/dt` VRM load-drop / re-application transitions while still warm in active P0/P2, whereas deeper **`~1,800 ms`** valleys allow Blackwell's boost controller to step down through `P3`/`P8` voltage knots before the next `100%` slam.
   - *False-positive trap:* Short `340–480 ms` wakeup bursts (and the first `~800 ms` of a steady-state run) incur CUDA/D3D11 ramp-up and P-state wake latency that looks like `> 10%` throughput/MHz loss compared to warm steady state — causing stock GPUs to trip false clock-stretching failures if steady-state stretch gating is applied during wakeup bursts.
   - *Fix:* Gate steady-state clock-stretching (`> 10%` `GFLOPS/MHz` drop) **only** on warm steady-state windows (`>= 2,500 ms` after an `800 ms` warmup), while alternating `450–650 ms` sharp `di/dt` valleys with `1,800 ms` deep P-state valleys (every 3rd pulse) in Phase 2 transient cliff-drop testing.
3. **GDDR7 WDDM Single-Burst Jitter (`~6.4 ms`) Solved via 2-Warmup + 3-Burst Median:**
   - *Symptom:* Under Windows WDDM with Desktop Window Manager (DWM) compositor preemption, timing a single short GDDR7 streaming burst (`192 MB` ping-pong buffer, `~6.4 ms` per burst) produces run-to-run jitter wide enough to falsely trigger Phase 3 ECC-retry bandwidth-knee stops.
   - *Fix:* Execute **2 un-timed ping-pong warmup passes** so GDDR7 reaches full active P0 memory clock before timing begins, then time **3 independent sub-bursts** (even pass count `>= 16` per burst so deterministic buffer state always lands in `dSrc`) and take the **median of the 3 bursts**, followed by a full `192 MB` FNV-1a checksum (`uv_vram_checksum`) to detect silent bitflips. Verified live on RTX 5080: cuts run-to-run GDDR7 bandwidth spread to **`~0.4%`**.
4. **NVML Safe Mutation & Reset Ordering (`Cap-Before-Shift` vs. `Zero-Before-Unlock`):**
   - *When applying a capped undervolt (`MaxLockedClockMhz > 0`):* Call `nvmlDeviceSetGpuLockedClocks(dev, 210, capMhz)` **BEFORE** raising `+CoreClockOffsetMHz` so the GPU can never momentarily boost uncapped onto an unstable upper V/F knot.
   - *When resetting to stock, rolling back on error, or uncapping (`MaxLockedClockMhz == null`):* ALWAYS zero (or apply new) Core & Memory V/F offsets via `nvmlDeviceSetClockOffsets(..., 0)` **BEFORE** calling `nvmlDeviceResetGpuLockedClocks(dev)`. Unlocking the frequency ceiling while a large `+250..+400 MHz` Core offset is still live lets the GPU transiently boost uncapped past `3.2–3.4 GHz` and trigger an immediate TDR (`Event 4101`) during reset!
5. **Windows WDDM `nvcuda.dll` Process-Sticky TDR Poisoning (`cuCtxCreate_v2 rc=999`) Solved via Isolated Child Worker Respawn:**
   - *Empirical Failure (RTX 5080 `Max FPS` run, Driver `616.56`):* After passing 10 straight steps up to `+450 MHz` (`3,231 MHz @ 1,054 mV · 372 W · 66°C`), hitting the silicon cliff at `+495 MHz` triggered a normal `1.6s` WDDM TDR (`rc=999`). Although NVML reset clocks to stock cleanly, NVIDIA's user-mode `nvcuda.dll` permanently marks the OS process that experienced a WDDM TDR as poisoned — every subsequent `cuCtxCreate_v2` call inside that same PID immediately returns `rc=999` (`CUDA_ERROR_UNKNOWN`), whereas a newly spawned child OS process initializes cleanly.
   - *Fix:* `OutOfProcessGpuStressBackend` hosts `LiveGpuStressBackend` (`nvcuda.dll` + `d3d11.dll`) inside a warm child worker process (`Undervolty.exe --gpu-stress-worker --parent-pid <pid>`), carrying Phase 0's 64-bit deterministic FMA & VRAM reference hashes as hex strings across respawns. On any TDR or hung kernel timeout, `ResetContextsAfterTdr()` terminates the poisoned child PID immediately before `WaitForDriverRecovery`, and `RecoverFromFailure()` verifies fresh child-worker `Initialize()` succeeds at Stock `0 / 0` (retrying up to 4× while WDDM rebuilds the compute adapter) before testing the next offset — aborting honestly if init remains broken instead of misclassifying driver errors as cascading `-15 MHz` clock backoffs.

### True Physical V/F Curve Undervolting via `+CoreClockOffsetMHz` + `maxLockedClockMhz`
Rather than relying on undocumented private NVAPI voltage-table edits, combining two public NVML controls achieves a true physical V/F curve undervolt:
1. **Positive Graphics Clock Offset (`+CoreClockOffsetMHz`):** Shifts the entire GPU V/F curve upward/left in frequency-vs-voltage space so every voltage knot runs at a higher frequency — equivalently, any given target clock maps to a **lower voltage knot**.
2. **Locked Upper Clock Cap (`maxLockedClockMhz` via `nvmlDeviceSetGpuLockedClocks`):** Caps peak boost at the chosen plateau frequency so the boost controller cannot climb onto higher-voltage knots further right on the shifted curve.
3. **Physical Result:** The GPU executes its target boost clock on a flat-topped plateau at lower `VDD`, cutting board power and thermal headroom loss while preserving (or exceeding) stock sustained effective clocks.

### Identical Cross-Platform C ABI & Sidecar RAM-Loadable Linux USB GPU Architecture
- **Shared 24-Byte C ABI:** The exact same `nvmlClockOffset_v1_t` (`0x01000018`) struct layout and NVML entrypoints work identically across **Windows `nvml.dll`** (via P/Invoke in `src/UndervoltyApp/GpuNvmlNvapi.cs` & `scripts/lib/GpuTuner.ps1`) and **Linux `libnvidia-ml.so.1`** (via `ctypes` in `usb-os/app/undervolty_gpu.py`), bridged by the unified `.uvgpu.json` (`schemaVersion: 1`) profile schema (`nvml_clock_offset_v1_locked_cap` / `amdgpu_pp_od` / `probe_only`).
- **Windows vs. Bare-Metal RAM-Boot USB GPU Tuning:**
  1. **Zero-Reboot Fault Recovery on Both Platforms:** On Windows, unstable GPU V/F offsets trigger WDDM Timeout Detection & Recovery (`Event 4101`, `~2–4s` reset) with out-of-process worker respawn. On Undervolty USB, `usb-os/app/undervolty_gpu_orchestrator.py` pairs the same out-of-process worker respawn (`uv-gpustress --worker`) with Linux `/dev/kmsg` / `dmesg` `NVRM: Xid` & `amdgpu` reset monitoring, NVML session refresh, and an atomic `fsync`'d `state/gpu_precommit_guard.json` (`ARMED` -> `TRIPPED` -> `CLEAR`) that survives hard PCIe lockups and reconciles safely at reboot.
  2. **Sidecar RAM-Loadable `gpu-runtime.sqfs` Pack (`~188 MB` on `UVDATA`, Zero `UVBOOT` Bloat):** Rather than bloating `UVBOOT`'s lean `~81 MB` initramfs (256 MB FAT32 EFI partition), `usb-os/build/build-iso.sh --include-gpu-runtime` builds an optional zstd-compressed sidecar SquashFS (`gpu-runtime.sqfs`, synced onto Partition 2 `UVDATA:\undervolty\` via `New-UndervoltyUsb.ps1 -SyncGpuRuntime`). At boot, `usb-os/init/init` copies `gpu-runtime.sqfs` into RAM tmpfs (`/run/gpu-stage`) before `mount -t squashfs -o loop,ro` onto `/opt/undervolty/gpu-runtime` (and keeps `gpu_orchestrator.lock` in RAM `/tmp`) so **zero open FDs** ever block clean FAT32 unmount on reboot. The pack supplies matching-`KVER` `nvidia-open` modules (`nvidia.ko`, `nvidia-uvm.ko`, `nvidia-modeset.ko`, `nvidia-drm.ko` loaded with `modeset=0 fbdev=0` after pre-loading `video`, `drm_ttm_helper`, and `ecdsa_generic` softdep to keep UEFI `simpledrm` tty1 visible), exact-version GSP firmware, and userspace NVML + CUDA PTX JIT + Vulkan ICD + RT Core + all empirically `dlopen()`'d X11/XCB client libraries (`libnvidia-ml.so.1`, `libcuda.so.1`, `libnvidia-ptxjitcompiler.so.1`, `libGLX_nvidia.so.0`, `libnvidia-rtcore`, `libvulkan.so.1`, `libX11-xcb.so.1`, `libxcb-dri3.so.0`, `libxcb-present.so.0`, `libxcb-glx.so.0`, `libxcb-randr.so.0`, `libxcb-sync.so.1`, `libxcb-xfixes.so.0`), verified at build time for `0` unresolved `DT_NEEDED` symbols and `0` host-library `LD_DEBUG=libs` leaks under `ld-linux --inhibit-cache`.
  3. **Graceful `probe_only` Fallback & Native `0 MB` AMD `amdgpu`:** When `gpu-runtime.sqfs` is omitted from `UVDATA`, NVIDIA GPUs still enumerate cleanly in `probe_only` mode (exporting `.uvgpu.json` profiles for Windows `Undervolty.exe` / `GpuTuner.ps1`), while AMD Radeon `amdgpu` exposes native `pp_od_clk_voltage` (`OD_SCLK`, `OD_VDDGFX_OFFSET`, `power1_cap`) sysfs tuning in **`0 MB`** of extra kernel payload backed by `uv-gpustress` Vulkan Compute + 3D + RT shaders.

---

## 12. AM5 AGESA `Core Watchdog Timer` & `DF Watchdog Timer` Motherboard Support

- **Silicon & AGESA Integration:** Both the **Core Watchdog Timer** and **Data Fabric (DF) Watchdog Timer** (see [Section 5](#5-uefi-hardware-core-watchdog-timer-268s-vs-os-software-watchdogs) for reset mechanics) are built directly into AMD Ryzen 7000 / 8000 / 9000 silicon and standard AGESA firmware under:
  - `Advanced -> AMD CBS -> CPU Common Options -> Core Watchdog` (`Core Watchdog Timer Enable = Enabled`, `Interval = ~2.68s`)
  - `Advanced -> AMD CBS -> NBIO Common Options` / `DF Common Options` (`DF Watchdog Timer Interval`)
- **Board Availability:** Exposed on almost all retail **ASUS, MSI, Gigabyte, and ASRock** AM5 motherboards; typically hidden only on select locked OEM / pre-built system BIOSes.
- **Zero Performance Overhead:** The hardware watchdog counters reset automatically on normal instruction retirement and fabric progress, adding **0% latency or throughput overhead** during normal desktop, gaming, or compute workloads.
- **Only 2 Niche Cases Where Disabling Makes Sense:**
  1. **Live kernel-mode debugger breakpoints:** Attaching `WinDbg` kernel debugging or hardware JTAG that intentionally halts a CPU core for `> 2.68s` (which the silicon watchdog cannot distinguish from a pipeline lockup).
  2. **LN2 extreme sub-zero slow-mode pauses:** Extreme overclocking workflows that engage slow-mode or cold-bug pause states where core forward progress stops intentionally beyond the timer interval.

---

## 13. Cross-Ecosystem Parity Milestones (Windows & Undervolty USB Unified)

Hardware discoveries first proven on bare-metal RAM-boot USB and workflow capabilities pioneered on Windows are now unified across both platforms:

| Capability | Unified Architecture (Windows + Undervolty USB) |
|---|---|
| **Zen 5 `24-ZN5 ~ Komari` + `BKT`-Second Ordering** | Auto-selects `24-ZN5 ~ Komari` on Zen 5 (`Family 1Ah`) with `["VT3", "BKT", "N63", "BBP"]` ordering, ANSI CSI escape stripping, exact `FailedSubtest` replay, and `4s` per-subtest floor for short bisect windows (`-ShortBisectFloor` on Windows; `total_sec // 4` on USB). |
| **Phase 5 Per-CCD Subsets + Reboot-Persistent Binary Bisect** | Tests `CCD 0` and `CCD 1` independently before full all-core coupling and persists binary bisect state (`16 -> 8 -> 4 -> 2 -> 1` core) across hard crashes, replaying the exact failing workload + subtest without penalizing healthy sibling cores. |
| **Cool-First Top-CPPC 1T A/B Validation** | Runs single-core A/B *before* hot all-core load, targets the true highest-CPPC boost core (plus tied-#1 CPPC / deepest-tuned secondary candidate on the top CCD rather than hardcoded Core `0`), and captures cool scalar `peakEffectiveMhz` bursts alongside SVI3 `loadVidV` / `loadVidDeltaMv`. |
| **Unlimited Parent-Bound `hold-c0 --max-sec 0`** | Both Linux `uv-hwctl hold-c0` and Windows `SmuCtl hold-c0` default to `--max-sec 0` bound to parent process lifetime so long `Overnight` / `FullWeek` Phase 4 probes never drop C0 warm-handoff protection at `180s`. |
| **SMN Die-Harvesting Fuse Topology** | Reads wafer `ccdEnableMap` (`0x5D3BC`) & per-CCD `coreDisableMap` (`0x30081CD0` Zen 4, `0x304A03DC` Zen 5 stride `1 << 25`, `0x5D528` Phoenix) across Linux Ring-0 `undervolty_smu.ko` and Windows `SmuCtl info` (`smn_fuses+x2apic` with graceful `x2apic` fallback). |
| **Curve Shaper `Med` Unattributed Phase 5 Ceiling Guard** | Folds unattributed all-core Phase 5 failures (`core == null` / `None`) into `effectiveMaxNegMed` (preserving safety buffer after `+csBackoff`) and runs Band 0 `Med` cliff-drop pulses across both Windows (`Get-CurveShaperPerCoreCeilingCap`) and USB (`compute_curve_shaper_ceiling`). |
| **Progressive Profile Deepening & Multi-BCLK V/F Seeding** | Supports `Express -> Standard -> Overnight -> FullWeek` deepening (reusing prior completed bounds at matching BCLK to skip Phases 0–3) and cross-BCLK Phase 2 seeding via the shared empirical `vf_demand_basis_co(bclk)` curve. |
| **Native Silicon Lottery Auto-Rank & Watchdog Pre-Flight** | Deterministic hardware-anchored `chipHash` upload to `POST /api/v1/telemetry` (native over USB Wi-Fi/Ethernet + zero-click background sync in `Undervolty.exe` for offline USB imports) and `Core Watchdog Timer (~2.68s)` guidance surfaced in both Windows and USB pre-flight flows. |
| **5-Phase GPU Undervolt Finder & `.uvgpu.json` v1 Bridge** | Full 5-phase GPU discovery (`SweetSpot` / `Quiet` / `MaxFps`), CUDA+Tensor + 3D + Vulkan RT + GDDR7 bandwidth-knee stress engines, and shared `schemaVersion: 1` `.uvgpu.json` bridge connecting Undervolty USB (`undervolty_gpu_orchestrator.py` + `uv-gpustress` + RAM-staged `gpu-runtime.sqfs`, `UVDATA:\undervolty\profiles\*.uvgpu.json`) with Windows `Undervolty.exe`, `GpuTuner.ps1`, and `Import-UndervoltyUsb.ps1` (`<DataRoot>\profiles\gpu\`). |

---

## 14. NVIDIA Blackwell (`RTX 5080`, `sm_120`) Automated GPU Undervolting & Multi-Pipeline Stress Findings

Bare-metal testing on a waterblocked **NVIDIA GeForce RTX 5080 (`0x2C0210DE`, Driver `616.56`, `250–400 W`, shared dual-360mm loop with `9950X3D`)** established six production engineering invariants:

1. **Out-of-Process WDDM TDR Worker Isolation (`--gpu-stress-worker`):**
   - On Windows WDDM, a GPU Timeout Detection & Recovery (`Event 4101`) permanently poisons `nvcuda.dll` context creation (`cuCtxCreate_v2 -> CUDA_ERROR_UNKNOWN = 999`) inside the OS process that experienced the TDR.
   - Isolating CUDA + D3D11 + Vulkan inside a respawnable child worker (`Undervolty.exe --gpu-stress-worker`) while preserving Phase 0's 64-bit FMA, VRAM, and RT reference hashes in the parent process enables unattended multi-TDR discovery runs with zero reboot. Proven live on `RTX 5080`: a 36-minute `Max FPS Overclock · Overnight` run survived **3 real WDDM TDRs**, caught `+480` and `+465 MHz` transient cliffs in Phase 2, and passed a 30-minute Phase 4 soak at **`+435 MHz` Core (`3,217 MHz` sustained) / `+2,750 MHz` GDDR7 (`875.0 GB/s`) / `369 W` / `68.3°C` (`+13.04%` blended perf)**.
2. **Cross-UAC Worker Process Liveness (`PROCESS_QUERY_LIMITED_INFORMATION`):**
   - Calling `.NET` `Process.GetProcessById(pid).HasExited` from a non-elevated desktop UI against a UAC-elevated `--gpu-finder` worker requests `PROCESS_QUERY_INFORMATION | SYNCHRONIZE` and throws `Win32Exception (5): Access is denied`, causing false `"ABORTED"` UI states while `gpu_precommit_guard.json` is `"ARMED"`.
   - Using Win32 `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION = 0x1000)` + `GetExitCodeProcess` (`STILL_ACTIVE == 259`) + `QueryFullProcessImageNameW` cleanly crosses UAC boundaries in the same user session.
3. **Full `+6,000 MHz` NVML v1 GDDR7 Sweep & Uncapped Baseline Floor:**
   - RTX 5080 GDDR7 memory easily clears `+3,000 MHz` (`883.6 GB/s` clean); raising the Phase 3 sweep cap to `6,000 MHz` (dynamically bounded by `nvmlDeviceGetClockOffsets` `MaxClockOffsetMHz`) lets Phase 3 find the true ECC-retry bandwidth knee (`>= 1.5%` dip or 2-step plateau) or checksum cliff.
   - When a goal preset does not reduce clock cap or power below stock (`MaxFps` at `400 W >= 360 W` stock), Phase 3 clamps `peakVramGbs >= baseline.VramBandwidthGbs` so a cooler post-Phase-2 pass cannot artificially inflate step-1 gain percentages.
4. **Zero-Dependency Physical Tensor Core (`HMMA`) + Physical RT Core (`VK_KHR_ray_query`) Silicon Coverage:**
   - **Tensor Cores (`sm_80+`):** PTX `.version 8.0` `.target sm_80` compiles directly via `nvcuda.dll` `cuModuleLoadData` on Ampere, Ada, and Blackwell (`sm_120`), executing `mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32` every loop iteration with `0.5f` bounded accumulator decay and folding all 4 FP32 Tensor outputs into the per-thread FNV-1a checksum.
   - **RT Cores (`vulkan-1.dll`):** Dynamically loading `vulkan-1.dll`, filtering `vendorID == 0x10DE` (skipping AM5 Radeon iGPUs), building an 8,192-triangle 4-layer hardware BVH BLAS + TLAS, and dispatching a SPIR-V 1.4 `SPV_KHR_ray_query` compute shader (`SpvCapabilityRayQueryKHR = 4472`, `OpRayQueryProceedKHR = 4477`, `OpRayQueryGetIntersectionPrimitiveIndexKHR = 6023`) exercises physical RT Core ray-triangle traversal concurrently alongside CUDA+Tensor and D3D11 with bounded 5s `VkFence` waits and bit-exact FNV-1a verification across TDR worker respawns.
5. **Shared Custom Water-Loop Thermal Scaling (`Sweet-Spot` vs. `Quiet` vs. `Max FPS`):**
   - On a dual-360mm loop shared by a `9950X3D` and waterblocked `RTX 5080` (`~0.025–0.038 °C/W` coolant rise), full Overnight runs across all 3 goal presets proved massive real-world thermal & bandwidth separation:
     - **Max FPS Overclock** (`+435 MHz` Core / Unlocked / `+2,750 MHz` GDDR7 / `400 W`): **`3,217 MHz @ 1,053.9 mV`**, `875.0 GB/s`, **`369.0 W`**, **`68.3°C`** (`+13.04%` blended / `+23.0%` FP32).
     - **Sweet-Spot Undervolt** (`+615 MHz` Core / `2,820 MHz` Cap / `+4,000 MHz` GDDR7 / `360 W`): **`2,805 MHz @ 860.0 mV` (`-205.0 mV`)**, **`906.3 GB/s` (`+13.66%` real GDDR7 BW!)**, **`192.9 W` (`-97.8 W / -33.6%` vs stock, `-176.1 W` vs Max FPS)**, **`45.9°C` (`-7.7°C`)**, `24,781 GFLOPS` (`+0.51%` faster compute than stock). Proved true GDDR7 ECC-retry knee at **`+4,750 MHz`** (throughput dropped from `920.3 GB/s` at `+4,500` to `821.6 GB/s`) and proved Tensor+FP32 silent checksum detection at `845.7 mV` (Phase 1) and `29m 56s` thermal equilibrium (Phase 4) with zero TDRs.
     - **Quiet / Max Efficiency** (`+660 MHz` Core / `2,535 MHz` Cap / `+500 MHz` GDDR7 / `288 W`): **`2,512 MHz @ 830.0 mV` (`-234.4 mV`)**, **`160.7 W` (`-129.0 W / -44.5%` vs stock, `-208.3 W / -56.4%` vs Max FPS)**, **`41.5°C` (`-12.4°C` vs stock, `-26.8°C` vs Max FPS)**, `89.2%` perf for `+56.6%` GFLOPS/W efficiency.
   - **Phase 3 GDDR7 Hardening & Phase 4 Core-Only Math Backoff:** `RunVramBandwidthCheck` executes a `>= 180 ms` sustained GDDR7 warmup and measures bandwidth with CUDA hardware events (`cuEventRecord` / `cuEventElapsedTime`) across `5 × 19.3 GB` bursts (`75th` percentile). Phase 3 sweeps GDDR7 at uncapped stock Core and confirms any dip/plateau across up to **3 spaced re-probes (`900 ms` apart, `~3.8 s` window)** so transient desktop/WDDM bursts never stop the sweep early (`RTX 5080` verified up to `+6,000 MHz` Mem / `951.7–956.9 GB/s` across `Quiet` & `Sweet-Spot`). Before Phase 4 locks combined clocks in NVML, `ReleaseGpuContexts()` (`"release"` worker op) closes active GPU contexts cleanly, respawns a fresh post-apply worker, re-verifies `soakVram` on transient dips, and backs off **Core only (`-15 MHz`)** (up to 2 steps) on pure non-TDR CUDA math/clock-stretch failures instead of penalizing healthy GDDR7.
   - **Anti-Cheat-Safe GPU Smart Auto-Pilot (`--gpu-smart-daemon`):** Dynamically switches between `Quiet`, `Sweet-Spot`, and `Max FPS` in `< 3 ms` via a warm persistent NVML session registered as an `AtLogOn` interactive-highest ScheduledTask (`-RestartCount 3 -RestartInterval PT1M`, zero UAC popups after 1-click enable, zero DLL injection / zero `ReadProcessMemory` / safe for Vanguard, EAC, BattlEye, VAC). Disposes and refreshes its NVML device handle after `PAUSED_DISCOVERY`, pre-commit guard trips, or Display TDR (`Event 4101`), coordinates cross-directory pauses via the session-wide `Local\UndervoltyGpuDiscoveryActive` mutex, guards P/Invoke calls against corrupted state with clean self-respawn, and uses out-of-band NVML utilization + `NtQuerySystemInformation(8)` per-thread Top-4 CPU saturation + `GetForegroundWindow` + Cap-Normalized GPU Demand (`GpuUtilPct * LiveCoreMhz / MaxCeilingMhz`) with asymmetric hysteresis (`6–8s` upshift vs `40s` mid-game / `12s` desktop idle downshift) to eliminate closed-loop profile hunting, plus dedicated Local AI GDDR7 bandwidth detection (`ollama_llama_server.exe`, `llama-server.exe`, `lm studio.exe`, `comfyui.exe`) and Per-App `.exe` pin overrides.
6. **Bare-Metal Linux RAM-Boot GPU Undervolt Finder (`usb-os/tools/uv-gpustress.c` + `undervolty_gpu_orchestrator.py` + `gpu-runtime.sqfs`):**
   - **Multi-Engine Zero-SDK C Worker (`uv-gpustress`):** Compiled with `gcc -O2 -Wall -Wextra -Werror` and runtime `dlopen` (`libcuda.so.1` + `libvulkan.so.1`), delivering full Windows stress parity on bare-metal Linux: (a) CUDA PTX bounded chaotic FP32 FMA + INT32 ALU + `sm_80+` `HMMA` Tensor Cores with 64-bit FNV-1a verification; (b) `384 MB` (`2 × 192 MB`) GDDR7 bandwidth-knee & bitflip checker (`>= 180 ms` warmup, `5 × 19.3 GB` CUDA hardware-event bursts, `75th` percentile); (c) **Vulkan 1.2 headless offscreen 3D rasterizer** (`1536×1536` `R8G8B8A8_UNORM` + 224-iter `sin`/`cos` fractal fragment shader, zero X11 display); (d) **Vulkan 1.2 physical RT Core BVH traversal** (`VK_KHR_ray_query` + `VK_KHR_acceleration_structure`, 4-layer `8,192`-triangle `VK_FORMAT_R32G32B32_SFLOAT` BLAS/TLAS built with `DEVICE_KHR` size queries, `524,288` rays/dispatch + deterministic 64-bit FNV-1a hit checksum); and (e) **Vulkan Compute fallback** (`amdgpu`/Mesa RADV) with explicit `COMPUTE -> COMPUTE` `vkCmdPipelineBarrier` synchronization and unconditional `vk->queue_lock` queue-submit serialization.
   - **RAM-Staged SquashFS & Console-Safe Driver Loading:** `init` stages `UVDATA:\undervolty\gpu-runtime.sqfs` into `/run/gpu-stage` RAM tmpfs before loop-mounting at `/opt/undervolty/gpu-runtime` (and `undervolty_gpu_orchestrator.py` holds its `O_CLOEXEC` flock in RAM `/tmp`, guaranteeing `0` busy FDs on `/mnt/usb` at reboot), pre-loads `video`, `drm_ttm_helper`, and `nvidia.ko`'s `ecdsa_generic` softdep, manually `mknod`s `/dev/nvidia*` / `/dev/nvidia-uvm*` / `/dev/nvidia-caps/*` in the udev-free initramfs, and loads `nvidia-drm.ko modeset=0 fbdev=0` so UEFI `simpledrm` tty1 remains visible while NVML, CUDA/Tensor, and headless Vulkan 3D/RT operate cleanly (with all 7 `libGLX_nvidia.so.0`-`dlopen`'d XCB libs verified at build time via `LD_DEBUG=libs` + `ld-linux --inhibit-cache`).
   - **Full 5-Phase Orchestrator, XID Fault Recovery, & TUI/Web Parity:** `undervolty_gpu_orchestrator.py` mirrors Windows Phases 0–4 (including Phase 3 3× spaced re-probes, Phase 4 `release` context teardown + Core-only math backoff, `Cap-Before-Shift` / `Zero-Before-Unlock` NVML ordering, `/dev/kmsg` `NVRM: Xid` & `amdgpu` fault detection, NVML session refresh, and atomic `gpu_precommit_guard.json` crash reconciliation), driven live from the Monitor TUI (`[G]`) and Phone Web UI (`/api/gpu/*`) and exporting `.uvgpu.json` (`schemaVersion: 1`) + `GPU_REPORT.md` to `UVDATA`.

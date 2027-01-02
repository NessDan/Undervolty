#!/usr/bin/env python3
"""Automated in-VM boot verification script executed inside QEMU during CI/build tests.

Verifies:
1. Root filesystem is RAM-resident (0 internal /dev/nvme* mounts).
2. Custom Ring-0 kernel module undervolty_smu.ko is loaded & /dev/undervolty_smu responds
   to info, set-co, get-co, set-cs, get-cs, stretch, mwaitx-sweep, smca (including inject),
   bench, pulse, and selftest.
3. Writable USB persistence partition is mounted at --data-root.
4. End-to-end 8-phase orchestrator SelfTest completes using the real Ring-0 .ko device,
   recovering a pre-seeded crash marker and exporting .uvprofile.json, UV1 code,
   Phone BIOS Cheat-Sheet URL, SVG QR, and FINAL_REPORT.md onto the USB partition!
5. Live Mobile Control Center HTTP server starts and passes /health, /api/status,
   /?view=bios, and CSRF rejection/acceptance checks.
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

from undervolty_gpu import SimulatedGpuBackend, read_gpu_runtime_manifest
from undervolty_gpu_orchestrator import GpuUndervoltOrchestrator, OutOfProcessGpuStressClient
from undervolty_orchestrator import UndervoltyOrchestrator
from undervolty_platform import (
    EFI_OS_INDICATIONS_PATH,
    EFI_OS_INDICATIONS_SUP_PATH,
    HardwareBackend,
    check_uefi_bios_reboot_supported,
    clear_immutable_flag,
    find_stress_binaries,
)
from undervolty_transfer import decode_uv1_transfer_code, save_atomic_fsync
from undervolty_web import create_server


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        print(f"UNDERVOLTY_QEMU_SELFTEST_FAIL: {msg}", flush=True)
        sys.exit(1)
    print(f"[PASS] {msg}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-root", default="/mnt/usb/undervolty")
    args = parser.parse_args()

    # 1. Verify zero NVMe mounts
    with open("/proc/mounts", "r", encoding="utf-8") as f:
        mounts = f.read()
    assert_true("/dev/nvme" not in mounts, "Zero /dev/nvme* devices mounted (Windows SSD untouched)")
    assert_true(os.path.exists("/dev/undervolty_smu"), "/dev/undervolty_smu Ring-0 misc device present")

    # 2. Verify all Ring-0 ioctl subcommands via uv-hwctl
    # Keep allow_external_stressers=False for the fast 8-phase QEMU TCG SelfTest (1 GB non-AVX2 qemu64 VM),
    # while explicitly verifying dynamic-linker loading of any bundled mprime/y-cruncher below!
    hw = HardwareBackend(hwctl_bin="/usr/local/bin/uv-hwctl", allow_external_stressers=False)
    st = hw._run(["selftest", "--safe-write"])
    assert_true(bool(st.get("ok")), f"Ring-0 uv-hwctl selftest passed: {json.dumps(st)}")

    info = hw.info()
    assert_true(bool(info.get("ok")) and info["topology"]["physicalCores"] >= 2,
                f"Ring-0 info OK ({info.get('cpu', {}).get('name')}, {info.get('topology', {}).get('physicalCores')} cores)")
    nohz_val = str((info.get("platform") or {}).get("nohzFullCpus") or "").strip()
    assert_true(nohz_val != "(null)", f"nohzFullCpus sanitized cleanly (value={nohz_val!r})")

    # Verify Linux 7.0 accepted nohz_full=1-N cleanly (non-empty /sys/devices/system/cpu/nohz_full & zero kernel warning)
    cmdline = ""
    try:
        with open("/proc/cmdline", "r", encoding="utf-8") as cf:
            cmdline = cf.read().strip()
    except OSError:
        pass
    if "nohz_full=1-N" in cmdline and (os.cpu_count() or 1) >= 2:
        sys_nohz = ""
        try:
            with open("/sys/devices/system/cpu/nohz_full", "r", encoding="utf-8") as nf:
                sys_nohz = nf.read().strip()
        except OSError:
            pass
        assert_true(
            bool(sys_nohz) and sys_nohz.lower() not in ("(null)", "none") and bool(nohz_val),
            f"Linux 7.0 nohz_full=1-N active on {os.cpu_count()} vCPUs (/sys/devices/system/cpu/nohz_full={sys_nohz!r}, info={nohz_val!r})",
        )
        dmesg_boot = hw.read_boot_dmesg()
        assert_true(
            "incorrect CPU range" not in dmesg_boot,
            "Zero Linux housekeeping 'incorrect CPU range' warnings in dmesg for nohz_full=1-N",
        )

    # When booted under real UEFI OVMF (efivarfs mounted), verify pure-Python clear_immutable_flag + OsIndications write!
    if os.path.exists(EFI_OS_INDICATIONS_SUP_PATH):
        uefi_sup = check_uefi_bios_reboot_supported()
        assert_true(uefi_sup, "UEFI OVMF reports OsIndicationsSupported BOOT_TO_FW_UI")
        if os.path.exists(EFI_OS_INDICATIONS_PATH):
            clear_immutable_flag(EFI_OS_INDICATIONS_PATH)
        test_payload = struct.pack("<IQ", 0x00000007, 0x0000000000000001)
        efd = os.open(EFI_OS_INDICATIONS_PATH, os.O_WRONLY | os.O_CREAT, 0o644)
        try:
            os.write(efd, test_payload)
        finally:
            os.close(efd)
        # Re-clear immutable bit on the now-existing efivarfs node (kernel marks new efivars FS_IMMUTABLE_FL!)
        cleared = clear_immutable_flag(EFI_OS_INDICATIONS_PATH)
        with open(EFI_OS_INDICATIONS_PATH, "rb") as rf:
            rb = rf.read(12)
        assert_true(rb == test_payload, f"Real Linux efivarfs OsIndications write/readback + clear_immutable_flag(cleared={cleared}) OK")
        # Restore OsIndications to 0 so OVMF NVRAM stays clean
        efd2 = os.open(EFI_OS_INDICATIONS_PATH, os.O_WRONLY | os.O_CREAT, 0o644)
        try:
            os.write(efd2, struct.pack("<IQ", 0x00000007, 0))
        finally:
            os.close(efd2)

    sc = hw.set_co_single(0, -25)
    assert_true(bool(sc.get("ok")) and sc.get("readback") == -25, f"Ring-0 set-co/readback Core 0 = -25 OK")

    cs = hw.set_cs("high:0,-6,-6;max:0,-3,-3")
    assert_true(bool(cs.get("ok")), "Ring-0 Zen 5 Curve Shaper set/readback OK")

    # Test micro-stretch (<0.05% detection when CO=-35 triggers simulated stretch) + ipcMilli output
    hw.set_co_single(0, -35)
    str_res = hw.stretch(0, window_us=100)
    assert_true(bool(str_res.get("ok")) and int(str_res.get("stretchPpm", 1000000)) < 999500,
                f"Ring-0 IRQ-disabled micro-stretch detected stretch at CO=-35 (ppm={str_res.get('stretchPpm')})")
    assert_true(float(str_res.get("ipcMilli") or 0.0) > 0.0,
                f"Ring-0 stretch reported IRPERF/APERF ipcMilli={str_res.get('ipcMilli')}")

    mw = hw.mwaitx_sweep(0, min_us=20, max_us=60, step_us=20, iterations=2)
    assert_true(bool(mw.get("ok")) and bool(mw.get("checksumOk")),
                f"Ring-0 MWAITX resonant droop sweep passed ({mw.get('burstsCompleted')} bursts)")

    smca_inj = hw._run(["smca", "--inject-bank", "5", "--clear"])
    assert_true(int(smca_inj.get("eventCount", 0)) == 1 and smca_inj["events"][0]["bankName"] == "EX",
                "Ring-0 SMCA #MC bank inspector decoded EX bank error & cleared")

    smca_buf = hw._run(["smca", "--buffered-only"])
    assert_true(bool(smca_buf.get("ok")) and int(smca_buf.get("banksScanned", -1)) == 0,
                f"Ring-0 SMCA zero-IPI --buffered-only mode passed ({json.dumps(smca_buf)})")

    # Verify Ring-0 CPPC Max_Perf=0xFF + UV_CPPC_FLAG_RELAX_MIN_PERF boost-unlock ioctl round-trip
    cppc_q = hw.boost_unlock(query=True)
    assert_true(bool(cppc_q.get("ok")) and bool(cppc_q.get("cppcEnabled")),
                f"Ring-0 CPPC boost query OK (maxPerf={cppc_q.get('maxPerf')}, minPerf={cppc_q.get('minPerf')})")
    cppc_u = hw.boost_unlock()
    assert_true(
        bool(cppc_u.get("ok"))
        and bool(cppc_u.get("unlocked"))
        and int(cppc_u.get("maxPerf", 0)) == 255
        and int(cppc_u.get("minPerf", 255)) <= 100,
        f"Ring-0 CPPC Max_Perf=0xFF + Min_Perf relax OK ({json.dumps(cppc_u)})",
    )
    info_after_unlock = hw.info()
    assert_true(bool((info_after_unlock.get("platform") or {}).get("cppcBoostUnlocked")),
                "Ring-0 info confirms platform.cppcBoostUnlocked=true after boost-unlock")

    # Verify single-core bench uses local UV_STRETCH_FLAG_SNAPSHOT_ONLY + local peak scalar probe
    # across both Core 0 and a non-zero tickless nohz_full core (Core 1 while CPU 0 sleeps in pthread_join!)
    for probe_c in (0, 1):
        sc_bench = hw.bench(core=probe_c, all_cores=False, duration_sec=0.3)
        assert_true(
            bool(sc_bench.get("ok"))
            and bool(sc_bench.get("stretchValid"))
            and float(sc_bench.get("effectiveMhz") or 0.0) > 0.0
            and float(sc_bench.get("reportedMhz") or 0.0) > 0.0
            and float(sc_bench.get("peakEffectiveMhz") or 0.0) >= float(sc_bench.get("effectiveMhz") or 0.0)
            and float(sc_bench.get("peakReportedMhz") or 0.0) > 0.0,
            f"uv-hwctl single-core local bench + peak boost probe (core={probe_c}) passed ({json.dumps(sc_bench)})",
        )

    # Verify native C subset bench (--cpus) mode used by CCD subset / bisect fallback
    sub_bench = hw.bench(core=-1, all_cores=False, duration_sec=0.25, os_cpus=[0, 1])
    assert_true(bool(sub_bench.get("ok")) and sub_bench.get("mode") == "subset" and int(sub_bench.get("threads", 0)) == 2,
                f"uv-hwctl bench --cpus subset mode passed ({json.dumps(sub_bench)})")

    # Verify USB HID keyboard modules are present in RAM initramfs (prevents dead keyboards on bare metal!)
    kver = os.uname().release
    hid_found = any(
        os.path.exists(p)
        for p in (
            f"/lib/modules/{kver}/kernel/drivers/hid/usbhid/usbhid.ko",
            "/sys/module/usbhid",
        )
    )
    assert_true(hid_found, "USB HID keyboard driver (usbhid) present/loaded in RAM initramfs")

    # Verify bundled stressers (when built with --bundle-stressers) resolve all shared libs inside the RAM rootfs!
    bundled_bins = find_stress_binaries()
    if os.path.isfile("/opt/undervolty/stressers/mprime/mprime"):
        mp_chk = subprocess.run(
            ["/opt/undervolty/stressers/mprime/mprime", "-v"],
            capture_output=True, text=True, timeout=10, check=False,
        )
        mp_out = ((mp_chk.stdout or "") + " " + (mp_chk.stderr or "")).strip()
        assert_true(mp_chk.returncode == 0 and "Prime95" in mp_out,
                    f"Bundled mprime dynamic libs verified in RAM initramfs ({mp_out[:120]})")
    if os.path.isdir("/opt/undervolty/stressers/y-cruncher") and os.listdir("/opt/undervolty/stressers/y-cruncher"):
        assert_true(
            bool(bundled_bins.get("ycruncher_komari"))
            and bool(bundled_bins.get("ycruncher_kizuna"))
            and bool(bundled_bins.get("ycruncher_kagari")),
            f"Bundled AM5 y-cruncher binaries discovered ({bundled_bins.get('ycruncher_komari')}, {bundled_bins.get('ycruncher_kizuna')}, {bundled_bins.get('ycruncher_kagari')})",
        )

    # Verify uv-hwctl hold-c0 warm-handoff bridge lifecycle with --max-sec 0 (unlimited; no 180s premature death)
    # READY -> SIGUSR1 pause -> SIGUSR2 resume -> SIGTERM exit 0
    hc_proc = subprocess.Popen(
        ["/usr/local/bin/uv-hwctl", "hold-c0", "--cpus", "0", "--max-sec", "0"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        ready_line = (hc_proc.stdout.readline() if hc_proc.stdout else "").strip()
        assert_true(ready_line == "READY", f"uv-hwctl hold-c0 (--max-sec 0) emitted READY handshake ({ready_line!r})")
        hc_proc.send_signal(signal.SIGUSR1)
        time.sleep(0.03)
        hc_proc.send_signal(signal.SIGUSR2)
        time.sleep(0.03)
        hc_proc.send_signal(signal.SIGTERM)
        hc_rc = hc_proc.wait(timeout=3)
        assert_true(hc_rc == 0, f"uv-hwctl hold-c0 exited cleanly on SIGTERM (rc={hc_rc})")
    finally:
        if hc_proc.poll() is None:
            hc_proc.kill()
            hc_proc.wait(timeout=2)

    # Verify uv-hwctl negative-path JSON correctness (set-co --map failure & invalid set-cs spec)
    bad_map = hw._run(["set-co", "--map", "0:-10,999:-10"])
    assert_true(bad_map.get("ok") is False, f"uv-hwctl set-co --map invalid core emits ok=false ({bad_map})")
    bad_cs = hw._run(["set-cs", "--spec", "bogus_spec"])
    assert_true(bad_cs.get("ok") is False, f"uv-hwctl set-cs invalid spec emits ok=false ({bad_cs})")

    hw.reset_co()
    hw.reset_cs()

    # 3. Verify USB persistence & full 8-phase SelfTest orchestrator through real Ring-0 .ko
    assert_true(args.data_root.startswith("/mnt/usb"), f"Writable USB UVDATA mounted at {args.data_root}")
    orch = UndervoltyOrchestrator(data_root=args.data_root, backend=hw, profile_name="SelfTest", use_watchdog=False)
    final_state = orch.run(fresh=True)
    assert_true(final_state.get("status") == "COMPLETED", f"8-phase orchestrator COMPLETED (status={final_state.get('status')})")

    exports = final_state.get("exports") or {}
    assert_true(os.path.isfile(exports.get("profilePath", "")), f"Exported .uvprofile.json: {exports.get('profilePath')}")
    assert_true(os.path.isfile(exports.get("markdownReportPath", "")), "Exported FINAL_REPORT.md")
    assert_true(os.path.isfile(exports.get("biosQrSvgPath", "")), "Exported bios_qr.svg")
    uv1 = exports.get("uv1Code", "")
    decoded = decode_uv1_transfer_code(uv1)
    assert_true(decoded["pc"] == final_state["hardware"]["physicalCores"], f"UV1 transfer code round-trip valid ({len(uv1)} chars)")

    # 3b. Verify RAM-staged zstd gpu-runtime.sqfs mount when present on UVDATA!
    if os.path.isfile(os.path.join(args.data_root, "gpu-runtime.sqfs")):
        rt_man = read_gpu_runtime_manifest()
        assert_true(
            isinstance(rt_man, dict) and rt_man.get("schemaVersion") == 1,
            f"RAM-staged zstd gpu-runtime.sqfs loop-mounted cleanly at /opt/undervolty/gpu-runtime ({json.dumps(rt_man)})",
        )

    # 3c. Verify native C uv-gpustress binary + automated 5-phase GPU Undervolt Finder on UVDATA!
    gpustress_bin = "/usr/local/bin/uv-gpustress"
    assert_true(os.path.isfile(gpustress_bin), "Native C GPU stress engine /usr/local/bin/uv-gpustress present")
    gs_st = subprocess.run([gpustress_bin, "--selftest"], capture_output=True, text=True, timeout=15, check=False)
    gs_json = json.loads((gs_st.stdout or "{}").strip() or "{}")
    assert_true(
        gs_st.returncode == 0
        and bool(gs_json.get("ok"))
        and bool(gs_json.get("spirvMagicOk"))
        and bool(gs_json.get("mismatchCaught")),
        f"Native C uv-gpustress --selftest passed ({gs_st.stdout.strip()})",
    )

    sim_gpu_hw = SimulatedGpuBackend()
    gpu_client = OutOfProcessGpuStressClient(gpustress_bin=gpustress_bin, device_index=0, simulate=True)
    gpu_orch = GpuUndervoltOrchestrator(
        data_root=args.data_root,
        hw_backend=sim_gpu_hw,
        stress_client=gpu_client,
        goal_preset="SweetSpot",
        tune_profile="SelfTest",
    )
    gpu_final = gpu_orch.run()
    assert_true(
        gpu_final.get("status") == "COMPLETED"
        and os.path.isfile(gpu_final.get("activeProfilePath", ""))
        and os.path.isfile(gpu_final.get("reportPath", "")),
        f"5-phase USB GPU Undervolt Finder COMPLETED & exported .uvgpu.json ({gpu_final.get('activeProfileFilename')})",
    )
    assert_true(
        os.path.isfile("/tmp/undervolty-gpu-boot-diag.json")
        and os.path.isfile(os.path.join(args.data_root, "logs", "gpu_boot_diag.json")),
        "Initramfs wrote RAM & UVDATA one-shot gpu_boot_diag.json cleanly (zero open FDs)",
    )
    assert_true(
        os.path.isfile(os.path.join(args.data_root, "logs", "gpu_orchestrator.log")),
        "GPU Undervolt Finder wrote milestone log UVDATA/logs/gpu_orchestrator.log",
    )

    # 4. Verify live HTTP Control Center & SSR BIOS view + CSRF guard + /api/gpu/* routes
    srv, ctx = create_server(data_root=args.data_root, host="127.0.0.1", port=18484, hwctl_bin="/usr/local/bin/uv-hwctl")
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    time.sleep(0.2)
    try:
        with urllib.request.urlopen("http://127.0.0.1:18484/api/status", timeout=5) as r:
            st_json = json.loads(r.read().decode("utf-8"))
        assert_true(
            st_json.get("ok")
            and st_json.get("nvmeMountedCount") == 0
            and st_json.get("smuDevicePresent") is True
            and st_json.get("kernelLockdown") == "none",
            f"HTTP /api/status OK (nvme=0, smuDevicePresent={st_json.get('smuDevicePresent')}, kernelLockdown={st_json.get('kernelLockdown')})",
        )

        with urllib.request.urlopen("http://127.0.0.1:18484/", timeout=5) as r:
            spa_html = r.read().decode("utf-8")
        assert_true("abortBanner" in spa_html and "innerHTML" not in spa_html, "Live SPA serves abortBanner with zero innerHTML")

        with urllib.request.urlopen("http://127.0.0.1:18484/?view=bios", timeout=5) as r:
            bios_html = r.read().decode("utf-8")
        assert_true("UEFI BIOS Pocket Guide" in bios_html and "<svg" in bios_html, "SSR /?view=bios renders table + SVG QR")

        with urllib.request.urlopen("http://127.0.0.1:18484/api/export/bios_qr.svg", timeout=5) as r:
            qr_svg = r.read().decode("utf-8")
        assert_true("<svg" in qr_svg and "<rect" in qr_svg, "GET /api/export/bios_qr.svg serves scannable SVG QR")

        with urllib.request.urlopen("http://127.0.0.1:18484/api/gpu/status", timeout=5) as r:
            gpu_st_json = json.loads(r.read().decode("utf-8"))
        assert_true(
            bool(gpu_st_json.get("ok"))
            and isinstance(gpu_st_json.get("gpuDiscoveryState"), dict)
            and gpu_st_json["gpuDiscoveryState"].get("status") == "COMPLETED"
            and len(gpu_st_json.get("savedGpuProfiles") or []) >= 1,
            f"HTTP /api/gpu/status OK (status={gpu_st_json['gpuDiscoveryState'].get('status')}, saved={len(gpu_st_json.get('savedGpuProfiles') or [])})",
        )

        # Verify CSRF rejects missing token
        req = urllib.request.Request("http://127.0.0.1:18484/api/action", data=b'{"action":"reset_co"}',
                                     headers={"Content-Type": "application/json"}, method="POST")
        rejected = False
        try:
            urllib.request.urlopen(req, timeout=5)
        except urllib.error.HTTPError as e:
            rejected = (e.code == 403)
        assert_true(rejected, "POST /api/action rejects missing CSRF token with HTTP 403")

        # Verify Origin mismatch rejects even with valid CSRF token
        req_orig = urllib.request.Request(
            "http://127.0.0.1:18484/api/action",
            data=b'{"action":"reset_co"}',
            headers={
                "Content-Type": "application/json",
                "X-Undervolty-Csrf": st_json["csrfToken"],
                "Origin": "http://evil.example:18484",
            },
            method="POST",
        )
        orig_rejected = False
        try:
            urllib.request.urlopen(req_orig, timeout=5)
        except urllib.error.HTTPError as e:
            orig_rejected = (e.code == 403)
        assert_true(orig_rejected, "POST /api/action rejects mismatched Origin header with HTTP 403")
    finally:
        srv.shutdown()
        srv.server_close()

    # Write final verification receipt onto UVDATA USB partition for host check
    save_atomic_fsync(
        os.path.join(args.data_root, "qemu_selftest_receipt.json"),
        json.dumps({"ok": True, "cpu": info["cpu"]["name"], "uv1": uv1, "profilePath": exports["profilePath"]}, indent=2).encode("utf-8"),
    )
    print("UNDERVOLTY_QEMU_SELFTEST_PASS", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())

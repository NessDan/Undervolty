#!/usr/bin/env python3
"""Comprehensive automated unit & integration tests for Undervolty USB Python suite.

Tests:
1. Pure-Python QR encoder (V1-V12), ANSI half-block, SVG, and /b?... Phone BIOS URL.
2. Offline UV1:... codec round-trip + negative edge cases (aborted state, corrupt payload).
3. Full 8-phase Dual-CCD Zen 5 9950X3D orchestrator with simulated hard crash -> USB
   pre-commit crash recovery -> auto-resume -> completion + all USB exports.
4. Ring-0 <0.05% clock-stretch knee capping, inline Phase 2 micro-stretch/IPC gate, & SMCA backoff.
5. CPPC-aware decelerating Phase 2, Phase 5b Curve Shaper per-core ceiling invariant + Med polish,
   and Dual-CCD +200 MHz automatic +1 CO safety buffer.
6. Pre-flight RAM/EXPO baseline failure abort & thermal cap abort (refuses UV1/profile export).
7. Zen 4 Curve Shaper graceful skip vs Zen 5 Curve Shaper tuning.
8. A/B Stock vs Tuned benchmark mode, pure-Python clear_immutable_flag(), & Wi-Fi validation.
9. Live Mobile HTTP Control Center (/health, /api/status, /?view=bios, /api/export/bios_qr.svg,
   .uvprofile.json download, security headers, CSRF & Origin mismatch 403 guard).
10. Monitor TUI dashboard & fullscreen QR rendering.
"""

from __future__ import annotations

import ctypes
import errno
import hashlib
import http.server
import io
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
import urllib.error
import urllib.request

APP_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "app"))
sys.path.insert(0, APP_DIR)

from undervolty_gpu import (
    NVML_CLOCK_GRAPHICS,
    NVML_CLOCK_MEM,
    NVML_CLOCK_OFFSET_V1_SIZE,
    NVML_CLOCK_OFFSET_V1_VERSION,
    NVML_ERROR_INVALID_ARGUMENT,
    NVML_ERROR_NOT_SUPPORTED,
    NVML_SUCCESS,
    NvmlClockOffsetV1,
    NvmlGpuBackend,
    SimulatedGpuBackend,
    build_amdgpu_pp_od_commands,
    build_uvgpu_profile,
    check_kernel_gpu_faults_since,
    compute_gpu_delta_summary,
    compute_gpu_preset_targets,
    enumerate_pci_gpus,
    export_uvgpu_profile,
    list_saved_uvgpu_profiles,
    parse_amdgpu_pp_od_clk_voltage,
    probe_amdgpu_sysfs,
    probe_usb_gpu_status,
    read_gpu_boot_diag,
)
from undervolty_gpu_orchestrator import (
    GpuOrchestratorLock,
    GpuUndervoltOrchestrator,
    OutOfProcessGpuStressClient,
    SimulatedGpuStressClient,
    append_gpu_orchestrator_log,
    arm_gpu_precommit_guard,
    get_gpu_live_path,
    get_gpu_lock_path,
    get_gpu_stop_flag_path,
    is_gpu_orchestrator_running,
    load_gpu_precommit_guard,
    load_gpu_state,
    read_gpu_live_heartbeat,
    reconcile_gpu_state,
    request_gpu_stop,
    run_standalone_gpu_stress,
    save_gpu_state,
    write_gpu_live_heartbeat,
    write_initial_starting_gpu_state,
)
from undervolty_net import (
    _is_wpa_supplicant_pid,
    _stop_wpa_pidfile,
    auto_connect_saved_wifi,
    build_wpa_supplicant_conf,
    connect_wifi,
    invalidate_ipv4_cache,
    list_ipv4_addresses,
)
from undervolty_orchestrator import (
    PROFILES,
    PauseRequested,
    UndervoltyOrchestrator,
    compute_curve_shaper_caps,
    compute_curve_shaper_ceiling,
    estimate_usb_profile_minutes,
    format_co_map_fingerprint,
    get_all_usb_profile_estimates,
    get_ccd_preferred_cores,
    get_phase2_next_negative_probe,
    resolve_recommended_safety_buffer,
)
from undervolty_platform import (
    C0WarmHandoffScope,
    FS_IMMUTABLE_FL,
    FS_IOC_GETFLAGS,
    FS_IOC_SETFLAGS,
    HardwareBackend,
    MPRIME_ERROR_RE,
    OrchestratorLock,
    SimHardwareBackend,
    YCRUNCHER_ERROR_RE,
    attribute_smca_events,
    build_ycruncher_stress_cfg,
    clear_bench_ab_status,
    clear_control_commands,
    clear_immutable_flag,
    decode_smca_ipid,
    diff_smca_events,
    extract_ycruncher_subtest_from_workload,
    find_k10temp_hwmon_path,
    find_stress_binaries,
    get_all_online_cpus,
    get_cpu_family,
    get_cpu_isa_flags,
    get_kernel_lockdown_mode,
    get_orchestrator_lock_path,
    is_orchestrator_running,
    parse_cpulist,
    parse_dmesg_mce_events,
    parse_mprime_failing_core_hint,
    parse_mprime_failing_cores,
    parse_ycruncher_failing_subtest,
    quiesce_usb_mounts_readonly,
    read_auto_resume_status,
    read_bench_ab_status,
    read_control_command,
    read_hwmon_telemetry,
    strip_ansi_escapes,
    write_bench_ab_status,
    write_control_command,
)
from undervolty_qr import build_bios_cheat_url, encode_qr, render_ansi_halfblock, render_svg
from undervolty_transfer import (
    PRECOMMIT_SLOT_BYTES,
    assert_telemetry_payload_has_no_pii,
    build_anonymous_telemetry_payload,
    build_preflight_advisor,
    build_uvprofile_object,
    can_run_ab_benchmark,
    compute_ab_summary,
    compute_anonymous_chip_hash,
    decode_uv1_transfer_code,
    encode_uv1_transfer_code,
    export_all_usb_artifacts,
    format_elapsed_human,
    get_telemetry_consent,
    get_vendor_bios_guide,
    load_state_resilient,
    read_precommit_slot,
    resolve_state_elapsed_seconds,
    save_atomic_fsync,
    scan_matching_usb_profiles,
    select_peak_boost_candidate_core,
    select_top_boost_core,
    set_telemetry_consent,
    should_show_preflight_wizard,
    submit_anonymous_telemetry,
    summarize_crash_counts,
    vf_demand_basis_co,
    write_precommit_slot,
)
from undervolty_tui import render_dashboard_frame, render_gpu_dashboard_frame
from undervolty_web import ControlCenterContext, create_server, render_spa_html


class TestQrAndBiosUrl(unittest.TestCase):
    def test_qr_versions_and_renderers(self) -> None:
        for payload in (
            "http://192.168.1.42:8484",
            build_bios_cheat_url([-25, -22, -30, -18, -28, -24, -20, -26, -24, -22, -26, -20, -25, -23, -27, -19],
                                 mb_vendor="ASUSTeK COMPUTER INC.", thermal_cap_c=90, pbo_ppt=200,
                                 cpu_name="AMD Ryzen 9 9950X3D 16-Core Processor",
                                 curve_shaper_spec="H-6,M-3", profile_label="9950X3D USB Standard",
                                 share_code="ABCD-EFGH"),
        ):
            mat = encode_qr(payload)
            self.assertEqual(len(mat), len(mat[0]))
            self.assertGreaterEqual(len(mat), 21)
            ansi = render_ansi_halfblock(mat)
            self.assertGreater(len(ansi), 10)
            svg = render_svg(mat)
            self.assertIn("<svg", svg)
            self.assertIn("<rect", svg)

    def test_bios_url_hex_encoding(self) -> None:
        url = build_bios_cheat_url(
            [-30, 0, 5],
            mb_vendor="MSI",
            thermal_cap_c=90,
            cpu_name="AMD Ryzen 7 9800X3D",
            curve_shaper_spec="med:0,-9,-9;high:0,-12,-12;max:0,-9,-9",
        )
        self.assertIn("v=M", url)
        # -30 + 128 = 98 = 0x62, 0 + 128 = 0x80, 5 + 128 = 0x85
        self.assertIn("h=628085", url)
        self.assertIn("t=90", url)
        self.assertIn("cpu=9800X3D", url)
        # 38-char 3-band Curve Shaper spec must NOT be truncated at 36 chars!
        self.assertIn("cs=med%3A0%2C-9%2C-9%3Bhigh%3A0%2C-12%2C-12%3Bmax%3A0%2C-9%2C-9", url)


class TestOrchestratorAndExports(unittest.TestCase):
    def test_dual_ccd_zen5_with_crash_recovery_and_exports(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-9950x3d-") as td:
            sim = SimHardwareBackend(
                true_limits=[-30, -26, -34, -22, -32, -28, -24, -20, -28, -24, -30, -22],
                stretch_knees=[-28, -26, -26, -22, -30, -28, -24, -20, -26, -24, -28, -22],
                arch_gen="Zen5",
                is_x3d=True,
                dual_ccd=True,
                hard_crash_core=3,
                hard_crash_at_or_below=-24,
                smca_error_core=7,
                smca_error_at_or_below=-22,
                cs_high_limit=-9,
                cs_max_limit=-6,
            )
            orch1 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)

            # First run hits simulated hard crash on Core 3 -> pre-commit marker remains on USB!
            crashed = False
            try:
                orch1.run(fresh=True)
            except SystemError as e:
                crashed = "SIMULATED_HARD_CRASH_REBOOT" in str(e)
            self.assertTrue(crashed, "Expected simulated hard crash on Core 3")
            self.assertTrue(os.path.isfile(os.path.join(td, "state", "precommit_marker.json")))

            # Second run (simulating 8-second RAM reboot!) recovers pre-commit marker and completes!
            orch2 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch2.run(fresh=False)
            self.assertEqual(state["status"], "COMPLETED")
            self.assertFalse(os.path.exists(os.path.join(td, "state", "precommit_marker.json")))

            # Verify crash recovery blamed Core 3
            self.assertEqual(state["cores"]["3"]["hardCrashes"], 1)
            self.assertGreaterEqual(len([e for e in state["crashHistory"] if e["type"] == "HARD_CRASH"]), 1)

            # Verify <0.05% clock-stretch knee capped Core 2 (rough ~ -34, stretch knee = -26 -> final >= -24)
            self.assertGreaterEqual(state["cores"]["2"]["perfKnee"], -28)

            # Verify SMCA error caught on Core 7
            self.assertGreaterEqual(state["cores"]["7"]["smcaErrors"], 1)

            # Verify Zen 5 Curve Shaper runs on buffered finalRecommendedCo (min=-28 -> -40-(-28)=-12 -> raw -12, final -9),
            # caps Max=0 on +200 MHz Dual-CCD, and strictly satisfies the per-core safety floor invariant for every core!
            cs = state["curveShaper"]
            self.assertTrue(cs["tuned"])
            self.assertTrue(cs["probeVerified"])
            self.assertEqual(cs["skippedReason"], "")
            self.assertEqual(cs["medFreqRaw"], -12)
            self.assertEqual(cs["medFreqFinal"], -9)
            self.assertEqual(cs["maxFreqFinal"], 0)
            self.assertIsNotNone(cs["limitingCore"])
            self.assertIn("med:0,-9,-9", cs["spec"])
            buf_co = int(state["safetyBufferCo"])
            for cid_s, c_obj in state["cores"].items():
                neg_fails = [int(x) for x in (c_obj.get("failedOffsets") or []) if int(x) < 0]
                if neg_fails:
                    max_f = max(neg_fails)
                    eff_hi = int(c_obj["finalRecommendedCo"]) + int(cs["highFreqFinal"])
                    self.assertGreaterEqual(
                        eff_hi,
                        max_f + buf_co + 1,
                        f"Core {cid_s} violated CS High safety invariant: {eff_hi} < {max_f + buf_co + 1}",
                    )

            # Verify exports: .uvprofile.json, UV1, BIOS QR URL, SVG, Markdown, HTML
            ex = state["exports"]
            self.assertTrue(os.path.isfile(ex["profilePath"]))
            self.assertTrue(os.path.isfile(ex["markdownReportPath"]))
            self.assertTrue(os.path.isfile(ex["htmlReportPath"]))
            self.assertTrue(os.path.isfile(ex["biosQrSvgPath"]))

            uv1 = ex["uv1Code"]
            self.assertTrue(uv1.startswith("UV1:"))
            dec = decode_uv1_transfer_code(uv1)
            self.assertEqual(dec["pc"], 12)
            self.assertEqual(len(dec["co"]), 12)
            self.assertEqual(dec["cs"], state["curveShaper"]["spec"])

            # Test A/B Benchmark standalone mode on completed state
            ab = orch2.run_benchmark_ab_only()
            self.assertTrue(ab["ok"])
            self.assertGreater(ab["tuned"]["allCoreBench"]["totalScoreOpsPerSec"],
                               ab["stock"]["allCoreBench"]["totalScoreOpsPerSec"])

    def test_zen4_skips_curve_shaper(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-zen4-") as td:
            sim = SimHardwareBackend(true_limits=[-24, -22, -26, -20], arch_gen="Zen4", is_x3d=False, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch.run(fresh=True)
            self.assertEqual(state["status"], "COMPLETED")
            self.assertFalse(state["curveShaper"]["supported"])
            self.assertFalse(state["curveShaper"]["tuned"])

    def test_baseline_ram_failure_aborts_and_blocks_uv1(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-ramfail-") as td:
            sim = SimHardwareBackend(true_limits=[-20, -20], fail_baseline_ram=True, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch.run(fresh=True)
            self.assertEqual(state["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(state["abortCategory"], "BASELINE_RAM_UNSTABLE")
            with self.assertRaises(ValueError):
                encode_uv1_transfer_code(state)

    def test_thermal_cap_abort(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-therm-") as td:
            sim = SimHardwareBackend(true_limits=[-20, -20], thermal_trip=True, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch.run(fresh=True)
            self.assertEqual(state["status"], "ABORTED_THERMAL_LIMIT")

    def test_uv1_corrupt_inputs_rejected(self) -> None:
        for bad in ("", "UV2:abc", "UV1:!!!invalid!!!", "UV1:AAAA"):
            with self.assertRaises(Exception):
                decode_uv1_transfer_code(bad)

    def test_phase2_resume_sign_order_never_retests_below_highest_failure(self) -> None:
        """Regression: failedOffsets={-30, -24} must treat -24 (max) as worst_fail, never -30 (min)."""
        with tempfile.TemporaryDirectory(prefix="uv-test-p2sign-") as td:
            probed_c0 = []

            class RecordingSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    if core == 0:
                        probed_c0.append(offset)
                    return super().isolate_co(core, offset)

            sim = RecordingSim(true_limits=[-22, -26], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch._init_fresh_state(sim.info())
            state["baseline"] = {"ramGatePassed": True, "allCoreBench": {}, "perCoreBench": {}}
            state["currentPhase"] = "Phase2_BinarySearch"
            state["cores"]["0"]["failedOffsets"] = [-30, -24]
            orch.state = state
            orch.save_state()

            res = orch.run(fresh=False)
            self.assertEqual(res["status"], "COMPLETED")
            # Must NEVER probe at or below -24 during Phase 2 recovery!
            bad_probes = [v for v in probed_c0 if v <= -24]
            self.assertEqual(bad_probes, [], f"Re-probed at or below highest failure -24: {probed_c0}")

    def test_phase4_and_phase6_never_infinite_loop_on_persistent_failure(self) -> None:
        """Regression: persistent failures in Phase 4 or Phase 6 must abort cleanly, never spin forever."""
        with tempfile.TemporaryDirectory(prefix="uv-test-p4inf-") as td:
            class Phase4AlwaysFailSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None):
                    if workload == "ycruncher_kizuna" and core_index == 0:
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 70.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog)

            sim4 = Phase4AlwaysFailSim(true_limits=[-20, -20], hard_crash_core=-1)
            orch4 = UndervoltyOrchestrator(data_root=td, backend=sim4, profile_name="SelfTest", use_watchdog=False)
            st4 = orch4.run(fresh=True)
            self.assertEqual(st4["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(st4["abortCategory"], "CORE_FREQUENCY_CEILING")

        with tempfile.TemporaryDirectory(prefix="uv-test-p6inf-") as td:
            class Phase6AlwaysFailSim(SimHardwareBackend):
                def __init__(self):
                    super().__init__(true_limits=[-20, -20], hard_crash_core=-1)
                    self.in_soak = False

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None):
                    if workload == "ycruncher_kagari" and core_index == -1:
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 70.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog)

            sim6 = Phase6AlwaysFailSim()
            orch6 = UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False)
            st6 = orch6.run(fresh=True)
            self.assertEqual(st6["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(st6["abortCategory"], "SOAK_INSTABILITY")

    def test_stale_pause_command_cleared_and_flock_blocks_duplicate_runner(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-lock-") as td:
            # Stale pause command written before start must NOT pause a fresh run
            cmd_path = os.path.join(td, "control", "command.json")
            save_atomic_fsync(cmd_path, json.dumps({"action": "pause"}).encode("utf-8"))
            sim = SimHardwareBackend(true_limits=[-22, -20], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch.run(fresh=True)
            self.assertEqual(st["status"], "COMPLETED")
            self.assertFalse(is_orchestrator_running(td))

            # Holding OrchestratorLock must block a second orchestrator instance
            lock = OrchestratorLock(td)
            self.assertTrue(lock.acquire())
            try:
                self.assertTrue(is_orchestrator_running(td))
                orch2 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
                with self.assertRaises(RuntimeError):
                    orch2.run(fresh=True)
            finally:
                lock.release()
            self.assertFalse(is_orchestrator_running(td))

    def test_ycruncher_config_error_regex_and_binary_discovery(self) -> None:
        """Regression: y-cruncher uses config files (not -T:KZN), and 'Total Errors: 0' must NOT trigger CALC_ERROR."""
        cfg = build_ycruncher_stress_cfg("ycruncher_kizuna", [2, 3], 30.0)
        self.assertIn('Action : "StressTest"', cfg)
        self.assertIn("LogicalCores : [2 3]", cfg)
        self.assertIn('"VT3"', cfg)
        self.assertIn('StopOnError : "true"', cfg)

        # Clean y-cruncher output contains 'Total Errors: 0', '0 error(s) detected', 'StopOnError'
        clean_out = "StopOnError : true\nTest Passed!\nTotal Errors: 0\n0 error(s) detected\n"
        self.assertIsNone(YCRUNCHER_ERROR_RE.search(clean_out))
        for bad_out in (
            "Hardware Error: Checksum Mismatch!",
            "Coefficient is too large",
            "Total Errors: 1",
            "1 error(s) detected",
            "FATAL ERROR: Rounding was 0.5, expected less than 0.4",
        ):
            self.assertIsNotNone(YCRUNCHER_ERROR_RE.search(bad_out), f"Failed to detect: {bad_out}")

        # Verify nested Binaries/22-ZN4 ~ Kizuna & 19-ZN2 ~ Kagari discovery + execution via mock script
        with tempfile.TemporaryDirectory(prefix="uv-test-yc-") as td:
            yc_dir = os.path.join(td, "y-cruncher v0.8.6-static")
            bin_dir = os.path.join(yc_dir, "Binaries")
            os.makedirs(bin_dir, exist_ok=True)
            kzn = os.path.join(bin_dir, "22-ZN4 ~ Kizuna")
            with open(kzn, "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\necho 'StopOnError : true'\necho 'Total Errors: 0'\nexit 0\n")
            os.chmod(kzn, 0o755)
            found = find_stress_binaries(extra_dirs=[td])
            self.assertEqual(found["ycruncher_kizuna"], kzn)

            # End-to-end mock execution verifying CLI args, config file, clean pass, and affinity restoration!
            args_log = os.path.join(td, "yc_args.txt")
            with open(kzn, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import os, sys\n"
                    f"with open({args_log!r}, 'w') as o:\n"
                    "    o.write('ARGS=' + ' '.join(sys.argv[1:]) + '\\n')\n"
                    "    o.write('AFF=' + str(len(os.sched_getaffinity(0))) + '\\n')\n"
                    "    cfg_p = sys.argv[-1]\n"
                    "    o.write(open(cfg_p).read())\n"
                    "print('StopOnError : true')\n"
                    "print('Total Errors: 0')\n"
                )
            os.chmod(kzn, 0o755)

            mp = os.path.join(td, "mprime")
            mp_log = os.path.join(td, "mp_args.txt")
            with open(mp, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import os, signal, sys, time\n"
                    "signal.signal(signal.SIGTERM, lambda s, fr: sys.exit(0))\n"
                    "wdir = [a[2:] for a in sys.argv[1:] if a.startswith('-W')][0]\n"
                    f"with open({mp_log!r}, 'w') as o:\n"
                    "    o.write(open(os.path.join(wdir, 'prime.txt')).read())\n"
                    "    o.write(open(os.path.join(wdir, 'local.txt')).read())\n"
                    "print('Self-test 4096K passed!')\n"
                    "sys.stdout.flush()\n"
                    "while True:\n"
                    "    time.sleep(0.05)\n"
                )
            os.chmod(mp, 0o755)

            class StubHwBackend(HardwareBackend):
                def __init__(self):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.stress_bins = find_stress_binaries(extra_dirs=[td])

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0}

                def telemetry(self):
                    return {"ok": True, "tctlC": 55.0}

            # Pin parent process to CPU 0 to prove all-core child restores full CPU affinity!
            orig_aff = os.sched_getaffinity(0)
            all_online = get_all_online_cpus()
            try:
                os.sched_setaffinity(0, {all_online[0]})
                hb = StubHwBackend()
                r_yc = hb.run_workload("ycruncher_kizuna", [], -1, 1.0, 90.0)
                self.assertTrue(r_yc["passed"], f"Clean mock y-cruncher failed: {r_yc}")
                self.assertEqual(r_yc["engine"], "y-cruncher")
                with open(args_log, encoding="utf-8") as f_yc:
                    yc_seen = f_yc.read()
                self.assertIn("ARGS=pause:-2 skip-warnings config ", yc_seen)
                self.assertIn('Action : "StressTest"', yc_seen)
                self.assertIn(f"AFF={len(all_online)}", yc_seen)

                r_mp = hb.run_workload("mprime_blend", [], -1, 1.0, 90.0)
                self.assertTrue(r_mp["passed"], f"Clean mock mprime failed: {r_mp}")
                with open(mp_log, encoding="utf-8") as f_mp:
                    mp_seen = f_mp.read()
                self.assertIn("TortureCores=", mp_seen)
                self.assertIn("AffinityVerbosityTorture=2", mp_seen)
                self.assertNotIn("TortureThreads=", mp_seen)
            finally:
                os.sched_setaffinity(0, orig_aff)

    def test_qr_versions_v11_v12_for_32core_urls(self) -> None:
        url32 = build_bios_cheat_url(
            [-20 - (i % 10) for i in range(32)],
            mb_vendor="ASUS", thermal_cap_c=90, pbo_ppt=350, bclk_mhz=102.5,
            cpu_name="AMD Ryzen Threadripper 9970X",
            curve_shaper_spec="high:0,-6,-6;max:0,-3,-3",
            profile_label="32C Extreme Validation Profile",
            share_code="ABCD-EFGH",
        )
        mat = encode_qr(url32)
        self.assertEqual(len(mat), len(mat[0]))
        self.assertGreaterEqual(len(mat), 53)

    def test_phase2_cppc_decelerating_steps_and_inline_stretch_early_stop(self) -> None:
        """Verify CPPC top-2 preferred per CCD, decelerating step schedules, and inline stretch/IPC early-stop."""
        # 1. Schedule helper checks
        pref_seq = []
        cur = 0
        for _ in range(7):
            nxt = get_phase2_next_negative_probe(cur, is_preferred=True, co_min=-40, profile_name="Standard")
            self.assertIsNotNone(nxt)
            pref_seq.append(nxt)
            cur = nxt  # type: ignore[assignment]
        self.assertEqual(pref_seq, [-3, -6, -9, -12, -14, -16, -18])

        non_pref_seq = []
        cur = 0
        for _ in range(9):
            nxt = get_phase2_next_negative_probe(cur, is_preferred=False, co_min=-40, profile_name="Standard")
            self.assertIsNotNone(nxt)
            non_pref_seq.append(nxt)
            cur = nxt  # type: ignore[assignment]
        self.assertEqual(non_pref_seq, [-5, -10, -15, -18, -21, -24, -27, -29, -31])

        # 2. Top-2 preferred per CCD identification on 16-core Dual-CCD 9950X3D
        sim16 = SimHardwareBackend(true_limits=[-24] * 16, dual_ccd=True, hard_crash_core=-1)
        with tempfile.TemporaryDirectory(prefix="uv-test-cppc16-") as td:
            orch16 = UndervoltyOrchestrator(data_root=td, backend=sim16, profile_name="Standard", use_watchdog=False)
            st16 = orch16._init_fresh_state(sim16.info())
            pref_info = get_ccd_preferred_cores(st16["cores"], top_per_ccd=2)
            pref_ids = sorted(k for k, v in pref_info.items() if v["isPreferred"])
            self.assertEqual(pref_ids, [0, 1, 8, 9])

            # Flat/uniform CPPC ranks must NOT arbitrarily tag preferred cores
            flat_cores = {str(i): {"logicalCore": i, "ccd": 0, "cppcPerfRank": 180} for i in range(4)}
            flat_info = get_ccd_preferred_cores(flat_cores, top_per_ccd=2)
            self.assertEqual([k for k, v in flat_info.items() if v["isPreferred"]], [])

        # 3. Live Phase 2 with Standard profile: verify preferred vs non-preferred probe steps
        #    AND inline stretchPpm + ipcMilli >= 0.7% early stop BEFORE hard crash cliff!
        with tempfile.TemporaryDirectory(prefix="uv-test-p2decel-") as td:
            probes_by_core = {0: [], 1: [], 2: [], 3: []}

            class StretchAndIpcSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    probes_by_core[core].append(offset)
                    return super().isolate_co(core, offset)

                def stretch(self, core: int, window_us: int = 250):
                    res = super().stretch(core, window_us=window_us)
                    # Core 1: keep stretchPpm clean (999900) but drop ipcMilli by 1.0% at CO <= -9!
                    if core == 1:
                        co = self.current_co.get(1, 0)
                        res["stretchPpm"] = 999900
                        res["stretchRatio"] = 0.9999
                        res["ipcMilli"] = 1980.0 if co <= -9 else 2000.0
                    return res

            # 4 cores on 1 CCD: Cores 0,1 are top-2 preferred; Cores 2,3 are non-preferred.
            # Core 0 stretches at -12 (knee=-10) -> must stop BEFORE hard_crash at -14!
            # Core 1 hits ipcMilli -1.0% drop at -9 -> must stop BEFORE -12!
            # Core 2 (non-preferred) steps -5, -10, -15, -18, -21 and hits stretch knee -20 at -21!
            sim = StretchAndIpcSim(
                true_limits=[-24, -24, -30, -30],
                stretch_knees=[-10, -24, -20, -28],
                hard_crash_core=0,
                hard_crash_at_or_below=-14,
            )
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="Standard", use_watchdog=False)
            orch.prof["binStressSec"] = 0.1
            orch.state = orch._init_fresh_state(sim.info())
            orch.state["baseline"] = {"ramGatePassed": True, "allCoreBench": {}, "perCoreBench": {}}
            orch._phase2_binary_search()

            # Core 0 (preferred): CO=0 baseline, then -3, -6, -9, -12 (MICRO_STRETCH) -> NEVER hit -14 hard crash!
            c0_neg = [x for x in probes_by_core[0] if x < 0]
            self.assertEqual(c0_neg[:4], [-3, -6, -9, -12])
            self.assertFalse(any(x <= -14 for x in c0_neg), f"Walked off cliff into -14: {c0_neg}")
            self.assertEqual(orch.state["cores"]["0"]["hardCrashes"], 0)
            self.assertEqual(orch.state["cores"]["0"]["roughLimit"], -10)

            # Core 1 (preferred): CO=0 baseline ipcMilli=2000, -3, -6, -9 (ipcMilli=1980 => -1.0% drop -> MICRO_STRETCH!)
            c1_neg = [x for x in probes_by_core[1] if x < 0]
            self.assertEqual(c1_neg[:3], [-3, -6, -9])
            self.assertFalse(any(x <= -12 for x in c1_neg), f"Did not early-stop on IPC drop: {c1_neg}")
            self.assertGreaterEqual(orch.state["cores"]["1"]["roughLimit"], -8)

            # Core 2 (non-preferred): -5, -10, -15, -18, -21 (MICRO_STRETCH since knee=-20)
            c2_neg = [x for x in probes_by_core[2] if x < 0]
            self.assertEqual(c2_neg[:5], [-5, -10, -15, -18, -21])
            self.assertEqual(orch.state["cores"]["2"]["roughLimit"], -20)

    def test_phase2_binary_refine_bankers_rounding_and_smi_glitch_resilience(self) -> None:
        """Regression: binary refine must test -2 (when -3 fails, 0 passes) and ignore a single transient SMI stretch spike."""
        with tempfile.TemporaryDirectory(prefix="uv-test-p2edge-") as td:
            probes_c0 = []
            smi_injected = {"done": False}

            class EdgeSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    if core == 0:
                        probes_c0.append(offset)
                    return super().isolate_co(core, offset)

                def stretch(self, core: int, window_us: int = 250):
                    res = super().stretch(core, window_us=window_us)
                    # Inject ONE single transient SMI spike on Core 1 at CO=-5 (confirmatory 2nd read is clean!)
                    if core == 1 and self.current_co.get(1, 0) == -5 and not smi_injected["done"]:
                        smi_injected["done"] = True
                        res["stretchPpm"] = 990000
                        res["ipcMilli"] = 1800.0
                    return res

            # 2 cores on 1 CCD: Core 0 (preferred) fails at -3, Core 1 (non-preferred) probes -5, -10, -15
            sim = EdgeSim(true_limits=[-2, -12], stretch_knees=[-2, -12], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="Standard", use_watchdog=False)
            orch.prof["binStressSec"] = 0.05
            orch.state = orch._init_fresh_state(sim.info())
            orch.state["baseline"] = {"ramGatePassed": True, "allCoreBench": {}, "perCoreBench": {}}
            orch._phase2_binary_search()

            # Core 0 must refine between worst_fail=-3 and best_pass=0 to test -2 (not skip via banker's rounding!)
            self.assertIn(-2, probes_c0, f"Binary refine skipped -2 due to banker's rounding: {probes_c0}")
            self.assertEqual(orch.state["cores"]["0"]["roughLimit"], -2)
            # Core 1 must NOT abort at -5 due to a single transient SMI spike, and must refine between -15 and -10 to -12!
            self.assertTrue(smi_injected["done"])
            self.assertEqual(orch.state["cores"]["1"]["roughLimit"], -12)

    def test_phase5_combined_records_actual_failed_offset_not_backed_off_offset(self) -> None:
        """Regression: Phase 5 failingCoreHint must record the offset that FAILED, not the +2 backed-off offset."""
        with tempfile.TemporaryDirectory(prefix="uv-test-p5hint-") as td:
            sim = SimHardwareBackend(
                true_limits=[-24, -24],
                combined_penalty=[4, 0],  # Core 0 effective combined limit = -20 -> fails at -22, passes at -20
                hard_crash_core=-1,
            )
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase5_CombinedValidation"
            st["cores"]["0"]["deepIsolatedLimit"] = -22
            st["cores"]["1"]["deepIsolatedLimit"] = -22
            orch.state = st
            orch._phase5_combined_and_curve_shaper()

            self.assertEqual(orch.state["cores"]["0"]["combinedLimit"], -20)
            self.assertIn(-22, orch.state["cores"]["0"]["failedOffsets"])
            self.assertNotIn(-20, orch.state["cores"]["0"]["failedOffsets"])

    def test_phase5b_curve_shaper_per_core_ceiling_invariant_and_med_polish(self) -> None:
        """Weak core with failedOffsets=[-12] & combinedLimit=-10 caps High/Max at 0 while Med still polishes."""
        # Case A: Weak core caps High/Max at 0, Med polishes safely
        with tempfile.TemporaryDirectory(prefix="uv-test-cs-cap-") as td:
            sim = SimHardwareBackend(
                true_limits=[-30, -30, -30, -30],
                hard_crash_core=-1,
                cs_med_limit=-12,
                cs_high_limit=-12,
                cs_max_limit=-9,
            )
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase5_CombinedValidation"
            # Core 0 is weak preferred core: failed at -12, combinedLimit = -10, safetyBuffer = 2 -> safe_floor = -10 -> headroom = 0!
            st["cores"]["0"]["deepIsolatedLimit"] = -10
            st["cores"]["0"]["combinedLimit"] = -10
            st["cores"]["0"]["failedOffsets"] = [-12]
            for i in (1, 2, 3):
                st["cores"][str(i)]["deepIsolatedLimit"] = -24
                st["cores"][str(i)]["combinedLimit"] = -24
                st["cores"][str(i)]["failedOffsets"] = [-30]
            orch.state = st
            orch._phase5_combined_and_curve_shaper()

            cs = orch.state["curveShaper"]
            self.assertTrue(cs["done"])
            self.assertTrue(cs["tuned"])
            self.assertEqual(cs["headroomCapHighMax"], 0)
            self.assertEqual(cs["limitingCore"], 0)
            self.assertEqual(cs["medFreqRaw"], -12)
            self.assertEqual(cs["medFreqFinal"], -9)
            self.assertEqual(cs["highFreqRaw"], 0)
            self.assertEqual(cs["highFreqFinal"], 0)
            self.assertEqual(cs["maxFreqRaw"], 0)
            self.assertEqual(cs["maxFreqFinal"], 0)
            self.assertEqual(cs["spec"], "med:0,-9,-9")

        # Case B: Ample headroom on single-CCD allows Med + High + Max to all polish cleanly
        with tempfile.TemporaryDirectory(prefix="uv-test-cs-open-") as td:
            sim_open = SimHardwareBackend(
                true_limits=[-30, -30, -30, -30],
                hard_crash_core=-1,
                cs_med_limit=-9,
                cs_high_limit=-9,
                cs_max_limit=-6,
            )
            orch_open = UndervoltyOrchestrator(data_root=td, backend=sim_open, profile_name="SelfTest", use_watchdog=False)
            st_open = orch_open._init_fresh_state(sim_open.info())
            st_open["baseline"] = {"ramGatePassed": True}
            st_open["currentPhase"] = "Phase5_CombinedValidation"
            for i in range(4):
                st_open["cores"][str(i)]["deepIsolatedLimit"] = -15
                st_open["cores"][str(i)]["combinedLimit"] = -15
                st_open["cores"][str(i)]["failedOffsets"] = []
            orch_open.state = st_open
            orch_open._phase5_combined_and_curve_shaper()

            cs_open = orch_open.state["curveShaper"]
            self.assertEqual(cs_open["medFreqFinal"], -6)
            self.assertEqual(cs_open["highFreqFinal"], -6)
            self.assertEqual(cs_open["maxFreqFinal"], -3)
            self.assertEqual(cs_open["spec"], "med:0,-6,-6;high:0,-6,-6;max:0,-3,-3")

        # Case C: Dual-CCD -36 absolute ceiling cap (0-yield normalized) & +200 MHz dual-CCD preferred core Max cap
        cores_dual = {
            str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "cppcPerfRank": 200 - i, "failedOffsets": []}
            for i in range(16)
        }
        caps_abs = compute_curve_shaper_caps(
            cores=cores_dual,
            co_map={i: -33 for i in range(16)},
            safety_buffer=3,
            ccds=2,
            is_pbo200_dual_ccd=True,
            preferred_cores={0, 1, 8, 9},
        )
        # Raw floor: -33 + (-3) = -36; 0-yield normalization (step=3, backoff=3) normalizes -3 -> 0!
        self.assertEqual(caps_abs["rawHeadroomCapHighMax"], -3)
        self.assertEqual(caps_abs["headroomCapHighMax"], 0)
        self.assertEqual(caps_abs["headroomCapHigh"], 0)
        self.assertEqual(caps_abs["headroomCapMax"], 0)

        cores_dual["8"]["failedOffsets"] = [-38]  # preferred core hit a failure (headroom -20 vs -35 -> -15, but +200 MHz dual-CCD caps Max=0!)
        caps_boost = compute_curve_shaper_caps(
            cores=cores_dual,
            co_map={i: -20 for i in range(16)},
            safety_buffer=3,
            ccds=2,
            is_pbo200_dual_ccd=True,
            preferred_cores={0, 1, 8, 9},
        )
        self.assertLess(caps_boost["headroomCapHigh"], 0)
        self.assertEqual(caps_boost["headroomCapMax"], 0)
        self.assertTrue(caps_boost["maxBoostCeilingCapped"])

        # Case D: Dual probe_cap vs final_cap invariant, crashHistory (attributed + unattributed Phase 5 + 0-offset),
        #         single-CCD +200 MHz Max cap (-6), and 0-yield quantization normalization (-5 with step=3, backoff=3 -> 0)
        cores_d = {str(i): {"logicalCore": i, "ccd": 0, "cppcPerfRank": 200 - i, "failedOffsets": []} for i in range(4)}
        # Attributed failure at -25 with co=-20, safe_buf=3, cs_backoff=3 -> probe_cap=(-25+1)-(-20)=-4, final_cap=(-25+3+1-3)-(-20)=-4
        # Raw cap = -4, deepest_step = -3, -3 + 3 = 0 => 0-yield normalized to 0!
        caps_zero_yield = compute_curve_shaper_caps(
            cores=cores_d,
            co_map={i: -20 for i in range(4)},
            safety_buffer=3,
            ccds=1,
            crash_history=[{"phase": "Phase4_DeepIsolated", "core": 1, "offset": -25, "reason": "CALC_ERROR"}],
        )
        self.assertEqual(caps_zero_yield["rawHeadroomCapHighMax"], -4)
        self.assertEqual(caps_zero_yield["headroomCapHigh"], 0)
        self.assertEqual(caps_zero_yield["headroomCapMax"], 0)
        self.assertEqual(caps_zero_yield["limitingCore"], 1)

        # Unattributed Phase 5 failure at -28 with co=-20 -> probe_cap = (-28+1)-(-20) = -7, final_cap = (-28+2+1-3)-(-20) = -8 -> raw=-7 -> High=-7
        caps_p5_unattr = compute_curve_shaper_caps(
            cores=cores_d,
            co_map={i: -20 for i in range(4)},
            safety_buffer=2,
            ccds=1,
            is_pbo_boost_active=True,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": None, "offset": -28, "reason": "CALC_ERROR"}],
        )
        self.assertEqual(caps_p5_unattr["rawHeadroomCapHighMax"], -7)
        self.assertEqual(caps_p5_unattr["headroomCapHigh"], -7)
        # Single-CCD +200 MHz PBO caps Max at -6 (non-zero yield since -6 + 3 = -3 < 0)
        self.assertEqual(caps_p5_unattr["headroomCapMax"], -6)
        self.assertTrue(caps_p5_unattr["maxBoostCeilingCapped"])

        # Unattributed Phase 5 0-offset crash must clamp High & Max strictly to 0!
        caps_zero_off = compute_curve_shaper_caps(
            cores=cores_d,
            co_map={i: -20 for i in range(4)},
            safety_buffer=2,
            ccds=1,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": None, "offset": 0, "reason": "HARD_CRASH"}],
        )
        self.assertEqual(caps_zero_off["headroomCapHigh"], 0)
        self.assertEqual(caps_zero_off["headroomCapMax"], 0)

    def test_phase6_soak_resets_curve_shaper_before_penalizing_co_and_c0_handoff(self) -> None:
        """Phase 6 soak failure AND hard-crash recovery reset active Curve Shaper to 0 first before touching per-core CO;
        Phase 2 and Phase 4 wrap probes in C0 warm-handoff scopes pausing around mwaitx_pulse."""
        # 1. Live Phase 6 soft failure: fails once while CS is active -> resets CS to 0, keeps CO untouched, then passes!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6cs-soft-") as td:
            class Phase6CsFailOnceSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None):
                    # Fail Phase 6 soak block ONLY while Curve Shaper Med band is still negative!
                    if workload == "ycruncher_kagari" and core_index == -1 and self.current_cs["Med"][2] < 0:
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 72.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog)

            sim = Phase6CsFailOnceSim(true_limits=[-24, -24], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase6_LongSoak"
            st["cores"]["0"]["combinedLimit"] = -20
            st["cores"]["1"]["combinedLimit"] = -22
            st["curveShaper"].update({
                "supported": True, "done": True, "tuned": True,
                "medFreqFinal": -6, "highFreqFinal": 0, "maxFreqFinal": 0,
                "spec": "med:0,-6,-6",
            })
            orch.state = st
            orch._phase6_soak()

            # CS must have been reset to 0 while per-core CO stayed at combinedLimit + safetyBuffer (-18, -20)!
            self.assertFalse(orch.state["curveShaper"]["tuned"])
            self.assertEqual(orch.state["curveShaper"]["spec"], "")
            self.assertEqual(orch.state["curveShaper"]["medFreqFinal"], 0)
            self.assertEqual(orch.state["cores"]["0"]["finalRecommendedCo"], -18)
            self.assertEqual(orch.state["cores"]["1"]["finalRecommendedCo"], -20)
            self.assertTrue(orch.state["soak"]["done"])

        # 2. Hard-crash recovery during Phase 6 soak with active CS resets CS to 0 without relaxing per-core CO!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6cs-crash-") as td:
            sim2 = SimHardwareBackend(true_limits=[-24, -24], hard_crash_core=-1)
            orch2 = UndervoltyOrchestrator(data_root=td, backend=sim2, profile_name="SelfTest", use_watchdog=False)
            st2 = orch2._init_fresh_state(sim2.info())
            st2["currentPhase"] = "Phase6_LongSoak"
            st2["cores"]["0"]["combinedLimit"] = -20
            st2["cores"]["0"]["finalRecommendedCo"] = -18
            st2["cores"]["1"]["combinedLimit"] = -22
            st2["cores"]["1"]["finalRecommendedCo"] = -20
            st2["curveShaper"].update({
                "supported": True, "done": True, "tuned": True,
                "medFreqFinal": -6, "highFreqFinal": -3, "maxFreqFinal": 0,
                "spec": "med:0,-6,-6;high:0,-3,-3",
            })
            orch2.state = st2
            orch2.write_precommit("Phase6_LongSoak", None, None, "soak_block")
            orch2._recover_from_precommit_crash()

            self.assertFalse(orch2.state["curveShaper"]["tuned"])
            self.assertEqual(orch2.state["curveShaper"]["spec"], "")
            self.assertEqual(orch2.state["cores"]["0"]["finalRecommendedCo"], -18)
            self.assertEqual(orch2.state["cores"]["1"]["finalRecommendedCo"], -20)

        # 3. Verify Phase 2 & Phase 4 wrap probes in C0WarmHandoffScope and pause/resume around mwaitx_pulse!
        with tempfile.TemporaryDirectory(prefix="uv-test-c0wrap-") as td:
            sim3 = SimHardwareBackend(true_limits=[-20, -20], hard_crash_core=-1)
            orch3 = UndervoltyOrchestrator(data_root=td, backend=sim3, profile_name="SelfTest", use_watchdog=False)
            st3 = orch3.run(fresh=True)
            self.assertEqual(st3["status"], "COMPLETED")
            kinds = [ev[0] for ev in sim3.c0_handoff_events]
            self.assertIn("start", kinds)
            self.assertIn("pause", kinds)
            self.assertIn("resume", kinds)
            self.assertIn("stop", kinds)
            self.assertEqual(kinds.count("start"), kinds.count("stop"))
            self.assertEqual(kinds.count("pause"), kinds.count("resume"))

    def test_kernel_lockdown_detection_and_tui_banner(self) -> None:
        """Verify /sys/kernel/security/lockdown parsing and TUI warning banner when /dev/undervolty_smu is blocked."""
        self.assertEqual(get_kernel_lockdown_mode("[none] integrity confidentiality\n"), "none")
        self.assertEqual(get_kernel_lockdown_mode("none [integrity] confidentiality\n"), "integrity")
        self.assertEqual(get_kernel_lockdown_mode("none integrity [confidentiality]\n"), "confidentiality")
        self.assertEqual(get_kernel_lockdown_mode(""), "none")

        with tempfile.TemporaryDirectory(prefix="uv-test-ld-") as td:
            sim = SimHardwareBackend(true_limits=[-20, -20], hard_crash_core=-1)
            frame_blocked = render_dashboard_frame(
                td, sim.info(), {}, None, 8484,
                kernel_lockdown="integrity", smu_present=False,
            )
            self.assertIn("SECURE BOOT KERNEL LOCKDOWN ACTIVE", frame_blocked)
            self.assertIn("OS Type = Other OS", frame_blocked)

            frame_clean = render_dashboard_frame(
                td, sim.info(), {}, None, 8484,
                kernel_lockdown="none", smu_present=True,
            )
            self.assertNotIn("SECURE BOOT KERNEL LOCKDOWN ACTIVE", frame_clean)

    def test_dual_ccd_pbo200_safety_buffer_bump(self) -> None:
        """Dual-CCD non-7000X3D with +200 MHz PBO adds +1 CO safety buffer on non-SelfTest profiles."""
        # 9950X3D @ 5950 MHz (+200 over 5750) -> Standard: 2 -> 3, Overnight: 1 -> 2, SelfTest: stays 2
        r_std = resolve_recommended_safety_buffer(2, "Standard", "AMD Ryzen 9 9950X3D 16-Core", 2, 16, 5950, True, "Zen5")
        self.assertEqual(r_std["bufferCo"], 3)
        self.assertEqual(r_std["bonusCo"], 1)
        self.assertIn("Dual-CCD", r_std["reason"])

        r_ov = resolve_recommended_safety_buffer(1, "Overnight", "AMD Ryzen 9 9950X3D 16-Core", 2, 16, 5950, True, "Zen5")
        self.assertEqual(r_ov["bufferCo"], 2)
        self.assertEqual(r_ov["bonusCo"], 1)

        r_st = resolve_recommended_safety_buffer(2, "SelfTest", "AMD Ryzen 9 9950X3D 16-Core", 2, 16, 5950, True, "Zen5")
        self.assertEqual(r_st["bufferCo"], 2)
        self.assertEqual(r_st["bonusCo"], 0)

        # Stock 9950X3D @ 5750 MHz -> no bump
        r_stock = resolve_recommended_safety_buffer(2, "Standard", "AMD Ryzen 9 9950X3D 16-Core", 2, 16, 5750, True, "Zen5")
        self.assertEqual(r_stock["bufferCo"], 2)

        # 7950X3D (Zen 4 X3D, no +200 override) -> no bump
        r_7950x3d = resolve_recommended_safety_buffer(2, "Standard", "AMD Ryzen 9 7950X3D 16-Core", 2, 16, 5950, True, "Zen4")
        self.assertEqual(r_7950x3d["bufferCo"], 2)

        # Single-CCD 9800X3D @ 5450 MHz (+200) -> no bump (not dual-CCD)
        r_9800 = resolve_recommended_safety_buffer(2, "Standard", "AMD Ryzen 7 9800X3D 8-Core", 1, 8, 5450, True, "Zen5")
        self.assertEqual(r_9800["bufferCo"], 2)

        # Other Dual-CCD +200 MHz SKUs: 9900X3D (5750), 7950X (5950), 7900X (5850) -> +1 bump
        for name, fm, arch, x3d in (
            ("AMD Ryzen 9 9900X3D 12-Core", 5750, "Zen5", True),
            ("AMD Ryzen 9 7950X 16-Core", 5950, "Zen4", False),
            ("AMD Ryzen 9 7900X 12-Core", 5850, "Zen4", False),
        ):
            rr = resolve_recommended_safety_buffer(2, "Express", name, 2, 12, fm, x3d, arch)
            self.assertEqual(rr["bufferCo"], 3, f"Expected +1 bump for {name} @ {fm}")

        # Verify state.json records safetyBufferCo=3 and safetyBufferReason on init
        with tempfile.TemporaryDirectory(prefix="uv-test-buf-") as td:
            sim = SimHardwareBackend(true_limits=[-24] * 16, dual_ccd=True, arch_gen="Zen5", is_x3d=True, fmax_mhz=5950, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="Standard", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            self.assertEqual(st["safetyBufferCo"], 3)
            self.assertIn("Dual-CCD", st["safetyBufferReason"])
            self.assertIn("5950", st["safetyBufferReason"])

    def test_wifi_credentials_and_interface_validation(self) -> None:
        """connect_wifi() rejects control chars (CR/LF/NUL), empty SSIDs, and unsafe interface names."""
        for bad_ssid, bad_psk in (
            ("", "secret123"),
            ("   ", "secret123"),
            ("MyWiFi\nkey_mgmt=NONE", "secret123"),
            ("MyWiFi\r\n", "secret123"),
            ("MyWiFi\x00", "secret123"),
            ("MyWiFi", "pass\npriority=99"),
            ("MyWiFi", "pass\rword"),
            ("MyWiFi", "pass\x00word"),
        ):
            res = connect_wifi(bad_ssid, bad_psk, iface="wlan0")
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"], "INVALID_WIFI_CREDENTIALS", f"Unexpected result for {bad_ssid!r}/{bad_psk!r}: {res}")

        for bad_iface in ("wlan0;rm -rf /", "../eth0", "wlan 0", "eth0$(id)", ""):
            res = connect_wifi("ValidNet", "ValidPass123", iface=bad_iface)
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"], "INVALID_WIFI_INTERFACE", f"Unexpected result for iface {bad_iface!r}: {res}")

        # Verify wpa_supplicant.conf uses hex SSID and uncorrupted raw PSK (quotes/backslashes preserved!)
        ssid_q = 'My"Wi\\Fi'
        psk_q = 'Pass"Wo\\rd123'
        conf = build_wpa_supplicant_conf(ssid_q, psk_q)
        self.assertIn(f"ssid={ssid_q.encode('utf-8').hex()}", conf)
        self.assertIn(f'psk="{psk_q}"', conf)
        self.assertNotIn('\\\\', conf.split('psk=')[1])  # must NOT double-escape backslashes

        # 64-hex pre-shared key written unquoted; open network uses key_mgmt=NONE
        hex64 = "a" * 64
        self.assertIn(f"psk={hex64}\n", build_wpa_supplicant_conf("HomeNet", hex64))
        self.assertIn("key_mgmt=NONE\n", build_wpa_supplicant_conf("CafeOpen", ""))

        # _stop_wpa_pidfile must NOT kill a non-wpa_supplicant PID (e.g. current Python test PID)
        with tempfile.TemporaryDirectory(prefix="uv-test-wpapid-") as td:
            pid_file = os.path.join(td, "uv_wpa_wlan0.pid")
            with open(pid_file, "w", encoding="utf-8") as f:
                f.write(str(os.getpid()))
            self.assertFalse(_is_wpa_supplicant_pid(os.getpid()))
            with mock.patch("undervolty_net.os.kill") as kill_mock:
                _stop_wpa_pidfile(pid_file)
                kill_mock.assert_not_called()
            self.assertFalse(os.path.exists(pid_file))

            # auto_connect_saved_wifi must preserve literal quotes/spaces inside PSK
            wconf = os.path.join(td, "wifi.conf")
            with open(wconf, "w", encoding="utf-8") as f:
                f.write(f"SSID={ssid_q}\nPSK={psk_q}\n")
            with mock.patch("undervolty_net.connect_wifi", return_value={"ok": True}) as conn_mock:
                auto_connect_saved_wifi(wconf)
                conn_mock.assert_called_once_with(ssid_q, psk_q)

        # parse_cpulist must ignore Linux kernel "(null)" / "none" nohz_full sysfs strings cleanly
        self.assertEqual(parse_cpulist("(null)\n"), [])
        self.assertEqual(parse_cpulist("none"), [])
        self.assertEqual(parse_cpulist("1-3, 5"), [1, 2, 3, 5])

    def test_clear_immutable_flag_pure_python_ioctl(self) -> None:
        """Pure-Python clear_immutable_flag clears FS_IMMUTABLE_FL via FS_IOC_GETFLAGS/SETFLAGS and ignores ENOTTY/EOPNOTSUPP."""
        with tempfile.TemporaryDirectory(prefix="uv-test-immut-") as td:
            missing = os.path.join(td, "does_not_exist")
            self.assertFalse(clear_immutable_flag(missing))

            f_path = os.path.join(td, "efivar_mock")
            with open(f_path, "wb") as f:
                f.write(b"data")

            # 1. Immutable bit set -> GETFLAGS returns 0x80010, SETFLAGS receives 0x80000
            seen_calls = []

            def fake_ioctl_immut(fd, req, buf, mutate=False):
                if req == FS_IOC_GETFLAGS:
                    struct.pack_into("<I", buf, 0, 0x00080000 | FS_IMMUTABLE_FL)
                    seen_calls.append(("GET", 0x00080000 | FS_IMMUTABLE_FL))
                    return 0
                if req == FS_IOC_SETFLAGS:
                    val = struct.unpack_from("<I", buf, 0)[0]
                    seen_calls.append(("SET", val))
                    return 0
                raise AssertionError(f"Unexpected ioctl req {req:#x}")

            with mock.patch("undervolty_platform.fcntl.ioctl", side_effect=fake_ioctl_immut):
                self.assertTrue(clear_immutable_flag(f_path))
            self.assertEqual(seen_calls, [("GET", 0x00080010), ("SET", 0x00080000)])

            # 2. Immutable bit already clear -> does not call SETFLAGS, returns False
            seen_calls.clear()

            def fake_ioctl_clear(fd, req, buf, mutate=False):
                if req == FS_IOC_GETFLAGS:
                    struct.pack_into("<I", buf, 0, 0x00080000)
                    seen_calls.append(("GET", 0x00080000))
                    return 0
                raise AssertionError("SETFLAGS must not be called when immutable bit is already clear")

            with mock.patch("undervolty_platform.fcntl.ioctl", side_effect=fake_ioctl_clear):
                self.assertFalse(clear_immutable_flag(f_path))
            self.assertEqual(seen_calls, [("GET", 0x00080000)])

            # 3. ENOTTY / EOPNOTSUPP on non-efivarfs -> gracefully ignored (returns False)
            for err_no in (errno.ENOTTY, errno.EOPNOTSUPP):
                with mock.patch("undervolty_platform.fcntl.ioctl", side_effect=OSError(err_no, "unsupported")):
                    self.assertFalse(clear_immutable_flag(f_path))

            # 4. Smoke test against real temp filesystem (returns False cleanly without error)
            self.assertFalse(clear_immutable_flag(f_path))


class TestWebControlCenterAndTui(unittest.TestCase):
    def test_web_endpoints_headers_and_csrf(self) -> None:
        with tempfile.TemporaryDirectory(prefix="uv-test-web-") as td:
            sim = SimHardwareBackend(true_limits=[-25, -22, -28, -20], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            state = orch.run(fresh=True)

            # TUI dashboard & QR frame smoke check
            frame = render_dashboard_frame(td, sim.info(), sim.telemetry(), state, 8484)
            self.assertIn("UNDERVOLTY USB", frame)
            self.assertIn("C0", frame)
            qr_frame = render_dashboard_frame(td, sim.info(), sim.telemetry(), state, 8484, qr_fullscreen=True)
            self.assertIn("BIOS Cheat-Sheet QR", qr_frame)

            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                base = f"http://127.0.0.1:{port}"
                with urllib.request.urlopen(f"{base}/health", timeout=5) as r:
                    self.assertEqual(r.status, 200)
                    self.assertEqual(r.headers.get("X-Frame-Options"), "DENY")
                    self.assertEqual(r.headers.get("X-Content-Type-Options"), "nosniff")
                    self.assertIn("default-src", r.headers.get("Content-Security-Policy", ""))

                with urllib.request.urlopen(f"{base}/favicon.ico", timeout=5) as r:
                    self.assertEqual(r.status, 204)

                with urllib.request.urlopen(f"{base}/api/status", timeout=5) as r:
                    st_j = json.loads(r.read().decode("utf-8"))
                self.assertTrue(st_j["ok"])
                self.assertEqual(st_j["state"]["status"], "COMPLETED")
                self.assertIn("kernelLockdown", st_j)
                self.assertTrue(st_j["smuDevicePresent"])
                self.assertIn("biosGuide", st_j)
                self.assertEqual(st_j["biosGuide"]["vendor"], "ASUS")
                self.assertIn("Curve Optimizer", st_j["biosGuide"]["coPath"])
                csrf = st_j["csrfToken"]

                with urllib.request.urlopen(f"{base}/", timeout=5) as r:
                    spa_html = r.read().decode("utf-8")
                self.assertNotIn("innerHTML", spa_html)
                self.assertIn("nohz_full=", spa_html)
                self.assertIn("pollFailures >= 2", spa_html)
                self.assertIn("/api/export/bios_qr.svg", spa_html)
                self.assertIn("hasExportable", spa_html)
                self.assertIn("lockdownBanner", spa_html)
                self.assertIn("completeHeroCard", spa_html)
                self.assertIn("finalCoGrid", spa_html)
                self.assertIn("biosPathLine", spa_html)
                self.assertIn("btnToggleMatrix", spa_html)

                # TUI COMPLETED summary view vs detailed engineering matrix toggle
                self.assertIn("TUNE COMPLETE", frame)
                self.assertIn("Curve Optimizer", frame)
                detail_frame = render_dashboard_frame(td, sim.info(), sim.telemetry(), state, 8484, show_details=True)
                self.assertIn("EffMHz", detail_frame)
                self.assertIn("Stretch", detail_frame)
                self.assertNotIn("TUNE COMPLETE — FINAL BIOS VALUES", detail_frame)

                with urllib.request.urlopen(f"{base}/api/export/bios_qr.svg", timeout=5) as r:
                    self.assertEqual(r.status, 200)
                    self.assertIn("image/svg+xml", r.headers.get("Content-Type", ""))
                    qr_svg = r.read().decode("utf-8")
                self.assertIn("<svg", qr_svg)
                self.assertIn("<rect", qr_svg)

                with urllib.request.urlopen(f"{base}/?view=bios", timeout=5) as r:
                    bios_html = r.read().decode("utf-8")
                self.assertIn("UEFI BIOS Pocket Guide", bios_html)
                self.assertIn("<svg", bios_html)
                self.assertIn("med:0,-9,-9", bios_html)
                self.assertIn("med%3A0%2C-9%2C-9", bios_html)

                with urllib.request.urlopen(f"{base}/api/export/profile.uvprofile.json", timeout=5) as r:
                    prof = json.loads(r.read().decode("utf-8"))
                self.assertEqual(prof["schemaVersion"], 1)
                self.assertEqual(prof["physicalCores"], 4)

                # Reject POST without CSRF
                req_bad = urllib.request.Request(
                    f"{base}/api/action",
                    data=b'{"action":"reset_co"}',
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as cm:
                    urllib.request.urlopen(req_bad, timeout=5)
                self.assertEqual(cm.exception.code, 403)

                # Reject POST with valid CSRF but mismatched Origin (HTTP 403 ORIGIN_MISMATCH)
                for bad_origin in ("http://evil.example:8484", "null"):
                    req_orig = urllib.request.Request(
                        f"{base}/api/action",
                        data=b'{"action":"reset_co"}',
                        headers={
                            "Content-Type": "application/json",
                            "X-Undervolty-Csrf": csrf,
                            "Origin": bad_origin,
                        },
                        method="POST",
                    )
                    with self.assertRaises(urllib.error.HTTPError) as cm_o:
                        urllib.request.urlopen(req_orig, timeout=5)
                    self.assertEqual(cm_o.exception.code, 403)
                    err_body = json.loads(cm_o.exception.read().decode("utf-8"))
                    self.assertEqual(err_body.get("error"), "ORIGIN_MISMATCH")

                # Accept POST with matching Origin and valid CSRF
                req_ok = urllib.request.Request(
                    f"{base}/api/action",
                    data=b'{"action":"reboot_bios","dryRun":true}',
                    headers={
                        "Content-Type": "application/json",
                        "X-Undervolty-Csrf": csrf,
                        "Origin": base,
                    },
                    method="POST",
                )
                with urllib.request.urlopen(req_ok, timeout=5) as r:
                    act = json.loads(r.read().decode("utf-8"))
                self.assertTrue(act["ok"])
                self.assertTrue(act["dryRun"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_cpu_isa_flags_and_ycruncher_isa_gating(self) -> None:
        """Verify CPU ISA parsing and safe fallback: avx512f -> Kizuna, avx2-only -> Kagari, SSE2-only -> native bench."""
        f_zen5 = get_cpu_isa_flags("processor\t: 0\nflags\t\t: fpu sse2 avx avx2 avx512f avx512vl\n")
        self.assertIn("avx512f", f_zen5)
        self.assertIn("avx2", f_zen5)
        f_qemu = get_cpu_isa_flags("processor\t: 0\nflags\t\t: fpu vme de pse tsc msr sse sse2\n")
        self.assertNotIn("avx2", f_qemu)
        self.assertNotIn("avx512f", f_qemu)

        with tempfile.TemporaryDirectory(prefix="uv-test-isa-") as td:
            bdir = os.path.join(td, "y-cruncher v0.8.7-static", "Binaries")
            os.makedirs(bdir, exist_ok=True)
            for name in ("24-ZN5 ~ Komari", "22-ZN4 ~ Kizuna", "19-ZN2 ~ Kagari"):
                p = os.path.join(bdir, name)
                with open(p, "w", encoding="utf-8") as f:
                    f.write("#!/bin/sh\nexit 0\n")
                os.chmod(p, 0o755)
            found = find_stress_binaries(extra_dirs=[td])
            self.assertTrue(found["ycruncher_komari"] and found["ycruncher_komari"].endswith("24-ZN5 ~ Komari"))
            self.assertTrue(found["ycruncher_kizuna"] and found["ycruncher_kizuna"].endswith("22-ZN4 ~ Kizuna"))
            self.assertTrue(found["ycruncher_kagari"] and found["ycruncher_kagari"].endswith("19-ZN2 ~ Kagari"))

            chosen_log: list[str] = []

            class IsaStubBackend(HardwareBackend):
                def __init__(self, flags: set[str], allow_ext: bool = True):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.allow_external_stressers = allow_ext
                    self.cpu_flags = flags
                    self.stress_bins = found

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0}

                def bench(self, core=None, all_cores=False, duration_sec=2.0, threads_per_core=1, watchdog=None):
                    chosen_log.append("native_bench")
                    return {"ok": True, "passed": True, "scoreOpsPerSec": 1000.0}

                def _run_linux_ycruncher(self, binary, *args, **kwargs):
                    chosen_log.append(os.path.basename(binary))
                    return {"passed": True, "workload": "yc", "engine": "y-cruncher", "reason": "OK", "smcaNewErrors": 0}

            # 1. AVX-512 (Zen 4/5): selects Kizuna for kizuna workload
            IsaStubBackend({"avx2", "avx512f"}).run_workload("ycruncher_kizuna", [0], 0, 1.0)
            self.assertEqual(chosen_log[-1], "22-ZN4 ~ Kizuna")

            # 2. AVX2-only (no AVX-512): gracefully falls back to Kagari instead of SIGILL on Kizuna
            IsaStubBackend({"avx2"}).run_workload("ycruncher_kizuna", [0], 0, 1.0)
            self.assertEqual(chosen_log[-1], "19-ZN2 ~ Kagari")

            # 3. SSE2-only (QEMU TCG qemu64): skips AVX2/AVX-512 y-cruncher -> native fallback
            res_qemu = IsaStubBackend({"sse2"}).run_workload("ycruncher_kizuna", [0], 0, 1.0)
            self.assertEqual(chosen_log[-1], "native_bench")
            self.assertEqual(res_qemu["engine"], "uv-hwctl-native-fallback")

            # 4. allow_external_stressers=False always uses native fallback
            IsaStubBackend({"avx2", "avx512f"}, allow_ext=False).run_workload("ycruncher_kizuna", [0], 0, 1.0)
            self.assertEqual(chosen_log[-1], "native_bench")

    def test_zen5_x3d_tjmax_thermal_margin_and_smn_glitch_guard(self) -> None:
        """Zen 5 9000X3D uses 95C TjMax (+3C sustained emergency margin), ignores >135C SMN glitches, and reports peakTempC on runaway."""
        sim9950 = SimHardwareBackend(true_limits=[-24, -24], arch_gen="Zen5", is_x3d=True, dual_ccd=True, hard_crash_core=-1)
        info9950 = sim9950.info()
        self.assertEqual(info9950["cpu"]["recommendedMaxTempC"], 95.0)

        sim7950 = SimHardwareBackend(true_limits=[-24, -24], arch_gen="Zen4", is_x3d=True, dual_ccd=True, hard_crash_core=-1)
        info7950 = sim7950.info()
        self.assertEqual(info7950["cpu"]["recommendedMaxTempC"], 89.0)

        with tempfile.TemporaryDirectory(prefix="uv-test-tjmax-") as td:
            orch9950 = UndervoltyOrchestrator(data_root=td, backend=sim9950, profile_name="SelfTest", use_watchdog=False)
            st9950 = orch9950._init_fresh_state(info9950)
            self.assertEqual(st9950["hardware"]["effectiveMaxTempC"], 95.0)

            orch7950 = UndervoltyOrchestrator(data_root=td, backend=sim7950, profile_name="SelfTest", use_watchdog=False)
            st7950 = orch7950._init_fresh_state(info7950)
            self.assertEqual(st7950["hardware"]["effectiveMaxTempC"], 89.0)

            # Exercise _run_external_pinned thermal margin & bogus SMN spike filter using a short python child process
            class ThermalStubBackend(HardwareBackend):
                def __init__(self, temps: list[float], abort_polls: int = 3):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.allow_external_stressers = True
                    self.thermal_abort_margin_c = 3.0
                    self.thermal_abort_polls = abort_polls
                    self.cpu_flags = {"avx2", "avx512f"}
                    self.stress_bins = {}
                    self._temps = list(temps)
                    self._idx = 0

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0}

                def telemetry(self):
                    val = self._temps[min(self._idx, len(self._temps) - 1)]
                    self._idx += 1
                    return {"ok": True, "tctlC": val}

            sleep_cmd = [sys.executable, "-c", "import time; time.sleep(1.8)"]

            # 1. Normal Zen 5 PBO 95-96.5C regulation (< 95 + 3 = 98C) must NOT false-abort
            b_pbo = ThermalStubBackend([95.2, 96.4, 95.8, 96.1], abort_polls=3)
            r_pbo = b_pbo._run_external_pinned(sleep_cmd, "baseline_ycruncher_vt3", "y-cruncher", [0], 5.0, 95.0, 0, None)
            self.assertTrue(r_pbo["passed"], f"Normal 95-96.4C PBO regulation falsely aborted: {r_pbo}")
            self.assertAlmostEqual(r_pbo["peakTempC"], 96.4, places=1)

            # 2. Bogus 0xFFFFFFFF SMN decode (206.88C > 135C) must be ignored and NOT false-abort
            b_glitch = ThermalStubBackend([206.88, 206.88, 206.88, 62.5], abort_polls=3)
            r_glitch = b_glitch._run_external_pinned(sleep_cmd, "baseline_ycruncher_vt3", "y-cruncher", [0], 5.0, 95.0, 0, None)
            self.assertTrue(r_glitch["passed"], f"Implausible 206.88C SMN glitch falsely aborted: {r_glitch}")
            self.assertLessEqual(r_glitch["peakTempC"], 63.0)

            # 3. Genuine sustained runaway (>= 98.0C across required polls) MUST abort cleanly
            long_sleep_cmd = [sys.executable, "-c", "import time; time.sleep(5.0)"]
            b_runaway = ThermalStubBackend([99.2, 99.5, 99.8, 100.1], abort_polls=3)
            r_runaway = b_runaway._run_external_pinned(long_sleep_cmd, "baseline_ycruncher_vt3", "y-cruncher", [0], 5.0, 95.0, 0, None)
            self.assertFalse(r_runaway["passed"])
            self.assertEqual(r_runaway["reason"], "THERMAL_LIMIT")
            self.assertGreaterEqual(r_runaway["peakTempC"], 99.0)

            # 4. Phase 0 thermal abort reason includes actual measured peakTempC
            sim_trip = SimHardwareBackend(true_limits=[-20, -20], thermal_trip=True, hard_crash_core=-1)
            orch_trip = UndervoltyOrchestrator(data_root=td, backend=sim_trip, profile_name="SelfTest", use_watchdog=False)
            st_trip = orch_trip.run(fresh=True)
            self.assertEqual(st_trip["status"], "ABORTED_THERMAL_LIMIT")
            self.assertIn("100.0C", st_trip["abortReason"])
            self.assertIn("TjMax 95.0C", st_trip["abortReason"])

    def test_resilient_state_backup_fixed_precommit_and_boot_auto_resume(self) -> None:
        """Verify state.bak.json self-heal, fixed-1024B precommit slot (without rewriting state.json),
        5s boot auto-resume completion + mid-countdown cancellation, RAM IPC EROFS fallback, & UI banners."""
        # 1. Dual state.json + state.bak.json self-healing & fixed-slot precommit
        with tempfile.TemporaryDirectory(prefix="uv-test-resil-") as td:
            sim = SimHardwareBackend(
                true_limits=[-24, -22, -26, -20],
                hard_crash_core=1,
                hard_crash_at_or_below=-20,
            )
            orch1 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            with self.assertRaises(SystemError):
                orch1.run(fresh=True)

            state_p = os.path.join(td, "state", "state.json")
            bak_p = os.path.join(td, "state", "state.bak.json")
            pre_p = os.path.join(td, "state", "precommit_marker.json")
            self.assertTrue(os.path.isfile(state_p))
            self.assertTrue(os.path.isfile(bak_p))
            self.assertEqual(os.path.getsize(pre_p), PRECOMMIT_SLOT_BYTES)
            marker = read_precommit_slot(pre_p)
            self.assertIsNotNone(marker)
            self.assertTrue(marker.get("active"))

            # Simulate FAT32 crash corruption of state.json -> load_state_resilient heals from state.bak.json!
            with open(state_p, "wb") as f:
                f.write(b"\x00\x00CORRUPTED_FAT_CLUSTER")
            healed = load_state_resilient(td, repair=True)
            self.assertIsNotNone(healed)
            self.assertEqual(healed["status"], "RUNNING")
            with open(state_p, "r", encoding="utf-8") as f:
                repaired = json.load(f)
            self.assertEqual(repaired["status"], "RUNNING")

            # Verify write_precommit does NOT rewrite state.json on disk
            mtime_before = os.stat(state_p).st_mtime_ns
            orch1.write_precommit("Phase4_DeepIsolated", 1, -20, "ycruncher_kizuna")
            self.assertEqual(os.stat(state_p).st_mtime_ns, mtime_before)
            self.assertEqual(os.path.getsize(pre_p), PRECOMMIT_SLOT_BYTES)

            # 2. Boot auto-resume countdown completes and finishes the crashed run automatically!
            orch2 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            res_auto = orch2.run_boot_auto_resume(delay_sec=0.25)
            self.assertIsNotNone(res_auto)
            self.assertEqual(res_auto["status"], "COMPLETED")
            self.assertIsNone(read_auto_resume_status(td))
            self.assertFalse(os.path.exists(pre_p))

        # 3. Boot auto-resume countdown cancelled mid-countdown via pause command -> PAUSED at safe CO=0
        with tempfile.TemporaryDirectory(prefix="uv-test-ar-cancel-") as td:
            sim_c = SimHardwareBackend(true_limits=[-24, -22], hard_crash_core=-1)
            orch_c = UndervoltyOrchestrator(data_root=td, backend=sim_c, profile_name="SelfTest", use_watchdog=False)
            st_c = orch_c._init_fresh_state(sim_c.info())
            st_c["status"] = "RUNNING"
            st_c["progress"]["percentComplete"] = 55.0
            orch_c.state = st_c
            orch_c.save_state()

            seen_active: list[dict] = []
            def _cancel_mid_countdown() -> None:
                for _ in range(30):
                    ar = read_auto_resume_status(td)
                    if ar and ar.get("active"):
                        seen_active.append(ar)
                        write_control_command(td, "pause")
                        return
                    time.sleep(0.05)

            t = threading.Thread(target=_cancel_mid_countdown, daemon=True)
            t.start()
            res_cancel = orch_c.run_boot_auto_resume(delay_sec=2.0)
            t.join(timeout=5.0)
            self.assertTrue(seen_active, "Expected live auto_resume.json status during countdown")
            self.assertIsNotNone(res_cancel)
            self.assertEqual(res_cancel["status"], "PAUSED")
            self.assertIsNone(read_auto_resume_status(td))

            # TUI renders visible auto-resume banner when active
            tui_ar = render_dashboard_frame(td, sim_c.info(), {}, st_c, 8484, auto_resume=seen_active[0])
            self.assertIn("AUTO-RESUMING", tui_ar)
            self.assertIn("Press [P] to cancel", tui_ar)

            # Web UI exposes autoResumeBanner, btnResume, startFreshGuarded, and handles EROFS IPC fallback cleanly
            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                base = f"http://127.0.0.1:{port}"
                with urllib.request.urlopen(f"{base}/", timeout=5) as r:
                    html_spa = r.read().decode("utf-8")
                self.assertIn("autoResumeBanner", html_spa)
                self.assertIn("btnResume", html_spa)
                self.assertIn("startFreshGuarded", html_spa)
                self.assertIn("roWarnBanner", html_spa)

                with urllib.request.urlopen(f"{base}/api/status", timeout=5) as r:
                    st_api = json.loads(r.read().decode("utf-8"))
                self.assertIn("autoResume", st_api)
                self.assertIn("usbWritable", st_api)
                csrf = st_api["csrfToken"]

                # Simulate EROFS on primary control path -> write_control_command falls back to RAM IPC!
                orig_makedirs = os.makedirs
                def _ro_makedirs(p, exist_ok=False):
                    if p.startswith(os.path.join(os.path.abspath(td), "control")):
                        raise OSError(errno.EROFS, "Read-only file system")
                    return orig_makedirs(p, exist_ok=exist_ok)

                with mock.patch("undervolty_platform.os.makedirs", side_effect=_ro_makedirs):
                    req_p = urllib.request.Request(
                        f"{base}/api/action",
                        data=b'{"action":"pause"}',
                        headers={"Content-Type": "application/json", "X-Undervolty-Csrf": csrf, "Origin": base},
                        method="POST",
                    )
                    with urllib.request.urlopen(req_p, timeout=5) as r:
                        res_p = json.loads(r.read().decode("utf-8"))
                self.assertTrue(res_p["ok"])
                cmd_read = read_control_command(td)
                self.assertIsNotNone(cmd_read)
                self.assertEqual(cmd_read["action"], "pause")
                clear_control_commands(td)
            finally:
                srv.shutdown()
                srv.server_close()

    def test_watchdog_fed_during_long_hwctl_pulse_and_hard_crash_ceiling_never_bootloops(self) -> None:
        """Regression: HardwareBackend._run must ping /dev/watchdog every 0.5s during long pulse/bench calls,
        Phase 4 must abort cleanly if CO=+co_max already crashed, Phase 5 must back off after all-core hard crash,
        and 2 identical hard crashes must trigger BOOTLOOP_GUARD."""
        # 1. Verify HardwareBackend.pulse() feeds watchdog repeatedly during >1s uv-hwctl run
        with tempfile.TemporaryDirectory(prefix="uv-test-wd-") as td:
            fake_hwctl = os.path.join(td, "uv-hwctl")
            with open(fake_hwctl, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import json, sys, time\n"
                    "if len(sys.argv) > 1 and sys.argv[1] == 'pulse':\n"
                    "    time.sleep(1.3)\n"
                    "    print(json.dumps({'ok': True, 'passed': True, 'bursts': 42}))\n"
                    "else:\n"
                    "    print(json.dumps({'ok': True, 'eventCount': 0}))\n"
                )
            os.chmod(fake_hwctl, 0o755)

            class SpyWatchdog:
                def __init__(self) -> None:
                    self.pings = 0
                def ping(self) -> None:
                    self.pings += 1

            hb = HardwareBackend(hwctl_bin=fake_hwctl, allow_external_stressers=False)
            spy = SpyWatchdog()
            res = hb.run_workload("mwaitx_pulse", [0], 0, 1.3, 95.0, watchdog=spy)
            self.assertTrue(res["passed"])
            self.assertGreaterEqual(spy.pings, 3, f"Expected >=3 watchdog pings during 1.3s pulse, got {spy.pings}")

        # 2. Phase 4 hard crash at CO=+5 (co_max) must abort cleanly WITHOUT re-probing +5!
        with tempfile.TemporaryDirectory(prefix="uv-test-p4ceil-") as td:
            probed_p4: list[int] = []

            class RecSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    if core == 0:
                        probed_p4.append(offset)
                    return super().isolate_co(core, offset)

            sim = RecSim(true_limits=[-24, -24], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False, co_max=5)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase4_DeepIsolated"
            st["cores"]["0"]["phase2Done"] = True
            st["cores"]["0"]["phase3Done"] = True
            st["cores"]["0"]["deepIsolatedLimit"] = 5
            st["cores"]["0"]["failedOffsets"] = [-40, 2]
            orch.state = st
            orch.save_state()
            orch.write_precommit("Phase4_DeepIsolated", 0, 5, "mwaitx_pulse")

            res4 = orch.run(fresh=False)
            self.assertEqual(res4["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(res4["abortCategory"], "CORE_FREQUENCY_CEILING")
            self.assertEqual(probed_p4, [], f"Must NOT re-probe Core 0 after +5 hard crash: {probed_p4}")

        # 3. Phase 5 all-core combined_all_core hard crash (core=None) must back off deepest cores by +2
        with tempfile.TemporaryDirectory(prefix="uv-test-p5crash-") as td:
            sim5 = SimHardwareBackend(true_limits=[-20, -20], hard_crash_core=-1)
            orch5 = UndervoltyOrchestrator(data_root=td, backend=sim5, profile_name="SelfTest", use_watchdog=False, co_max=5)
            st5 = orch5._init_fresh_state(sim5.info())
            st5["baseline"] = {"ramGatePassed": True}
            st5["currentPhase"] = "Phase5_CombinedValidation"
            for cid in ("0", "1"):
                st5["cores"][cid]["phase2Done"] = True
                st5["cores"][cid]["phase3Done"] = True
                st5["cores"][cid]["phase4Done"] = True
                st5["cores"][cid]["deepIsolatedLimit"] = -26
                st5["cores"][cid]["combinedLimit"] = -26
            orch5.state = st5
            orch5.save_state()
            orch5.write_precommit("Phase5_CombinedValidation", None, None, "combined_all_core", {"coMap": {0: -26, 1: -26}})
            orch5._recover_from_precommit_crash()
            self.assertEqual(orch5.state["cores"]["0"]["combinedLimit"], -24)
            self.assertEqual(orch5.state["cores"]["1"]["combinedLimit"], -24)

        # 4. Global 2-strike identical hard-crash fuse aborts cleanly with BOOTLOOP_GUARD (e.g. Phase 0 CO=0 crash)
        with tempfile.TemporaryDirectory(prefix="uv-test-bootloop-") as td:
            sim0 = SimHardwareBackend(true_limits=[-20, -20], hard_crash_core=-1)
            orch0 = UndervoltyOrchestrator(data_root=td, backend=sim0, profile_name="SelfTest", use_watchdog=False)
            st0 = orch0._init_fresh_state(sim0.info())
            st0["crashHistory"] = [{
                "timestampUtc": "2026-12-26T00:00:00Z",
                "type": "HARD_CRASH",
                "phase": "Phase0_Baseline",
                "core": None,
                "offset": 0,
                "workload": "baseline_ram_gate",
            }]
            orch0.state = st0
            orch0.save_state()
            orch0.write_precommit("Phase0_Baseline", None, 0, "baseline_ram_gate")
            res0 = orch0.run(fresh=False)
            self.assertEqual(res0["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(res0["abortCategory"], "BOOTLOOP_GUARD")

    def test_phase3_relative_stretch_baseline_and_phase6_zero_clamp(self) -> None:
        """Regression: AM5 Spread-Spectrum (998,000 ppm) or steady low CO=0 stretch baseline must NOT wipe perfKnee to 0,
        genuine >= 3,500 ppm relative stretch drop DOES cap perfKnee, and Phase 6 buffer clamps <= 0 when comb <= 0."""
        with tempfile.TemporaryDirectory(prefix="uv-test-p3rel-") as td:
            class SpreadSpectrumSim(SimHardwareBackend):
                def bench(self, core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None):
                    if all_cores:
                        return super().bench(core=core, all_cores=True, duration_sec=duration_sec, threads_per_core=threads_per_core, watchdog=watchdog)
                    c = int(core or 0)
                    co = self.current_co.get(c, 0)
                    # Core 0: ASUS Spread-Spectrum ~998,000 ppm at all COs down to -36 (no real stretch -> knee stays -36!)
                    if c == 0:
                        sp = 998000
                        ops = 120000.0 * (1.0 + (-co) * 0.0012)
                    # Core 1: Low CO=0 baseline (820,000 ppm, simulating steady ratio offset) that stays steady at -20 (must NOT falsely fail at CO=0!)
                    elif c == 1:
                        sp = 820000 if co >= -20 else 810000
                        ops = 120000.0 * (1.0 + (-co) * 0.0010)
                    # Core 2: Spread-Spectrum 998,000 ppm down to -20, then genuine 5,000 ppm stretch drop at -24 (993,000 < 994,500 -> caps knee at -20!)
                    else:
                        sp = 998000 if co >= -20 else 993000
                        ops = 120000.0 * (1.0 + (-co) * 0.0010) if co >= -20 else 117000.0
                    eff = round(5950.0 * (sp / 1000000.0), 1)
                    return {
                        "ok": True, "passed": True, "totalScoreOpsPerSec": round(ops, 1),
                        "scoreOpsPerSec": round(ops, 1), "effectiveMhz": eff,
                        "stretchRatio": round(sp / 1000000.0, 6), "stretchPpm": sp,
                        "peakTempC": 62.0, "checksumOk": True, "smcaNewErrors": 0,
                    }

            sim = SpreadSpectrumSim(true_limits=[-36, -24, -30], stretch_knees=[-36, -20, -20], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase3_ClockStretch"
            st["cores"]["0"]["roughLimit"] = -36
            st["cores"]["1"]["roughLimit"] = -20
            st["cores"]["2"]["roughLimit"] = -28
            for cid in ("0", "1", "2"):
                st["cores"][cid]["phase2Done"] = True
            orch.state = st
            orch._phase3_clock_stretch()

            # Core 0: 998,000 ppm Spread-Spectrum must NOT trip stretch -> keeps full -36!
            self.assertEqual(orch.state["cores"]["0"]["perfKnee"], -36)
            # Core 1: CO=0 anchor at 820,000 ppm must NOT falsely wipe perfKnee to 0 -> keeps -20!
            self.assertEqual(orch.state["cores"]["1"]["perfKnee"], -20)
            # Core 2: Genuine 5,000 ppm relative drop + ops drop below -20 MUST cap perfKnee at -20!
            self.assertEqual(orch.state["cores"]["2"]["perfKnee"], -20)

        # Phase 6 <= 0 safety buffer clamp: 0-limit cores must NEVER get pushed into +3 overvolt!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6clamp-") as td:
            sim6 = SimHardwareBackend(true_limits=[-30, -30, -30, -30], hard_crash_core=-1)
            orch6 = UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False)
            st6 = orch6._init_fresh_state(sim6.info())
            st6["baseline"] = {"ramGatePassed": True}
            st6["currentPhase"] = "Phase6_LongSoak"
            st6["safetyBufferCo"] = 3
            st6["cores"]["0"]["combinedLimit"] = 0     # 0 + 3 clamped to 0 (never +3!)
            st6["cores"]["1"]["combinedLimit"] = -2    # -2 + 3 clamped to 0 (never +1!)
            st6["cores"]["2"]["combinedLimit"] = -20   # -20 + 3 = -17
            st6["cores"]["3"]["combinedLimit"] = 2     # positive comb (+2) still gets +3 -> +5 (capped at co_max)
            orch6.state = st6
            orch6._phase6_soak()

            self.assertEqual(orch6.state["cores"]["0"]["finalRecommendedCo"], 0)
            self.assertEqual(orch6.state["cores"]["1"]["finalRecommendedCo"], 0)
            self.assertEqual(orch6.state["cores"]["2"]["finalRecommendedCo"], -17)
            self.assertEqual(orch6.state["cores"]["3"]["finalRecommendedCo"], 5)

    def test_usb_core_scaled_estimates_runtime_tracking_and_allcore_crash_clarity(self) -> None:
        """Verify core-count-aware profile estimates (6C < 8C < 12C < 16C), live ETA/elapsed tracking,
        and explicit single-core vs all-core crash breakdown in /api/status, TUI, and FINAL_REPORT.md."""
        # 1. Core-count monotonic scaling
        e6 = estimate_usb_profile_minutes("Express", 6)
        e8 = estimate_usb_profile_minutes("Express", 8)
        e12 = estimate_usb_profile_minutes("Express", 12)
        e16 = estimate_usb_profile_minutes("Express", 16)
        self.assertTrue(18.0 <= e6 <= 30.0, f"Unexpected 6C Express estimate: {e6}")
        self.assertTrue(48.0 <= e16 <= 70.0, f"Unexpected 16C Express estimate: {e16}")
        self.assertLess(e6, e8)
        self.assertLess(e8, e12)
        self.assertLess(e12, e16)

        s6 = estimate_usb_profile_minutes("Standard", 6)
        s16 = estimate_usb_profile_minutes("Standard", 16)
        self.assertGreater(s16, s6 * 2.0)

        ests16 = get_all_usb_profile_estimates(16)
        self.assertIn("Express", ests16)
        self.assertIn("Standard", ests16)
        self.assertIn("Overnight", ests16)
        self.assertIn("FullWeek", ests16)
        self.assertEqual(format_elapsed_human(3909.0), "1h 05m")

        # 2. Live ETA > 0 during active phase & 0/Completed at completion + all-core crash breakdown
        with tempfile.TemporaryDirectory(prefix="uv-test-timing-") as td:
            sim = SimHardwareBackend(true_limits=[-30] * 16, dual_ccd=True, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="Express", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            orch.state = st
            orch._set_progress("Phase2_BinarySearch", 25.0, "Phase 2: Core 0")
            self.assertGreater(orch.state["progress"]["estimatedRemainingMin"], 35.0)
            self.assertTrue(orch.state["progress"]["etaText"].startswith("~"))

            # Simulate completed run with 1 all-core Phase 5 hard crash (0 per-core crashes) & 3909s runtime
            st["status"] = "COMPLETED"
            st["elapsedSeconds"] = 3909.0
            st["startedUtc"] = "2026-12-26T04:35:18.000000Z"
            st["completedUtc"] = "2026-12-26T05:40:27.000000Z"
            st["progress"] = {"phaseIndex": 7, "totalPhases": 8, "percentComplete": 100.0, "estimatedRemainingMin": 0.0, "etaText": "Completed", "elapsedSeconds": 3909.0, "activeStageLabel": "Completed"}
            for cid in st["cores"]:
                st["cores"][cid]["finalRecommendedCo"] = -35
                st["cores"][cid]["hardCrashes"] = 0
            st["crashHistory"] = [{
                "timestampUtc": "2026-12-26T05:37:13.000000Z",
                "type": "HARD_CRASH",
                "phase": "Phase5_CombinedValidation",
                "core": None,
                "offset": None,
                "workload": "combined_all_core",
            }]
            csum = summarize_crash_counts(st)
            self.assertEqual(csum, {"totalHardCrashes": 1, "perCoreHardCrashes": 0, "allCoreHardCrashes": 1})
            self.assertAlmostEqual(resolve_state_elapsed_seconds(st), 3909.0, places=1)

            ex = export_all_usb_artifacts(td, st)
            st["exports"] = ex
            orch.save_state()
            with open(ex["markdownReportPath"], "r", encoding="utf-8") as mf:
                md_txt = mf.read()
            self.assertIn("Total Run Time", md_txt)
            self.assertIn("1h 05m", md_txt)
            self.assertIn("1 all-core combined", md_txt)

            # TUI shows Run Time + all-core crash clarification
            tui_frame = render_dashboard_frame(td, sim.info(), sim.telemetry(), st, 8484)
            self.assertIn("1h 05m", tui_frame)
            self.assertIn("1 all-core", tui_frame)

            # Web /api/status surfaces profileEstimates, crashSummary, runTiming, and zero innerHTML
            srv, _ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                base = f"http://127.0.0.1:{port}"
                with urllib.request.urlopen(f"{base}/api/status", timeout=5) as r:
                    j = json.loads(r.read().decode("utf-8"))
                self.assertEqual(j["physicalCores"], 16)
                self.assertEqual(j["crashSummary"]["allCoreHardCrashes"], 1)
                self.assertEqual(j["crashSummary"]["perCoreHardCrashes"], 0)
                self.assertEqual(j["runTiming"]["elapsedText"], "1h 05m")
                self.assertIn("Express", j["profileEstimates"])
                self.assertGreater(j["profileEstimates"]["Express"]["minutes"], 45.0)
                with urllib.request.urlopen(f"{base}/", timeout=5) as r:
                    spa = r.read().decode("utf-8")
                self.assertNotIn("innerHTML", spa)
                self.assertIn("runTimeLine", spa)
                self.assertIn("kpiCrashSub", spa)
                self.assertIn("updateProfileSelectorEstimates", spa)
            finally:
                srv.shutdown()
                srv.server_close()


class TestUsbShiftLeftBareMetalGuards(unittest.TestCase):
    """Shift-left bare-metal regression gates catching long-run C0 contention, multi-reboot
    anti-bootloop false aborts, Phase 6 soft-backoff clobbers, abort banners, and build contracts."""

    def test_c0_warm_handoff_pauses_during_stressers_rearms_before_exit_and_no_180s_death(self) -> None:
        # 1. Default C0WarmHandoffScope has max_sec=0 (no 180s premature death in Overnight/FullWeek Phase 4!)
        scope_def = C0WarmHandoffScope(None, [0, 16], enabled=False)
        self.assertEqual(scope_def.max_sec, 0)
        scope_long = C0WarmHandoffScope(None, [0, 16], max_sec=7200, enabled=False)
        self.assertEqual(scope_long.max_sec, 7200)

        # 2. Real subprocess y-cruncher & mprime: verify hold-c0 pauses once stresser is running,
        #    re-arms RIGHT BEFORE mprime SIGTERM and BEFORE y-cruncher exit, handles >100KB stdout
        #    without pipe deadlock, and catches unexpected premature mprime crash!
        with tempfile.TemporaryDirectory(prefix="uv-test-c0-real-") as td:
            events_ts: list[tuple[str, float]] = []

            class TimedSpyC0Scope(C0WarmHandoffScope):
                def __init__(self, os_cpus):
                    super().__init__(None, os_cpus=os_cpus, max_sec=0, enabled=False)
                    self.active = True
                    self.resume_settle_ms: list[int] = []

                def pause(self, settle_ms: int = 10) -> None:
                    if self.paused:
                        return
                    self.paused = True
                    events_ts.append(("pause", time.monotonic()))

                def resume(self, settle_ms: int = 15) -> None:
                    if not self.paused:
                        return
                    self.paused = False
                    self.resume_settle_ms.append(settle_ms)
                    events_ts.append(("resume", time.monotonic()))

            class MockStresserBackend(HardwareBackend):
                def __init__(self, bins):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.allow_external_stressers = True
                    self.cpu_flags = {"avx2", "avx512f"}
                    self.stress_bins = bins
                    self.watchdog = None
                    self._active_c0_scope = None

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0}

                def telemetry(self):
                    return {"ok": True, "tctlC": 62.0}

            # 2a. Mock mprime that logs the exact monotonic timestamp when it receives SIGTERM
            sigterm_ts_file = os.path.join(td, "mprime_sigterm.txt")
            mp_bin = os.path.join(td, "mprime")
            with open(mp_bin, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import signal, sys, time\n"
                    "def _on_term(signum, frame):\n"
                    f"    open({sigterm_ts_file!r}, 'w').write(f'{{time.monotonic():.6f}}')\n"
                    "    sys.exit(0)\n"
                    "signal.signal(signal.SIGTERM, _on_term)\n"
                    "while True:\n"
                    "    time.sleep(0.05)\n"
                )
            os.chmod(mp_bin, 0o755)

            # 2b. Mock y-cruncher that emits >100 KB stdout (proves zero 64KB pipe deadlock!) and runs 1.6s
            yc_bin = os.path.join(td, "y-cruncher")
            with open(yc_bin, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import sys, time\n"
                    "for i in range(1600):\n"
                    "    sys.stdout.write(f'Iteration {i:04d}: checksum ok, Total Errors: 0' + ' ' * 40 + '\\n')\n"
                    "sys.stdout.flush()\n"
                    "time.sleep(1.5)\n"
                    "print('Test Passed! Total Errors: 0')\n"
                )
            os.chmod(yc_bin, 0o755)

            hb = MockStresserBackend({"ycruncher": yc_bin, "mprime": mp_bin})

            # Verify mprime pauses hold-c0 while running and re-arms BEFORE SIGTERM arrives!
            spy_mp = TimedSpyC0Scope([0, 16])
            events_ts.clear()
            r_mp = hb.run_workload("mprime_sse_huge", [0, 16], 0, 0.8, 95.0, c0_scope=spy_mp)
            self.assertTrue(r_mp["passed"], f"Mock mprime failed: {r_mp}")
            self.assertFalse(spy_mp.paused, "hold-c0 must be re-armed after mprime finishes")
            self.assertEqual([e[0] for e in events_ts], ["pause", "resume"])
            self.assertTrue(os.path.isfile(sigterm_ts_file))
            with open(sigterm_ts_file, encoding="utf-8") as sf:
                sigterm_ts = float(sf.read().strip())
            pause_ts = events_ts[0][1]
            resume_ts = events_ts[1][1]
            self.assertLess(pause_ts, resume_ts)
            self.assertLessEqual(resume_ts, sigterm_ts, "hold-c0 MUST re-arm BEFORE SIGTERM stops mprime!")

            # Verify y-cruncher pauses hold-c0 while running, does NOT deadlock on >100KB stdout, and re-arms!
            spy_yc = TimedSpyC0Scope([0, 16])
            events_ts.clear()
            r_yc = hb._run_external_pinned(
                [yc_bin], "ycruncher_kagari", "y-cruncher", [0, 16],
                limit_sec=5.0, max_temp_c=95.0, pre_events=0, watchdog=None,
                stop_at_duration=False, c0_scope=spy_yc, natural_exit_sec=2.0,
            )
            self.assertTrue(r_yc["passed"], f"Mock y-cruncher (>100KB stdout) failed: {r_yc}")
            self.assertFalse(spy_yc.paused, "hold-c0 must be re-armed after y-cruncher exits")
            self.assertEqual([e[0] for e in events_ts], ["pause", "resume"])

            # Verify premature mprime crash (non-zero exit / SIGSEGV before limit_sec) is CAUGHT as CALC_ERROR!
            mp_crash = os.path.join(td, "mprime_crash")
            with open(mp_crash, "w", encoding="utf-8") as f:
                f.write("#!/usr/bin/env python3\nimport os, signal, time\ntime.sleep(0.25)\nos.kill(os.getpid(), signal.SIGSEGV)\n")
            os.chmod(mp_crash, 0o755)
            hb_crash = MockStresserBackend({"mprime": mp_crash})
            spy_cr = TimedSpyC0Scope([0, 16])
            events_ts.clear()
            r_cr = hb_crash.run_workload("mprime_avx2_small", [0, 16], 0, 3.0, 95.0, c0_scope=spy_cr)
            self.assertFalse(r_cr["passed"], "Premature mprime SIGSEGV must NOT falsely pass!")
            self.assertEqual(r_cr["reason"], "CALC_ERROR")
            self.assertFalse(spy_cr.paused, "hold-c0 must still be re-armed after premature stresser crash")
            self.assertTrue(spy_cr.resume_settle_ms and spy_cr.resume_settle_ms[-1] >= 10,
                            f"Early-exit finally resume must settle >= 10ms before SMU reset: {spy_cr.resume_settle_ms}")

            # Verify premature mprime exit with rc==0 before limit_sec is ALSO caught as CALC_ERROR (continuous torture never self-exits!)
            mp_early0 = os.path.join(td, "mprime_early0")
            with open(mp_early0, "w", encoding="utf-8") as f:
                f.write("#!/usr/bin/env python3\nimport sys, time\ntime.sleep(0.25)\nprint('No work')\nsys.exit(0)\n")
            os.chmod(mp_early0, 0o755)
            hb_early0 = MockStresserBackend({"mprime": mp_early0})
            r_early0 = hb_early0.run_workload("mprime_sse_huge", [0, 16], 0, 3.0, 95.0)
            self.assertFalse(r_early0["passed"], "Premature mprime exit with rc==0 must NOT falsely pass!")
            self.assertEqual(r_early0["reason"], "CALC_ERROR")

            # Verify mprime stdout 'Hardware failure detected' triggers CALC_ERROR even if results.txt is absent
            mp_hwfail = os.path.join(td, "mprime_hwfail")
            with open(mp_hwfail, "w", encoding="utf-8") as f:
                f.write("#!/usr/bin/env python3\nimport signal, sys, time\nsignal.signal(signal.SIGTERM, lambda s, fr: sys.exit(0))\nprint('Hardware failure detected!', flush=True)\nwhile True:\n    time.sleep(0.05)\n")
            os.chmod(mp_hwfail, 0o755)
            hb_hwfail = MockStresserBackend({"mprime": mp_hwfail})
            r_hwfail = hb_hwfail.run_workload("mprime_sse_huge", [0, 16], 0, 0.5, 95.0)
            self.assertFalse(r_hwfail["passed"], "mprime stdout 'Hardware failure detected' must fail!")
            self.assertEqual(r_hwfail["reason"], "CALC_ERROR")

            # Verify hung y-cruncher killed by limit_sec timeout (SIGTERM) MUST fail as TIMEOUT (never pass!)
            yc_hang = os.path.join(td, "yc_hang")
            with open(yc_hang, "w", encoding="utf-8") as f:
                f.write("#!/usr/bin/env python3\nimport time\ntime.sleep(30)\n")
            os.chmod(yc_hang, 0o755)
            r_hang = hb._run_external_pinned(
                [yc_hang], "ycruncher_kagari", "y-cruncher", [0, 16],
                limit_sec=0.5, max_temp_c=95.0, pre_events=0, watchdog=None,
                stop_at_duration=False,
            )
            self.assertFalse(r_hang["passed"], "Hung y-cruncher terminated by timeout SIGTERM must NOT pass!")
            self.assertEqual(r_hang["reason"], "TIMEOUT")

        # 3. Asymmetric 16-core Dual-CCD 9950X3D simulation: assert c0_scope is PAUSED during
        #    every Phase 2 & Phase 4 stresser and ACTIVE during isolate_co/reset_co, catching weak
        #    CCD1 cores individually while strong CCD0 cores keep full depth!
        with tempfile.TemporaryDirectory(prefix="uv-test-c0-9950-") as td:
            c0_during_smu: list[tuple[str, bool]] = []
            c0_during_stress: list[tuple[str, bool]] = []

            class C0InvariantSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    sc = getattr(self, "_active_c0_scope", None)
                    if sc is not None:
                        c0_during_smu.append(("isolate_co", sc.paused))
                    return super().isolate_co(core, offset)

                def reset_co(self):
                    sc = getattr(self, "_active_c0_scope", None)
                    if sc is not None:
                        c0_during_smu.append(("reset_co", sc.paused))
                    return super().reset_co()

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    eff = c0_scope if c0_scope is not None else getattr(self, "_active_c0_scope", None)
                    if eff is not None and workload in ("ycruncher_kizuna", "ycruncher_kagari", "mprime_sse_huge", "mprime_avx2_small"):
                        res = super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=eff)
                        # Verify C0 was actually paused inside super().run_workload by checking event log tail
                        c0_during_stress.append((workload, len(self.c0_handoff_events) >= 2 and self.c0_handoff_events[-2][0] == "pause" and self.c0_handoff_events[-1][0] == "resume"))
                        return res
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=eff)

            # CCD0 (cores 0..7): strong -38..-40; CCD1 (cores 8..15): weak preferred cores (-22..-28)
            limits = [-40, -40, -38, -40, -38, -40, -38, -40, -24, -22, -28, -26, -28, -24, -30, -28]
            sim = C0InvariantSim(true_limits=limits, stretch_knees=limits, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch.run(fresh=True)
            self.assertEqual(st["status"], "COMPLETED")
            self.assertTrue(c0_during_smu, "Expected SMU calls inside C0 warm-handoff scope")
            self.assertTrue(all(paused is False for _, paused in c0_during_smu), f"C0 must be ACTIVE during isolate_co/reset_co: {c0_during_smu[:10]}")
            self.assertTrue(c0_during_stress, "Expected stresser runs inside C0 warm-handoff scope")
            self.assertTrue(all(was_paused for _, was_paused in c0_during_stress), f"C0 must be PAUSED during every y-cruncher/mprime run: {c0_during_stress[:10]}")
            # Strong CCD0 cores retain deep undervolt while weak CCD1 core 9 is caught individually!
            self.assertLessEqual(st["cores"]["0"]["finalRecommendedCo"], -36)
            self.assertGreaterEqual(st["cores"]["9"]["finalRecommendedCo"], -20)

    def test_phase5_and_phase6_co_fingerprint_bootloop_guard_and_multi_reboot_progression(self) -> None:
        """Multi-reboot campaign: progressing Phase 5 & Phase 6 hard crashes MUST NOT falsely trip
        BOOTLOOP_GUARD, while exact-same (coMap + csSpec) crashing twice MUST trip BOOTLOOP_GUARD!"""
        # 1. Phase 5: 2 consecutive progressing hard crashes (-38 -> -36 -> -34) -> MUST complete, NOT bootloop!
        with tempfile.TemporaryDirectory(prefix="uv-test-p5-prog-") as td:
            class Phase5TwoCrashSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kizuna" and core_index == -1 and min(self.current_co.values()) <= -36:
                        raise SystemError(f"SIMULATED_P5_HARD_CRASH min={min(self.current_co.values())}")
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim5 = Phase5TwoCrashSim(true_limits=[-40] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            orch_init = UndervoltyOrchestrator(data_root=td, backend=sim5, profile_name="SelfTest", use_watchdog=False)
            st5 = orch_init._init_fresh_state(sim5.info())
            st5["baseline"] = {"ramGatePassed": True}
            st5["currentPhase"] = "Phase5_CombinedValidation"
            for cid in st5["cores"]:
                st5["cores"][cid]["phase2Done"] = True
                st5["cores"][cid]["phase3Done"] = True
                st5["cores"][cid]["phase4Done"] = True
                st5["cores"][cid]["deepIsolatedLimit"] = -38
                st5["cores"][cid]["combinedLimit"] = -38
            orch_init.state = st5
            orch_init.save_state()

            # Boot 1: crashes at -38 -> precommit stores offset=-38 and full 16-core coFingerprint
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim5, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            mk1 = read_precommit_slot(os.path.join(td, "state", "precommit_marker.json"))
            self.assertIsNotNone(mk1)
            self.assertEqual(mk1["offset"], -38)
            self.assertEqual(mk1["extra"]["coFingerprint"], format_co_map_fingerprint({i: -38 for i in range(16)}))

            # Boot 2: recovers -38 -> -36, then crashes again at -36!
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim5, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            mk2 = read_precommit_slot(os.path.join(td, "state", "precommit_marker.json"))
            self.assertIsNotNone(mk2)
            self.assertEqual(mk2["offset"], -36)
            self.assertNotEqual(mk2["extra"]["coFingerprint"], mk1["extra"]["coFingerprint"])

            # Boot 3: recovers -36 -> -34 -> MUST NOT trip BOOTLOOP_GUARD -> completes cleanly!
            final5 = UndervoltyOrchestrator(data_root=td, backend=sim5, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            self.assertEqual(final5["status"], "COMPLETED", f"Progressing Phase 5 crashes falsely aborted: {final5.get('abortReason')}")
            self.assertEqual(final5["cores"]["0"]["combinedLimit"], -34)

        # 2. Exact user 9950X3D Overnight Phase 6 scenario:
        #    Start at -36 -> soft error (-36 -> -35) -> hard crash #1 at -35 -> reboot (MUST resume at -34, NOT -35!)
        #    -> hard crash #2 at -34 -> reboot (MUST NOT trip BOOTLOOP_GUARD; resumes at -33!) -> COMPLETES!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-overnight-") as td:
            seen_p6_min_cos: list[int] = []
            soft_fired = {"done": False}

            class OvernightPhase6Sim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kagari" and core_index == -1:
                        cur_min = min(self.current_co.values())
                        seen_p6_min_cos.append(cur_min)
                        if cur_min == -36 and not soft_fired["done"]:
                            soft_fired["done"] = True
                            return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 75.0}
                        if cur_min <= -34:
                            raise SystemError(f"SIMULATED_P6_HARD_CRASH min={cur_min}")
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim6 = OvernightPhase6Sim(true_limits=[-40] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            o6_init = UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False)
            st6 = o6_init._init_fresh_state(sim6.info())
            st6["baseline"] = {"ramGatePassed": True}
            st6["currentPhase"] = "Phase6_LongSoak"
            st6["safetyBufferCo"] = 2
            st6["curveShaper"]["done"] = True
            for cid in st6["cores"]:
                st6["cores"][cid]["phase2Done"] = True
                st6["cores"][cid]["phase3Done"] = True
                st6["cores"][cid]["phase4Done"] = True
                st6["cores"][cid]["combinedLimit"] = -38  # -38 + 2 = -36
            o6_init.state = st6
            o6_init.save_state()

            # Boot 1: -36 soft error -> backs off to -35 -> hard crash #1 at -35!
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            mk_p6_1 = read_precommit_slot(os.path.join(td, "state", "precommit_marker.json"))
            self.assertEqual(mk_p6_1["offset"], -35)

            # Boot 2: recovers -35 -> -34 (MUST NOT clobber back to -35!), then hard crash #2 at -34!
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            mk_p6_2 = read_precommit_slot(os.path.join(td, "state", "precommit_marker.json"))
            self.assertEqual(mk_p6_2["offset"], -34)

            # Boot 3: recovers -34 -> -33 (different fingerprint -> MUST NOT trip BOOTLOOP_GUARD!) -> completes at -33!
            final6 = UndervoltyOrchestrator(data_root=td, backend=sim6, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            self.assertEqual(final6["status"], "COMPLETED", f"Progressing Phase 6 crashes falsely aborted: {final6.get('abortReason')}")
            self.assertEqual(final6["cores"]["0"]["finalRecommendedCo"], -33)
            self.assertEqual(final6["cores"]["0"]["combinedLimit"], -35)
            # Strictly monotonic progression: -36 -> -35 -> -34 -> -33 (NEVER repeated -35!)
            self.assertEqual(seen_p6_min_cos[:4], [-36, -35, -34, -33], f"Unexpected Phase 6 CO sequence: {seen_p6_min_cos}")

        # 3. Phase 6 Curve Shaper active -> crash #1 resets CS to "" (same CO -30) -> crash #2 at CO -30 w/ CS=""
        #    MUST NOT trip BOOTLOOP_GUARD because csSpec changed in coFingerprint -> backs off CO to -29 -> completes!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-csfp-") as td:
            class Phase6CsThenCoCrashSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kagari" and core_index == -1:
                        if self.current_cs["Med"][2] < 0 or min(self.current_co.values()) <= -30:
                            raise SystemError("SIMULATED_P6_CS_OR_CO_CRASH")
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_cs = Phase6CsThenCoCrashSim(true_limits=[-32, -32], combined_penalty=[0, 0], hard_crash_core=-1)
            o_cs = UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False)
            st_cs = o_cs._init_fresh_state(sim_cs.info())
            st_cs["baseline"] = {"ramGatePassed": True}
            st_cs["currentPhase"] = "Phase6_LongSoak"
            st_cs["safetyBufferCo"] = 2
            st_cs["curveShaper"].update({"done": True, "tuned": True, "medFreqFinal": -6, "spec": "med:0,-6,-6"})
            for cid in st_cs["cores"]:
                st_cs["cores"][cid]["combinedLimit"] = -32
            o_cs.state = st_cs
            o_cs.save_state()

            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            fin_cs = UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            self.assertEqual(fin_cs["status"], "COMPLETED")
            self.assertFalse(fin_cs["curveShaper"]["tuned"])
            self.assertEqual(fin_cs["cores"]["0"]["finalRecommendedCo"], -29)

        # 4. Exact same Phase 6 AND Phase 5 coMap crashing TWICE without progressing MUST trip BOOTLOOP_GUARD!
        for ph_name, wl_name in (("Phase6_LongSoak", "soak_block"), ("Phase5_CombinedValidation", "combined_all_core")):
            with tempfile.TemporaryDirectory(prefix="uv-test-same-bl-") as td:
                sim_bl = SimHardwareBackend(true_limits=[-30, -30], hard_crash_core=-1)
                o_bl = UndervoltyOrchestrator(data_root=td, backend=sim_bl, profile_name="SelfTest", use_watchdog=False)
                st_bl = o_bl._init_fresh_state(sim_bl.info())
                st_bl["baseline"] = {"ramGatePassed": True}
                st_bl["currentPhase"] = ph_name
                stuck_map = {0: -28, 1: -28}
                stuck_fp = format_co_map_fingerprint(stuck_map)
                st_bl["crashHistory"] = [{
                    "timestampUtc": "2026-12-26T16:48:00Z",
                    "type": "HARD_CRASH",
                    "phase": ph_name,
                    "core": None,
                    "offset": -28,
                    "workload": wl_name,
                    "coFingerprint": stuck_fp,
                }]
                o_bl.state = st_bl
                o_bl.save_state()
                o_bl.write_precommit(ph_name, None, -28, wl_name, {"coMap": stuck_map, "coFingerprint": stuck_fp})
                res_bl = o_bl.run(fresh=False)
                self.assertEqual(res_bl["status"], "ABORTED_BASELINE_UNSTABLE")
                self.assertEqual(res_bl["abortCategory"], "BOOTLOOP_GUARD")
                self.assertIn(stuck_fp, res_bl["abortReason"])

    def test_phase6_soft_backoff_preserved_across_reboot_including_near_zero_clamp(self) -> None:
        """Phase 6 soft-error +1 backoff MUST survive a reboot (both deep negative AND near-0 clamp
        where comb=-1, buf=3 -> 0 -> +1 must stay +1 without dropping to 0 or jumping to +4!)."""
        # Case A: comb=-1, buf=3 -> starts at 0 (zero clamp) -> soft fail -> +1 -> reboot -> MUST resume at +1!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-zero-reboot-") as td:
            seen_c0: list[int] = []
            soft_once = {"done": False}

            class NearZeroSoftSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kagari" and core_index == -1:
                        seen_c0.append(self.current_co[0])
                        if self.current_co[0] == 0 and not soft_once["done"]:
                            soft_once["done"] = True
                            return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "failingCoreHint": 0, "smcaNewErrors": 0, "peakTempC": 70.0}
                        if self.current_co[0] == 1 and len(seen_c0) == 2:
                            # Simulate clean pause/reboot right after +1 soft backoff took effect
                            write_control_command(td, "pause")
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            # Use Express (soakTotalSec=120s -> 15s instant simulated blocks) so pause triggers mid-soak cleanly!
            sim_z = NearZeroSoftSim(true_limits=[-10, -20], hard_crash_core=-1)
            o_z1 = UndervoltyOrchestrator(data_root=td, backend=sim_z, profile_name="Express", use_watchdog=False)
            st_z = o_z1._init_fresh_state(sim_z.info())
            st_z["baseline"] = {"ramGatePassed": True}
            st_z["currentPhase"] = "Phase6_LongSoak"
            st_z["safetyBufferCo"] = 3
            st_z["curveShaper"]["done"] = True
            st_z["cores"]["0"]["combinedLimit"] = -1  # init_fin = min(0, -1+3) = 0
            st_z["cores"]["1"]["combinedLimit"] = -20 # init_fin = -17
            o_z1.state = st_z
            o_z1.save_state()

            # Run 1: soft error on Core 0 at 0 -> backs off to +1, runs 1 block at +1, then pauses mid-soak
            res1 = o_z1.run(fresh=False)
            self.assertEqual(res1["status"], "PAUSED")
            self.assertEqual(res1["cores"]["0"]["finalRecommendedCo"], 1)
            self.assertEqual(res1["cores"]["1"]["finalRecommendedCo"], -17)

            # Run 2 (fresh orchestrator after simulated reboot): MUST resume Core 0 at +1 (NOT 0 and NOT +4!)
            o_z2 = UndervoltyOrchestrator(data_root=td, backend=sim_z, profile_name="Express", use_watchdog=False)
            res2 = o_z2.run(fresh=False)
            self.assertEqual(res2["status"], "COMPLETED")
            self.assertEqual(res2["cores"]["0"]["finalRecommendedCo"], 1)
            self.assertEqual(res2["cores"]["1"]["finalRecommendedCo"], -17)
            self.assertEqual(seen_c0[0], 0)
            self.assertTrue(all(v == 1 for v in seen_c0[1:]), f"Core 0 drifted across reboot: {seen_c0}")

        # Case B: Legacy state.json (pre-patch without soak.initialized, adjustments=1, comb=-38, final=-35)
        #         MUST preserve -35 on resume instead of clobbering back to -36!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-legacy-") as td:
            seen_leg: list[int] = []

            class RecLegSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kagari" and core_index == -1:
                        seen_leg.append(self.current_co[0])
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_l = RecLegSim(true_limits=[-40, -40], hard_crash_core=-1)
            o_l = UndervoltyOrchestrator(data_root=td, backend=sim_l, profile_name="SelfTest", use_watchdog=False)
            st_l = o_l._init_fresh_state(sim_l.info())
            st_l["baseline"] = {"ramGatePassed": True}
            st_l["currentPhase"] = "Phase6_LongSoak"
            st_l["safetyBufferCo"] = 2
            st_l["soak"] = {"cleanSecondsElapsed": 0.0, "adjustments": 1, "done": False}
            st_l["curveShaper"]["done"] = True
            for cid in st_l["cores"]:
                st_l["cores"][cid]["combinedLimit"] = -38
                st_l["cores"][cid]["discoveredFinalCo"] = -35
                st_l["cores"][cid]["finalRecommendedCo"] = -35
            o_l.state = st_l
            o_l.save_state()
            fin_l = o_l.run(fresh=False)
            self.assertEqual(fin_l["status"], "COMPLETED")
            self.assertEqual(seen_leg[0], -35, f"Legacy soft backoff was clobbered: {seen_leg}")
            self.assertEqual(fin_l["cores"]["0"]["finalRecommendedCo"], -35)

    def test_aborted_run_displays_red_banner_in_tui_web_and_reports(self) -> None:
        """Both Monitor TUI, Phone Web UI, and USB reports MUST prominently display abortReason on ABORTED*."""
        with tempfile.TemporaryDirectory(prefix="uv-test-abort-ui-") as td:
            sim = SimHardwareBackend(true_limits=[-30] * 16, dual_ccd=True, hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="Overnight", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            reason_msg = (
                "Anti-bootloop guard stopped repeated hard crash "
                "(Phase6_LongSoak, core=None, co=-35, workload=soak_block, coMap=0:-35,1:-35)."
            )
            st["status"] = "ABORTED_BASELINE_UNSTABLE"
            st["abortCategory"] = "BOOTLOOP_GUARD"
            st["abortReason"] = reason_msg
            st["progress"]["activeStageLabel"] = "Aborted (BOOTLOOP_GUARD) — SMU reset to safe CO=0"
            st["exports"] = export_all_usb_artifacts(td, st)
            orch.state = st
            orch.save_state()

            # 1. Monitor TUI renders unmistakable red abort banner with category + reason AND hides stale ETA!
            st["progress"]["etaText"] = "~2h"
            tui_abort = render_dashboard_frame(td, sim.info(), sim.telemetry(), st, 8484)
            self.assertIn("RUN ABORTED", tui_abort)
            self.assertIn("BOOTLOOP_GUARD", tui_abort)
            self.assertIn(reason_msg, tui_abort)
            self.assertIn("\x1b[31m", tui_abort)
            self.assertNotIn("ETA:", tui_abort, "Aborted TUI frame must NOT show stale ETA!")

            # Non-aborted RUNNING frame must NOT show RUN ABORTED
            st_ok = dict(st, status="RUNNING", abortCategory="", abortReason="")
            tui_run = render_dashboard_frame(td, sim.info(), sim.telemetry(), st_ok, 8484)
            self.assertNotIn("RUN ABORTED", tui_run)

            # 2. Exported USB reports include abortReason & refuse UV1/profile export
            with open(st["exports"]["markdownReportPath"], encoding="utf-8") as mf:
                md_txt = mf.read()
            with open(st["exports"]["biosTextPath"], encoding="utf-8") as tf:
                txt_txt = tf.read()
            with open(st["exports"]["htmlReportPath"], encoding="utf-8") as hf:
                html_txt = hf.read()
            self.assertIn(reason_msg, md_txt)
            self.assertIn(reason_msg, txt_txt)
            self.assertIn(reason_msg, html_txt)
            self.assertNotIn("profilePath", st["exports"])

            # 3. Phone Web UI serves #abortBanner with zero innerHTML, clears stale ETA in /api/status,
            #    and SSR /?view=bios shows red abort warning while suppressing unverified BIOS QR SVG!
            for cid in st["cores"]:
                st["cores"][cid]["finalRecommendedCo"] = -33
            orch.save_state()
            srv, _ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                base = f"http://127.0.0.1:{port}"
                with urllib.request.urlopen(f"{base}/api/status", timeout=5) as r:
                    api = json.loads(r.read().decode("utf-8"))
                self.assertEqual(api["state"]["status"], "ABORTED_BASELINE_UNSTABLE")
                self.assertEqual(api["state"]["abortCategory"], "BOOTLOOP_GUARD")
                self.assertEqual(api["state"]["abortReason"], reason_msg)
                self.assertEqual(api["runTiming"]["etaText"], "Aborted")
                with urllib.request.urlopen(f"{base}/", timeout=5) as r:
                    spa = r.read().decode("utf-8")
                self.assertIn("abortBanner", spa)
                self.assertIn("abortBannerTitle", spa)
                self.assertIn("abortBannerReason", spa)
                self.assertIn("pill bad", spa)
                self.assertNotIn("innerHTML", spa)
                with urllib.request.urlopen(f"{base}/?view=bios", timeout=5) as r:
                    bios_ab = r.read().decode("utf-8")
                self.assertIn("ssrAbortBanner", bios_ab)
                self.assertIn("BOOTLOOP_GUARD", bios_ab)
                self.assertIn(reason_msg, bios_ab)
                self.assertIn("(Unverified)", bios_ab)
                self.assertNotIn("<svg", bios_ab, "Aborted SSR /?view=bios must NOT emit scannable BIOS QR SVG!")
            finally:
                srv.shutdown()
                srv.server_close()

        # 4. Phase 6 short-circuits mwaitx_pulse when ycruncher_kagari fails, and Pause/Abort resets Curve Shaper!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-shortcircuit-") as td:
            workloads_seen: list[str] = []
            reset_cs_calls = {"n": 0}

            class ShortCircuitSim(SimHardwareBackend):
                def reset_cs(self):
                    reset_cs_calls["n"] += 1
                    return super().reset_cs()

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    workloads_seen.append(workload)
                    if workload == "ycruncher_kagari":
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "THERMAL_LIMIT", "smcaNewErrors": 0, "peakTempC": 99.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_sc = ShortCircuitSim(true_limits=[-30, -30], hard_crash_core=-1)
            o_sc = UndervoltyOrchestrator(data_root=td, backend=sim_sc, profile_name="SelfTest", use_watchdog=False)
            st_sc = o_sc._init_fresh_state(sim_sc.info())
            st_sc["baseline"] = {"ramGatePassed": True}
            st_sc["currentPhase"] = "Phase6_LongSoak"
            st_sc["curveShaper"].update({"done": True, "tuned": True, "medFreqFinal": -6, "spec": "med:0,-6,-6"})
            for cid in st_sc["cores"]:
                st_sc["cores"][cid]["combinedLimit"] = -30
            o_sc.state = st_sc
            o_sc.save_state()

            res_sc = o_sc.run(fresh=False)
            self.assertEqual(res_sc["status"], "ABORTED_THERMAL_LIMIT")
            self.assertEqual(res_sc["progress"]["etaText"], "Aborted")
            self.assertEqual(workloads_seen, ["ycruncher_kagari"], f"mwaitx_pulse must NOT run after r1 failed: {workloads_seen}")
            self.assertGreaterEqual(reset_cs_calls["n"], 1)
            self.assertEqual(sim_sc.current_cs["Med"], (0, 0, 0))

            # Pause command during Phase 6 must ALSO reset active Curve Shaper to 0!
            sim_sc.set_cs("med:0,-6,-6")
            write_control_command(td, "pause")
            with self.assertRaises(PauseRequested):
                o_sc.check_control_commands()
            self.assertEqual(sim_sc.current_cs["Med"], (0, 0, 0), "Pause must reset active Zen 5 Curve Shaper to 0!")

    def test_usb_shift_left_static_and_bare_metal_contracts(self) -> None:
        """Shift-left static & native compile gates catching LF-only violations, GRUB shim_lock/prefix
        regressions, isolcpus domain traps, NVMe blacklist omissions, and uv-hwctl hold-c0 180s cap."""
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

        # 1. Strict LF-only line endings on ALL tracked/source files in usb-os/
        crlf_files: list[str] = []
        for dirpath, dirnames, filenames in os.walk(usb_os_root):
            dirnames[:] = [d for d in dirnames if d not in ("dist", "__pycache__", ".git")]
            for fn in filenames:
                if fn.endswith((".pyc", ".o", ".ko", ".iso", ".img")):
                    continue
                fp = os.path.join(dirpath, fn)
                with open(fp, "rb") as rf:
                    raw = rf.read()
                if b"\r\n" in raw:
                    crlf_files.append(os.path.relpath(fp, usb_os_root))
        self.assertEqual(crlf_files, [], f"CRLF line endings found in usb-os/ (must be LF-only): {crlf_files}")

        # 2. build-iso.sh bare-metal UEFI/NVMe/scheduler/HID/FAT32 contracts
        with open(os.path.join(usb_os_root, "build", "build-iso.sh"), encoding="utf-8") as bf:
            build_sh = bf.read()
        self.assertGreaterEqual(build_sh.count("--disable-shim-lock"), 2, "Both grub-mkrescue and grub-mkstandalone MUST use --disable-shim-lock!")
        self.assertNotIn("set prefix=($root)", build_sh, "BOOTX64.EFI must NEVER override prefix away from (memdisk)/boot/grub!")
        self.assertIn("modprobe.blacklist=nvme", build_sh)
        self.assertIn("nohz_full=1-N", build_sh)
        self.assertIn("rcu_nocbs=1-N", build_sh)
        self.assertNotIn("nohz_full=1-63", build_sh, "Linux 7.0 rejects nohz_full=1-63 on <64T CPUs!")
        self.assertNotIn("rcu_nocbs=1-63", build_sh, "Linux 7.0 rejects rcu_nocbs=1-63 on <64T CPUs!")
        self.assertIn("irqaffinity=0", build_sh)
        self.assertNotIn("isolcpus=", build_sh, "Never reintroduce isolcpus=...,domain trap!")
        self.assertIn("fsck.fat", build_sh)
        self.assertIn("usbhid", build_sh)

        # 3. init script zero-NVMe & auto-resume contracts
        with open(os.path.join(usb_os_root, "init", "init"), encoding="utf-8") as inf:
            init_sh = inf.read()
        self.assertIn("/dev/nvme*)", init_sh)
        self.assertIn("fsck.fat -a -w", init_sh)
        self.assertIn("--boot-auto-resume", init_sh)

        # 4. uv-hwctl.c hold-c0 unlimited lifetime contract + native -Wall -Wextra -Werror compile & live test
        with open(os.path.join(usb_os_root, "tools", "uv-hwctl.c"), encoding="utf-8") as cf:
            hwctl_c = cf.read()
        hold_idx = hwctl_c.index("static int cmd_hold_c0(")
        hold_end = hwctl_c.index("static void print_usage(", hold_idx)
        hold_fn = hwctl_c[hold_idx:hold_end]
        self.assertNotIn("max_sec > 180", hold_fn, "cmd_hold_c0 must NOT cap lifetime at 180s!")
        self.assertIn("if (max_sec > 0)", hold_fn, "cmd_hold_c0 must allow max_sec == 0 without arming SIGALRM!")

        if sys.platform.startswith("linux") and shutil.which("gcc"):
            with tempfile.TemporaryDirectory(prefix="uv-test-hwctl-cc-") as td:
                out_bin = os.path.join(td, "uv-hwctl")
                cc = subprocess.run(
                    [
                        "gcc", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-I", os.path.join(usb_os_root, "kmod"),
                        os.path.join(usb_os_root, "tools", "uv-hwctl.c"),
                        "-o", out_bin, "-lpthread", "-lm",
                    ],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(cc.returncode, 0, f"uv-hwctl.c failed -Werror compile:\n{cc.stderr}")
                # Live native test of hold-c0 --max-sec 0:
                # READY -> SIGUSR1 pause (assert 0 wakeups on paused worker thread!) -> SIGUSR2 resume -> SIGTERM exit 0
                p = subprocess.Popen(
                    [out_bin, "hold-c0", "--cpus", "0", "--max-sec", "0"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                try:
                    ready = (p.stdout.readline() if p.stdout else "").strip()
                    self.assertEqual(ready, "READY")
                    p.send_signal(signal.SIGUSR1)
                    time.sleep(0.05)

                    def _worker_voluntary_switches(pid: int) -> int:
                        tot = 0
                        task_dir = f"/proc/{pid}/task"
                        for tid in os.listdir(task_dir):
                            if tid == str(pid):
                                continue
                            with open(f"{task_dir}/{tid}/status", encoding="utf-8") as sf:
                                for ln in sf:
                                    if ln.startswith("voluntary_ctxt_switches:"):
                                        tot += int(ln.split()[1])
                        return tot

                    sw1 = _worker_voluntary_switches(p.pid)
                    time.sleep(0.4)
                    sw2 = _worker_voluntary_switches(p.pid)
                    self.assertLessEqual(
                        sw2 - sw1,
                        1,
                        f"Paused hold-c0 worker thread must sleep with 0 Hz wakeups on nohz_full CPU (got {sw2 - sw1} switches in 0.4s)!",
                    )
                    p.send_signal(signal.SIGUSR2)
                    time.sleep(0.03)
                    p.send_signal(signal.SIGTERM)
                    self.assertEqual(p.wait(timeout=3), 0)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait(timeout=2)
                    if p.stdout is not None:
                        p.stdout.close()
                    if p.stderr is not None:
                        p.stderr.close()

    def test_cppc_boost_unlock_contracts_and_cap1_priority(self) -> None:
        """Verify MSR_AMD_CPPC_REQ.Max_Perf=0xFF boost unlock, CAP1 priority over REQ, soft-clamp guard,
        and TUI/Web telemetry reporting."""
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu_uapi.h"), encoding="utf-8") as uf:
            uapi_h = uf.read()
        self.assertIn("UV_IOC_SET_CPPC_BOOST", uapi_h)
        self.assertIn("struct uv_cppc_boost_req", uapi_h)

        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu.c"), encoding="utf-8") as kf:
            kmod_c = kf.read()
        # CAP1[31:24] MUST be checked before REQ[7:0] so Max_Perf=0xFF never corrupts CPPC preferred rankings!
        cap1_branch = kmod_c.index("max_cap1 > min_cap1 && min_cap1 > 0U")
        b3_branch = kmod_c.index("max_b3 > min_b3 && min_b3 > 0U && max_b3 < 0xFFU")
        self.assertLess(cap1_branch, b3_branch, "build_topology_locked must prefer CPPC_CAP1[31:24] over CPPC_REQ[7:0]!")
        self.assertIn("MSR_AMD_CPPC_ENABLE", kmod_c)
        self.assertIn("case UV_IOC_SET_CPPC_BOOST:", kmod_c)

        with open(os.path.join(usb_os_root, "tools", "uv-hwctl.c"), encoding="utf-8") as cf:
            hwctl_c = cf.read()
        self.assertIn("should_unlock_cppc_boost", hwctl_c)
        self.assertIn("is_cpu_soft_clamped", hwctl_c)
        self.assertIn("unlock_cppc_boost_for_cpu(fd, sv->cpus[i]", hwctl_c, "soft_clamp_end must re-assert Max_Perf=0xFF!")
        self.assertIn("cppcBoostUnlocked", hwctl_c)
        self.assertIn("cmd_boost_unlock", hwctl_c)

        # Verify TUI displays CPPC 0xFF indicator cleanly when unlocked
        with tempfile.TemporaryDirectory(prefix="uv-test-cppc-tui-") as td:
            sim = SimHardwareBackend(true_limits=[-30] * 4, hard_crash_core=-1)
            info = sim.info()
            info["platform"]["cppcBoostUnlocked"] = True
            frame = render_dashboard_frame(td, info, {"tctlC": 55.0, "smcaEvents": 0}, None, 8484)
            self.assertIn("CPPC: 0xFF", frame)

    def test_phase2_zen5_komari_mprime_affinity_worker_hints_and_smca_attribution(self) -> None:
        """Verify Zen 5 Komari AVX-512 in Phase 2, VT3-first config, mprime local.txt + EnableSetAffinity +
        [Worker #k] parsing, SMCA overflow diffing/clearing, and core-private vs L3 vs uncore attribution."""
        self.assertEqual(get_cpu_family("processor\t: 0\ncpu family\t: 26\n"), 26)
        self.assertEqual(get_cpu_family("processor\t: 0\ncpu family\t: 25\n"), 25)

        # 1. VT3 must be FIRST in Komari & Kizuna configs so even 6s Express/Phase 2 probes run VT3!
        cfg_short = build_ycruncher_stress_cfg("ycruncher_komari", [8, 24], 6.0)
        self.assertIn('"VT3"', cfg_short)
        self.assertNotIn('"BKT"', cfg_short)
        cfg_long = build_ycruncher_stress_cfg("ycruncher_kizuna", [8, 24], 40.0)
        self.assertLess(cfg_long.index('"VT3"'), cfg_long.index('"BKT"'))

        # 2. Phase 2 selects ycruncher_komari on Zen 5 and ycruncher_kizuna on Zen 4
        seen_p2_zen5: list[str] = []
        seen_p2_zen4: list[str] = []
        for arch, log_list in (("Zen5", seen_p2_zen5), ("Zen4", seen_p2_zen4)):
            with tempfile.TemporaryDirectory(prefix=f"uv-test-p2-{arch}-") as td:
                class P2TrackSim(SimHardwareBackend):
                    def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                        if core_index >= 0 and "ycruncher" in workload:
                            log_list.append(workload)
                        return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

                sim = P2TrackSim(true_limits=[-20, -20], arch_gen=arch, hard_crash_core=-1)
                orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
                st = orch._init_fresh_state(sim.info())
                st["baseline"] = {"ramGatePassed": True}
                st["currentPhase"] = "Phase2_BinarySearch"
                orch.state = st
                orch._phase2_binary_search()
        self.assertTrue(seen_p2_zen5 and all(w == "ycruncher_komari" for w in seen_p2_zen5), f"Zen 5 Phase 2 must use Komari: {seen_p2_zen5}")
        self.assertTrue(seen_p2_zen4 and all(w == "ycruncher_kizuna" for w in seen_p2_zen4), f"Zen 4 Phase 2 must use Kizuna: {seen_p2_zen4}")

        # 3. HardwareBackend Zen 5 selects 24-ZN5 ~ Komari for both komari & kizuna; Zen 4 selects 22-ZN4 ~ Kizuna
        with tempfile.TemporaryDirectory(prefix="uv-test-kmr-sel-") as td:
            bdir = os.path.join(td, "y-cruncher v0.8.7-static", "Binaries")
            os.makedirs(bdir, exist_ok=True)
            for name in ("24-ZN5 ~ Komari", "22-ZN4 ~ Kizuna", "19-ZN2 ~ Kagari"):
                p = os.path.join(bdir, name)
                with open(p, "w", encoding="utf-8") as f:
                    f.write("#!/bin/sh\nexit 0\n")
                os.chmod(p, 0o755)
            found = find_stress_binaries(extra_dirs=[td])
            picked: list[str] = []

            class ArchStubBackend(HardwareBackend):
                def __init__(self, arch_gen: str | None, flags: set[str]):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.allow_external_stressers = True
                    self.cpu_flags = flags
                    self.arch_gen = arch_gen
                    self._cores_topology = {}
                    self._os_cpu_to_core = {}
                    self._threads_per_core = 2
                    self.stress_bins = found

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0, "events": []}

                def _run_linux_ycruncher(self, binary, *args, **kwargs):
                    picked.append(os.path.basename(binary))
                    return {"passed": True, "workload": "yc", "engine": "y-cruncher", "reason": "OK", "smcaNewErrors": 0}

            ArchStubBackend("Zen5", {"avx2", "avx512f"}).run_workload("ycruncher_komari", [8, 24], 8, 1.0)
            self.assertEqual(picked[-1], "24-ZN5 ~ Komari")
            ArchStubBackend("Zen5", {"avx2", "avx512f"}).run_workload("ycruncher_kizuna", [8, 24], 8, 1.0)
            self.assertEqual(picked[-1], "24-ZN5 ~ Komari")
            ArchStubBackend("Zen4", {"avx2", "avx512f"}).run_workload("ycruncher_kizuna", [8, 24], 8, 1.0)
            self.assertEqual(picked[-1], "22-ZN4 ~ Kizuna")
            ArchStubBackend("Zen5", {"avx2"}).run_workload("ycruncher_komari", [8, 24], 8, 1.0)
            self.assertEqual(picked[-1], "19-ZN2 ~ Kagari")

        # 4. mprime local.txt / prime.txt config (EnableSetAffinity=0 single-core, 1 all-core) + [Worker #k] parsing
        mp_stdout_all = (
            "[Main thread Dec 28 03:00] Starting workers.\n"
            "[Worker #9 Dec 28 03:00] Setting affinity to run worker on CPU core #9\n"
            "[Worker #9 Dec 28 03:01] FATAL ERROR: Rounding was 0.5, expected less than 0.4\n"
            "[Worker #9 Dec 28 03:01] Hardware failure detected, consult stress.txt file.\n"
        )
        self.assertEqual(
            parse_mprime_failing_core_hint(mp_stdout_all, "", physical_cores=16, is_all_core=True),
            8,
            "Worker #9 mapped to CPU core #9 must attribute to logicalCore 8!",
        )
        # Subset run (EnableSetAffinity=0, 4 cores) must NOT guess a single worker index
        self.assertIsNone(
            parse_mprime_failing_core_hint(mp_stdout_all, "", physical_cores=16, is_all_core=False, target_cores=[8, 9, 10, 11])
        )
        # Single-core pinned run always attributes to that single core
        self.assertEqual(
            parse_mprime_failing_core_hint("FATAL ERROR: Rounding was 0.5\n", "", physical_cores=16, is_all_core=False, target_cores=[9]),
            9,
        )

        # End-to-end mock mprime verifying local.txt EnableSetAffinity + Worker #k hint extraction + SMCA clear!
        with tempfile.TemporaryDirectory(prefix="uv-test-mp-attr-") as td:
            mp = os.path.join(td, "mprime")
            cfg_dump = os.path.join(td, "cfg_dump.json")
            with open(mp, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import json, os, signal, sys, time\n"
                    "signal.signal(signal.SIGTERM, lambda s, fr: sys.exit(0))\n"
                    "wdir = [a[2:] for a in sys.argv[1:] if a.startswith('-W')][0]\n"
                    "data = {\n"
                    "    'local': open(os.path.join(wdir, 'local.txt')).read(),\n"
                    "    'prime': open(os.path.join(wdir, 'prime.txt')).read(),\n"
                    "}\n"
                    f"open({cfg_dump!r}, 'w').write(json.dumps(data))\n"
                    "print('[Worker #9 Dec 28 03:00] Setting affinity to run worker on CPU core #9', flush=True)\n"
                    "if 'EnableSetAffinity=1' in data['local']:\n"
                    "    print('[Worker #9 Dec 28 03:00] FATAL ERROR: Rounding was 0.5, expected less than 0.4', flush=True)\n"
                    "    open(os.path.join(wdir, 'results.txt'), 'w').write('FATAL ERROR: Rounding was 0.5\\n')\n"
                    "    sys.exit(1)\n"
                    "while True:\n"
                    "    time.sleep(0.05)\n"
                )
            os.chmod(mp, 0o755)

            topo16 = {
                str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "osThreads": [i, i + 16]}
                for i in range(16)
            }

            class MpStubBackend(HardwareBackend):
                def __init__(self):
                    self.hwctl_bin = "/bin/true"
                    self.soft_clamp_khz = 0
                    self.allow_external_stressers = True
                    self.cpu_flags = {"avx2", "avx512f"}
                    self.arch_gen = "Zen5"
                    self.stress_bins = {"mprime": mp}
                    self._cores_topology = {}
                    self._os_cpu_to_core = {}
                    self._threads_per_core = 2
                    self.set_topology_cache(topo16, arch_gen="Zen5", threads_per_core=2)

                def poll_smca(self, clear=False):
                    return {"ok": True, "eventCount": 0, "events": []}

                def telemetry(self):
                    return {"ok": True, "tctlC": 62.0}

            mb = MpStubBackend()
            # All-core mprime_blend: EnableSetAffinity=1 -> Worker #9 failure attributes to Core 8!
            r_all = mb.run_workload("mprime_blend", [], -1, 1.0, 90.0)
            self.assertFalse(r_all["passed"])
            self.assertEqual(r_all.get("failingCoreHint"), 8)
            self.assertEqual(r_all.get("attributionSource"), "mprime_worker")
            with open(cfg_dump, encoding="utf-8") as df:
                dumped_all = json.loads(df.read())
            self.assertIn("EnableSetAffinity=1", dumped_all["local"])
            self.assertIn("TortureCores=16", dumped_all["local"])
            self.assertNotIn("TortureThreads=", dumped_all["local"])
            self.assertNotIn("TortureThreads=", dumped_all["prime"])
            self.assertIn("AffinityVerbosityTorture=2", dumped_all["prime"])

            # Single-core mprime_sse_huge: EnableSetAffinity=0, NumCPUs=1, CpuSupportsFMA3=0!
            r_one = mb.run_workload("mprime_sse_huge", [0], 0, 0.5, 90.0)
            self.assertTrue(r_one["passed"], f"Single-core mock mprime should pass: {r_one}")
            with open(cfg_dump, encoding="utf-8") as df:
                dumped_one = json.loads(df.read())
            self.assertIn("EnableSetAffinity=0", dumped_one["local"])
            self.assertIn("MinTortureFFT=4096", dumped_one["local"])
            self.assertIn("CpuSupportsFMA3=0", dumped_one["local"])
            self.assertIn("NumCPUs=1", dumped_one["prime"])

        # 5. SMCA diffing (detects overflowing latched bank!), clearing, and core-private vs L3 vs uncore attribution
        ev_pre = [{"cpu": 24, "bank": 5, "bankName": "EX", "hwid": "0x0B0", "status": "0x9C00400000050135", "addr": "0x0", "synd": "0x1", "uncorrected": False, "deferred": False}]
        ev_overflow = [{"cpu": 24, "bank": 5, "bankName": "EX", "hwid": "0x0B0", "status": "0xDC00400000050135", "addr": "0x0", "synd": "0x2", "uncorrected": False, "deferred": False}]
        diffed = diff_smca_events(ev_pre, ev_overflow)
        self.assertEqual(len(diffed), 1, "Overflowing latched SMCA bank with changed status must be detected!")

        # SMT sibling CPU 24 -> Core 8 (CCD 1)
        attr_ex = attribute_smca_events(ev_overflow, topo16)
        self.assertEqual(attr_ex["failingCoreHint"], 8)
        self.assertEqual(attr_ex["attributedCcd"], 1)

        # L3 bank on CPU 24 -> attributedCcd=1, failingCoreHint=None (never blames single core for shared L3!)
        ev_l3 = [{"cpu": 24, "bank": 7, "bankName": "L3", "hwid": "0x0B0", "status": "0x9C00400000070108", "uncorrected": False}]
        attr_l3 = attribute_smca_events(ev_l3, topo16)
        self.assertIsNone(attr_l3["failingCoreHint"])
        self.assertEqual(attr_l3["attributedCcd"], 1)

        # Uncore UMC/CS/PIE/SMU bank on CPU 0 -> NEVER falsely blames Core 0!
        ev_umc = [{"cpu": 0, "bank": 16, "bankName": "UMC", "hwid": "0x096", "status": "0x9C00400000000813", "uncorrected": False}]
        attr_umc = attribute_smca_events(ev_umc, topo16)
        self.assertIsNone(attr_umc["failingCoreHint"])
        self.assertEqual(attr_umc["attributedCores"], [])
        self.assertIsNone(attr_umc["attributedCcd"])

        # Verify HardwareBackend._collect_new_smca clears SMCA banks after capturing new events
        clear_calls: list[bool] = []
        smca_state = {"ev": list(ev_overflow)}

        class SmcaClearBackend(HardwareBackend):
            def __init__(self):
                self.hwctl_bin = "/bin/true"
                self.soft_clamp_khz = 0
                self._cores_topology = {}
                self._os_cpu_to_core = {}
                self._threads_per_core = 2
                self.set_topology_cache(topo16)

            def poll_smca(self, clear=False):
                clear_calls.append(bool(clear))
                out = {"ok": True, "eventCount": len(smca_state["ev"]), "events": list(smca_state["ev"])}
                if clear:
                    smca_state["ev"].clear()
                return out

        sb = SmcaClearBackend()
        n_new, s_attr = sb._collect_new_smca(1, ev_pre)
        self.assertEqual(n_new, 1)
        self.assertEqual(s_attr["failingCoreHint"], 8)
        self.assertIn(True, clear_calls, "poll_smca(clear=True) must clear latched SMCA banks after capture!")
        self.assertEqual(smca_state["ev"], [])

    def test_phase5_and_phase6_ccd_subset_rotation_and_bisect_preserves_strong_cores(self) -> None:
        """Exact 16C Dual-CCD 9950X3D regression: unattributed all-core failures MUST bisect
        CCD0(0..7) vs CCD1(8..15) -> 4 -> 2 -> 1 culprit core so ONLY weak Core 8 & Core 9 back off
        while strong Cores 0..7 and 10..15 preserve their full -34..-38 depth!"""
        # 1. Unattributed soft errors in Phase 5 & Phase 6 on 16-core Dual-CCD (Core 8=-20, Core 9=-24, rest=-38/-36)
        with tempfile.TemporaryDirectory(prefix="uv-test-16c-bisect-") as td:
            limits_9950 = [-38] * 8 + [-20, -24] + [-36] * 6
            sim = SimHardwareBackend(
                true_limits=limits_9950,
                combined_penalty=[0] * 16,
                dual_ccd=True,
                hard_crash_core=-1,
                unattributed_combined=True,
                cs_med_limit=0,
                cs_high_limit=0,
                cs_max_limit=0,
            )
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch._init_fresh_state(sim.info())
            st["baseline"] = {"ramGatePassed": True}
            st["currentPhase"] = "Phase5_CombinedValidation"
            st["safetyBufferCo"] = 2
            for cid in st["cores"]:
                st["cores"][cid]["phase2Done"] = True
                st["cores"][cid]["phase3Done"] = True
                st["cores"][cid]["phase4Done"] = True
                st["cores"][cid]["deepIsolatedLimit"] = -36
            orch.state = st
            orch.save_state()

            final_st = orch.run(fresh=False)
            self.assertEqual(final_st["status"], "COMPLETED", f"16C bisect run failed: {final_st.get('abortReason')}")
            cores_fin = final_st["cores"]
            # Weak CCD1 cores 8 & 9 backed off precisely to their safe limits
            self.assertEqual(cores_fin["8"]["combinedLimit"], -20)
            self.assertEqual(cores_fin["8"]["finalRecommendedCo"], -18)
            self.assertEqual(cores_fin["9"]["combinedLimit"], -24)
            self.assertEqual(cores_fin["9"]["finalRecommendedCo"], -22)
            # ALL 14 strong cores (CCD0 0..7 + CCD1 10..15) MUST keep full -36 combined / -34 final!
            for strong_c in list(range(0, 8)) + list(range(10, 16)):
                self.assertEqual(
                    cores_fin[str(strong_c)]["combinedLimit"],
                    -36,
                    f"Strong Core {strong_c} was wrongly dragged off -36 by weak Core 8/9!",
                )
                self.assertEqual(cores_fin[str(strong_c)]["finalRecommendedCo"], -34)

        # 2. Unattributed Phase 5 HARD CRASH -> reboot -> pendingBisect -> CCD1 hard crash -> 4 -> 2 -> Core 8 ONLY!
        with tempfile.TemporaryDirectory(prefix="uv-test-16c-hc-bisect-") as td:
            class Core8HardCrashBisectSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    # Core 8 hard-crashes whenever it is stressed at CO <= -36 (all-core OR CCD1 subset!),
                    # and soft-fails at -36 on small <=4-core subsets so bisect finishes cleanly.
                    c8_in_scope = (
                        core_index == 8
                        or (core_index < 0 and (not os_cpus or 16 in os_cpus or 17 in os_cpus))
                    )
                    if c8_in_scope and self.current_co.get(8, 0) <= -36:
                        if core_index < 0 and (not os_cpus or len(os_cpus) >= 16):
                            raise SystemError(f"SIM_HC_CORE8 wl={workload} ncpus={len(os_cpus)}")
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 72.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_hc = Core8HardCrashBisectSim(
                true_limits=[-38] * 8 + [-34] + [-38] * 7,
                combined_penalty=[0] * 16,
                dual_ccd=True,
                hard_crash_core=-1,
                unattributed_combined=True,
            )
            o_hc = UndervoltyOrchestrator(data_root=td, backend=sim_hc, profile_name="SelfTest", use_watchdog=False)
            st_hc = o_hc._init_fresh_state(sim_hc.info())
            st_hc["baseline"] = {"ramGatePassed": True}
            st_hc["currentPhase"] = "Phase5_CombinedValidation"
            st_hc["safetyBufferCo"] = 2
            st_hc["curveShaper"]["done"] = True
            for cid in st_hc["cores"]:
                st_hc["cores"][cid]["phase2Done"] = True
                st_hc["cores"][cid]["phase3Done"] = True
                st_hc["cores"][cid]["phase4Done"] = True
                st_hc["cores"][cid]["deepIsolatedLimit"] = -36
            o_hc.state = st_hc
            o_hc.save_state()

            # Boot 1: all-core combined hard-crashes because Core 8 is at -36
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim_hc, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            # Boot 2: arms pendingBisect -> CCD1 [8..15] hard-crashes -> narrows to [8..15] without touching CCD0!
            with self.assertRaises(SystemError):
                UndervoltyOrchestrator(data_root=td, backend=sim_hc, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            # Boot 3: narrows [8..15] -> [8..11] -> [8,9] -> [8] -> backs off ONLY Core 8 (-36 -> -34) -> COMPLETES!
            fin_hc = UndervoltyOrchestrator(data_root=td, backend=sim_hc, profile_name="SelfTest", use_watchdog=False).run(fresh=False)
            self.assertEqual(fin_hc["status"], "COMPLETED", f"Post-hard-crash bisect failed: {fin_hc.get('abortReason')}")
            self.assertEqual(fin_hc["cores"]["8"]["combinedLimit"], -34)
            for other_c in [i for i in range(16) if i != 8]:
                self.assertEqual(
                    fin_hc["cores"][str(other_c)]["combinedLimit"],
                    -36,
                    f"Innocent Core {other_c} was penalized during Core 8 hard-crash bisect!",
                )

        # 3. Boot-time SMCA event on SMT sibling CPU 17 (= Core 8 in SimHardwareBackend) blames ONLY Core 8!
        with tempfile.TemporaryDirectory(prefix="uv-test-boot-smca-") as td:
            class BootSmcaSim(SimHardwareBackend):
                def __init__(self):
                    super().__init__(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
                    self.boot_ev = [{"cpu": 17, "bank": 5, "bankName": "EX", "hwid": "0x0B0", "status": "0xBC00400000050135", "uncorrected": True}]

                def poll_smca(self, clear=False):
                    ev = list(self.boot_ev)
                    if clear:
                        self.boot_ev.clear()
                    return {"ok": True, "banksScanned": 384, "eventCount": len(ev), "uncorrectedCount": len(ev), "correctedCount": 0, "events": ev}

            sim_bs = BootSmcaSim()
            o_bs = UndervoltyOrchestrator(data_root=td, backend=sim_bs, profile_name="SelfTest", use_watchdog=False)
            st_bs = o_bs._init_fresh_state(sim_bs.info())
            st_bs["baseline"] = {"ramGatePassed": True}
            st_bs["currentPhase"] = "Phase6_LongSoak"
            st_bs["safetyBufferCo"] = 2
            st_bs["curveShaper"]["done"] = True
            for cid in st_bs["cores"]:
                st_bs["cores"][cid]["combinedLimit"] = -34
                st_bs["cores"][cid]["discoveredFinalCo"] = -32
                st_bs["cores"][cid]["finalRecommendedCo"] = -32
            o_bs.state = st_bs
            o_bs.save_state()
            o_bs.write_precommit("Phase6_LongSoak", None, -32, "soak_block", {"coMap": {i: -32 for i in range(16)}})
            o_bs._recover_from_precommit_crash()
            self.assertEqual(o_bs.state["cores"]["8"]["finalRecommendedCo"], -31)
            for other_c in [i for i in range(16) if i != 8]:
                self.assertEqual(o_bs.state["cores"][str(other_c)]["finalRecommendedCo"], -32)

        # 4. Phase 6 single-core mwaitx_pulse failure (even without failingCoreHint) blames ONLY pulse_core!
        with tempfile.TemporaryDirectory(prefix="uv-test-p6-pulse-attr-") as td:
            pulse_failed_once = {"done": False}

            class PulseCore0FailSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "mwaitx_pulse" and core_index == 0 and not pulse_failed_once["done"]:
                        pulse_failed_once["done"] = True
                        # Deliberately omit failingCoreHint to verify Phase 6 attributes r2 to pulse_core!
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 62.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_p = PulseCore0FailSim(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            o_p = UndervoltyOrchestrator(data_root=td, backend=sim_p, profile_name="SelfTest", use_watchdog=False)
            st_p = o_p._init_fresh_state(sim_p.info())
            st_p["baseline"] = {"ramGatePassed": True}
            st_p["currentPhase"] = "Phase6_LongSoak"
            st_p["safetyBufferCo"] = 2
            st_p["curveShaper"]["done"] = True
            for cid in st_p["cores"]:
                st_p["cores"][cid]["combinedLimit"] = -34
            o_p.state = st_p
            o_p.save_state()
            fin_p = o_p.run(fresh=False)
            self.assertEqual(fin_p["status"], "COMPLETED")
            self.assertEqual(fin_p["cores"]["0"]["finalRecommendedCo"], -31)
            for other_c in range(1, 16):
                self.assertEqual(fin_p["cores"][str(other_c)]["finalRecommendedCo"], -32)

        # 5. Shared-CCD failure (CCD1 fails as an 8-core group, neither 4-core half fails alone) -> backs off ONLY CCD1!
        with tempfile.TemporaryDirectory(prefix="uv-test-ccd1-group-") as td:
            class Ccd1GroupDroopSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if core_index < 0:
                        ccd1_threads = set(range(16, 32))
                        all_ccd1_loaded = (not os_cpus) or ccd1_threads.issubset(set(os_cpus))
                        if all_ccd1_loaded and min(self.current_co[c] for c in range(8, 16)) <= -36:
                            return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 74.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_g = Ccd1GroupDroopSim(true_limits=[-38] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1, unattributed_combined=True)
            o_g = UndervoltyOrchestrator(data_root=td, backend=sim_g, profile_name="SelfTest", use_watchdog=False)
            st_g = o_g._init_fresh_state(sim_g.info())
            st_g["baseline"] = {"ramGatePassed": True}
            st_g["currentPhase"] = "Phase5_CombinedValidation"
            st_g["safetyBufferCo"] = 2
            st_g["curveShaper"]["done"] = True
            for cid in st_g["cores"]:
                st_g["cores"][cid]["phase2Done"] = True
                st_g["cores"][cid]["phase3Done"] = True
                st_g["cores"][cid]["phase4Done"] = True
                st_g["cores"][cid]["deepIsolatedLimit"] = -36
            o_g.state = st_g
            o_g.save_state()
            fin_g = o_g.run(fresh=False)
            self.assertEqual(fin_g["status"], "COMPLETED")
            for ccd0_c in range(0, 8):
                self.assertEqual(fin_g["cores"][str(ccd0_c)]["combinedLimit"], -36, f"Innocent CCD0 Core {ccd0_c} was backed off!")
            for ccd1_c in range(8, 16):
                self.assertEqual(fin_g["cores"][str(ccd1_c)]["combinedLimit"], -34)

    def test_bisect_workload_preservation_co_max_boundaries_cs_folding_pause_and_native_subset(self) -> None:
        """Regression suite for Bugs 1-8 found in deep review:
        - mprime stdout MPRIME_ERROR_RE & multi-worker attributedCores
        - native uv-hwctl bench --cpus subset pinning & cliff/bench failingCoreHint forwarding
        - Phase 5 mprime_blend-only & Phase 6 kagari-only hard crash preserving bisectWorkload
        - compute_curve_shaper_caps honoring resolvedByBisectCore & subsetCores
        - Phase 5 testing co_max (+5) after backoff from +3 & immediate abort when a single core fails at co_max
        - Pause mid-bisect preserving narrowed candidates & resume refreshing hardware.platform.cppcBoostUnlocked
        - CPPC 0xFF 15 MHz slack, Min_Perf <= Max_Perf kernel clamp, and cpu_family>=26 Zen 5 fallback
        """
        # 1. mprime stdout error detection (1 errors / Possible hardware failure) & multi-worker attributedCores
        self.assertIsNotNone(MPRIME_ERROR_RE.search("[Worker #9] Possible hardware failure"))
        self.assertIsNotNone(MPRIME_ERROR_RE.search("[Worker #9] Torture Test completed 0 tests - 1 errors, 0 warnings."))
        out_2w = (
            "[Worker #9 Dec 27 23:05] Setting affinity to run worker on CPU core #9\n"
            "[Worker #10 Dec 27 23:05] Setting affinity to run worker on CPU core #10\n"
            "[Worker #9 Dec 27 23:05] FATAL ERROR: Rounding was 0.5\n"
            "[Worker #10 Dec 27 23:05] FATAL ERROR: Rounding was 0.5\n"
        )
        self.assertEqual(parse_mprime_failing_cores(out_2w, "", 16, True, []), [8, 9])
        self.assertIsNone(parse_mprime_failing_core_hint(out_2w, "", 16, True, []))

        # 2. HardwareBackend native fallback passes os_cpus (--cpus) on subset probes, forwards cliff/bench
        # failingCoreHint/attributedCores, and falls back to cpu_family >= 26 for Zen 5 Komari selection!
        hb = HardwareBackend(hwctl_bin="/bin/true")
        hb.allow_external_stressers = False
        hb.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
        captured_bench_args: List[Dict[str, Any]] = []

        def fake_bench(core=None, all_cores=False, duration_sec=2.0, threads_per_core=1, watchdog=None, os_cpus=None):
            captured_bench_args.append({"core": core, "all_cores": all_cores, "os_cpus": list(os_cpus or [])})
            return {"ok": False, "passed": False, "failingCoreHint": 8, "attributedCores": [8], "peakTempC": 70.0}

        hb.bench = fake_bench  # type: ignore[method-assign]
        res_sub = hb.run_workload("bisect_ycruncher_komari", [16, 17, 18, 19], -1, 1.0, 95.0)
        self.assertFalse(res_sub["passed"])
        self.assertEqual(res_sub.get("failingCoreHint"), 8)
        self.assertEqual(res_sub.get("attributedCores"), [8])
        self.assertEqual(captured_bench_args[-1]["all_cores"], False)
        self.assertEqual(captured_bench_args[-1]["os_cpus"], [16, 17, 18, 19])

        # cpu_family=26 (Zen 5) selects Komari even when arch_gen was never cached via info()
        hb_z5 = HardwareBackend(hwctl_bin="/bin/true")
        hb_z5.cpu_family = 26
        hb_z5.arch_gen = None
        hb_z5.cpu_flags = {"avx2", "avx512f"}
        hb_z5.stress_bins = {
            "ycruncher": "/fake/y-cruncher",
            "ycruncher_komari": "/fake/24-ZN5 ~ Komari",
            "ycruncher_kizuna": "/fake/22-ZN4 ~ Kizuna",
            "ycruncher_kagari": "/fake/19-ZN2 ~ Kagari",
            "mprime": None,
        }
        hb_z5.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
        chosen_bins: List[str] = []
        hb_z5._run_linux_ycruncher = lambda b, *a, **kw: (chosen_bins.append(b) or {"passed": True, "reason": "OK"})  # type: ignore[method-assign]
        hb_z5.run_workload("ycruncher_kizuna", [8, 24], 8, 5.0, 95.0)
        self.assertEqual(chosen_bins, ["/fake/24-ZN5 ~ Komari"])

        # 3. Phase 5 mprime_blend-only hard crash preserves bisectWorkload=mprime_blend -> isolates ONLY Core 8!
        with tempfile.TemporaryDirectory(prefix="uv-test-p5-mprime-hc-") as td:
            class MprimeOnlyHardCrashSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if "mprime" in workload and self.current_co.get(8, 0) <= -30:
                        if core_index < 0 and (not os_cpus):
                            raise SystemError("SIM_MPRIME_ONLY_HARD_CRASH")
                        if core_index == 8 or (os_cpus and (16 in os_cpus or 17 in os_cpus)):
                            return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 70.0}
                    return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 65.0}

            sim_mp = MprimeOnlyHardCrashSim(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1, unattributed_combined=True)
            o_mp = UndervoltyOrchestrator(data_root=td, backend=sim_mp, profile_name="SelfTest", use_watchdog=False)
            st_mp = o_mp._init_fresh_state(sim_mp.info())
            st_mp["baseline"] = {"ramGatePassed": True}
            st_mp["currentPhase"] = "Phase5_CombinedValidation"
            st_mp["curveShaper"]["done"] = True
            for cid in st_mp["cores"]:
                st_mp["cores"][cid]["phase2Done"] = st_mp["cores"][cid]["phase3Done"] = st_mp["cores"][cid]["phase4Done"] = True
                st_mp["cores"][cid]["deepIsolatedLimit"] = -36
            o_mp.state = st_mp
            o_mp.save_state()
            with self.assertRaises(SystemError):
                o_mp.run(fresh=False)
            fin_mp = None
            for _ in range(5):
                o_res = UndervoltyOrchestrator(data_root=td, backend=sim_mp, profile_name="SelfTest", use_watchdog=False)
                try:
                    fin_mp = o_res.run(fresh=False)
                    break
                except SystemError:
                    pass
            self.assertIsNotNone(fin_mp)
            self.assertEqual(fin_mp["status"], "COMPLETED")
            self.assertEqual(fin_mp["cores"]["8"]["combinedLimit"], -28)
            for innocent in [i for i in range(16) if i != 8]:
                self.assertEqual(fin_mp["cores"][str(innocent)]["combinedLimit"], -36, f"Innocent Core {innocent} penalized on mprime-only hard crash!")
            # Verify the pre-bisect HARD_CRASH was annotated with resolvedByBisectCore=8
            hc_ev = [e for e in fin_mp["crashHistory"] if e.get("type") == "HARD_CRASH" and e.get("core") is None]
            self.assertTrue(hc_ev and all(e.get("resolvedByBisectCore") == 8 for e in hc_ev))

        # 4. compute_curve_shaper_caps honors resolvedByBisectCore & subsetCores without poisoning unrelated CCD0!
        cores_cs = {str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "cppcPerfRank": 236 if i in (8, 9) else 180, "failedOffsets": [-28] if i == 8 else []} for i in range(16)}
        co_map_cs = {i: (-20 if i == 8 else -30) for i in range(16)}
        caps_res = compute_curve_shaper_caps(
            cores=cores_cs,
            co_map=co_map_cs,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "type": "HARD_CRASH", "core": None, "offset": -30, "workload": "combined_all_core", "resolvedByBisectCore": 8}],
        )
        self.assertEqual(caps_res["headroomCapHigh"], -6)

        co_map_sub = {i: (-30 if i < 8 else -20) for i in range(16)}
        cores_sub = {str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "cppcPerfRank": 200, "failedOffsets": []} for i in range(16)}
        caps_sub = compute_curve_shaper_caps(
            cores=cores_sub,
            co_map=co_map_sub,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "type": "SOFT_ERROR", "core": None, "offset": -26, "workload": "subset_ycruncher_kizuna", "subsetCores": list(range(8, 16))}],
        )
        self.assertEqual(caps_sub["phase5UnattributedCap"], -5)

        # 5. Phase 5 MUST test co_max (+5) after backing off from +3 -> +5, AND abort immediately if a single core fails at +5!
        with tempfile.TemporaryDirectory(prefix="uv-test-p5-comax-") as td:
            sim_cm = SimHardwareBackend(true_limits=[5] * 4, combined_penalty=[0] * 4, dual_ccd=False, hard_crash_core=-1)
            o_cm = UndervoltyOrchestrator(data_root=td, backend=sim_cm, profile_name="SelfTest", use_watchdog=False)
            st_cm = o_cm._init_fresh_state(sim_cm.info())
            st_cm["baseline"] = {"ramGatePassed": True}
            st_cm["currentPhase"] = "Phase5_CombinedValidation"
            st_cm["curveShaper"]["done"] = True
            for cid in st_cm["cores"]:
                st_cm["cores"][cid]["phase2Done"] = st_cm["cores"][cid]["phase3Done"] = st_cm["cores"][cid]["phase4Done"] = True
                st_cm["cores"][cid]["deepIsolatedLimit"] = 3
            o_cm.state = st_cm
            o_cm.save_state()
            fin_cm = o_cm.run(fresh=False)
            self.assertEqual(fin_cm["status"], "COMPLETED")
            self.assertEqual(fin_cm["cores"]["0"]["combinedLimit"], 5)

        with tempfile.TemporaryDirectory(prefix="uv-test-p5-single-ceiling-") as td:
            calls_c0 = {"n": 0}

            class CountedDeadC0Sim(SimHardwareBackend):
                def run_workload(self, *a, **kw):
                    calls_c0["n"] += 1
                    return super().run_workload(*a, **kw)

            sim_d0 = CountedDeadC0Sim(true_limits=[10, -30, -30, -30], combined_penalty=[0] * 4, dual_ccd=False, hard_crash_core=-1)
            o_d0 = UndervoltyOrchestrator(data_root=td, backend=sim_d0, profile_name="SelfTest", use_watchdog=False)
            st_d0 = o_d0._init_fresh_state(sim_d0.info())
            st_d0["baseline"] = {"ramGatePassed": True}
            st_d0["currentPhase"] = "Phase5_CombinedValidation"
            st_d0["curveShaper"]["done"] = True
            for i, lim in enumerate([5, -30, -30, -30]):
                st_d0["cores"][str(i)]["phase2Done"] = st_d0["cores"][str(i)]["phase3Done"] = st_d0["cores"][str(i)]["phase4Done"] = True
                st_d0["cores"][str(i)]["deepIsolatedLimit"] = lim
            o_d0.state = st_d0
            o_d0.save_state()
            fin_d0 = o_d0.run(fresh=False)
            self.assertEqual(fin_d0["status"], "ABORTED_BASELINE_UNSTABLE")
            self.assertEqual(calls_c0["n"], 1, f"Phase 5 wasted {calls_c0['n']} calls retrying Core 0 at co_max!")

        # 6. Pause mid-bisect persists narrowed pendingBisect candidates AND resume refreshes hardware.platform!
        with tempfile.TemporaryDirectory(prefix="uv-test-pause-bisect-") as td:
            paused_once = {"done": False}

            class PauseMidBisectSim(SimHardwareBackend):
                def info(self):
                    inf = super().info()
                    inf["platform"]["cppcBoostUnlocked"] = True
                    return inf

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    res = super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope)
                    # After CCD1 [8..15] fails once, inject user Pause before the 4-core split!
                    if workload.startswith("bisect_") and os_cpus and len(os_cpus) == 16 and (not res["passed"]) and not paused_once["done"]:
                        paused_once["done"] = True
                        write_control_command(td, "pause")
                    return res

            sim_pb = PauseMidBisectSim(
                true_limits=[-36] * 16,
                combined_penalty=[0 if i != 8 else 6 for i in range(16)],
                dual_ccd=True,
                hard_crash_core=-1,
                unattributed_combined=True,
            )
            o_pb = UndervoltyOrchestrator(data_root=td, backend=sim_pb, profile_name="SelfTest", use_watchdog=False)
            st_pb = o_pb._init_fresh_state(sim_pb.info())
            st_pb["hardware"]["platform"]["cppcBoostUnlocked"] = False  # stale pre-reboot value
            st_pb["baseline"] = {"ramGatePassed": True}
            st_pb["currentPhase"] = "Phase5_CombinedValidation"
            st_pb["curveShaper"]["done"] = True
            for cid in st_pb["cores"]:
                st_pb["cores"][cid]["phase2Done"] = st_pb["cores"][cid]["phase3Done"] = st_pb["cores"][cid]["phase4Done"] = True
                st_pb["cores"][cid]["deepIsolatedLimit"] = -36
            st_pb["pendingBisect"] = {
                "phase": "Phase5_CombinedValidation",
                "candidates": list(range(16)),
                "coMap": {str(i): -36 for i in range(16)},
                "csSpec": "",
                "workload": "combined_all_core",
                "narrowedFromCrash": False,
                "fromHardCrash": True,
            }
            o_pb.state = st_pb
            o_pb.save_state()

            st_paused = o_pb.run(fresh=False)
            self.assertEqual(st_paused["status"], "PAUSED")
            self.assertTrue(st_paused["hardware"]["platform"].get("cppcBoostUnlocked"))
            self.assertEqual(st_paused.get("pendingBisect", {}).get("candidates"), list(range(8, 16)))

            # Resume finishes bisect cleanly from [8..15] -> Core 8 ONLY!
            o_pb2 = UndervoltyOrchestrator(data_root=td, backend=sim_pb, profile_name="SelfTest", use_watchdog=False)
            fin_pb = o_pb2.run(fresh=False)
            self.assertEqual(fin_pb["status"], "COMPLETED")
            self.assertEqual(fin_pb["cores"]["8"]["combinedLimit"], -30)
            for innocent in [i for i in range(16) if i != 8]:
                self.assertEqual(fin_pb["cores"][str(innocent)]["combinedLimit"], -36)

        # 7. Static bare-metal C contracts: 15 MHz slack, Min_Perf <= Max_Perf clamp, --cpus bench, pulse/mwaitx unlock
        smu_c = open(os.path.join(os.path.dirname(__file__), "..", "kmod", "undervolty_smu.c"), "r", encoding="utf-8").read()
        hwctl_c = open(os.path.join(os.path.dirname(__file__), "..", "tools", "uv-hwctl.c"), "r", encoding="utf-8").read()
        self.assertIn("min_perf > (u64)(w->target_max_perf & 0xFFU)", smu_c)
        self.assertIn("pstate_max_khz + 15000L", hwctl_c)
        self.assertIn("unlock_cppc_boost_for_core", hwctl_c)
        self.assertIn("\"--cpus\"", hwctl_c)
        self.assertIn("failingCoreHint", hwctl_c)

    def test_round2_linux7_nohz_mce_zero_ipi_hwmon_vcache_vt3_mprime_soak_stretch_and_persistence(self) -> None:
        """Round 2 bare-metal Linux 7.0 regression suite:
        1. C/UAPI contracts: UV_SMCA_FLAG_BUFFERED_ONLY, mce_register_decode_chain (MCE_PRIO_EARLY, NOTIFY_OK),
           SMCA_LS_V2 (0x0010 -> LS) & PIE (0x02E/0x0001), local target_cpu scan in MWAITX_SWEEP,
           amd_x3d_mode before amd_3d_vcache_mode, cpufreq boost=1, mid-FID-step & cmd_bench stretch retries.
        2. dmesg early-boot mcheck_cpu_init MCE parsing + preferring SMCA/dmesg core over heuristic marker.core
           when multiple COs are active (Phase 5/6) while preserving isolated single-core markers.
        3. Direct k10temp/zenpower hwmon thermal polling in _run_external_pinned (zero telemetry() fork/exec).
        4. baseline_ycruncher_vt3 AVX-512 Komari/Kizuna selection + mprime v30.19 hex cpuset attribution +
           live results.txt early abort (~1s instead of 30m stall).
        5. Phase 6 soak SMU write caching (1x set_co_map/set_cs across clean blocks) & profile block scaling.
        6. Phase 3 monotonic knee (confirm transient ppm dip, freeze after confirmed stretch).
        7. Curve Shaper Band 0 medFreqFinal preservation on Band 1/2 hard crash, PRECOMMIT_SLOT_BYTES=2048,
           and upload_cloud dual-fsync (state.json + state.bak.json).
        """
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu_uapi.h"), encoding="utf-8") as uf:
            uapi_h = uf.read()
        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu.c"), encoding="utf-8") as kf:
            smu_c = kf.read()
        with open(os.path.join(usb_os_root, "tools", "uv-hwctl.c"), encoding="utf-8") as cf:
            hwctl_c = cf.read()

        # 1. C / UAPI bare-metal contracts
        self.assertIn("UV_SMCA_FLAG_BUFFERED_ONLY", uapi_h)
        self.assertIn("mce_register_decode_chain(&uv_mce_nb)", smu_c)
        self.assertIn("mce_unregister_decode_chain(&uv_mce_nb)", smu_c)
        self.assertIn(".priority      = MCE_PRIO_EARLY", smu_c)
        self.assertIn("spin_lock_irqsave(&ctx->mce_ring_lock", smu_c)
        self.assertIn("return NOTIFY_OK;", smu_c)
        self.assertNotIn("NOTIFY_STOP", smu_c)
        self.assertIn("case 0x0010: strscpy(out, \"LS\", 16); return;", smu_c)
        self.assertIn("case 0x0FF: strscpy(out, \"PSP\", 16); return;", smu_c)
        self.assertIn("if (mcatype == 0x0001)", smu_c)
        self.assertIn("ctx->mce_ring_seq++;", smu_c)
        self.assertIn("scan_smca_on_cpu(w->pre_scan)", smu_c)
        self.assertIn("scan_smca_on_cpu(w->post_scan)", smu_c)
        self.assertIn("req.smca_errors_during = max(new_ring, new_local);", smu_c)
        self.assertIn("if (w->sim || !pll_khz0 || !pll_khz1 || pll_khz0 == pll_khz1)", smu_c)

        # amd_x3d_mode must be searched BEFORE legacy amd_3d_vcache_mode; boost=1 enabled; buffered telemetry/pulse & stretch/bench retry
        self.assertLess(hwctl_c.index("amd_x3d_mode"), hwctl_c.index("amd_3d_vcache_mode"))
        self.assertIn("/sys/bus/platform/drivers/amd_3d_vcache/*/amd_x3d_mode", hwctl_c)
        self.assertIn("/sys/devices/system/cpu/cpufreq/boost", hwctl_c)
        self.assertIn("/sys/devices/system/cpu/cpu%ld/cpufreq/boost", hwctl_c)
        self.assertIn("smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;", hwctl_c)
        self.assertIn("if (mw.smca_errors_during > 0U)", hwctl_c)
        self.assertIn("--buffered-only", hwctl_c)
        self.assertIn("st_req.stretch_ppm < 996500U", hwctl_c)
        self.assertIn("req.stretch_ppm < 996500U", hwctl_c)

        # 2. IPID decoding & dmesg boot MCE parsing + overriding heuristic marker.core on multi-CO crash
        self.assertEqual(decode_smca_ipid(0x001000B000000000), (0x0B0, 0x0010, "LS"))
        self.assertEqual(decode_smca_ipid(0x0001002E00000000), (0x02E, 0x0001, "PIE"))
        self.assertEqual(decode_smca_ipid(0x0000002E00000000), (0x02E, 0x0000, "CS"))
        self.assertEqual(decode_smca_ipid(0x000100FF00000000), (0x0FF, 0x0001, "PSP"))

        topo16 = {
            str(i): {
                "logicalCore": i,
                "ccd": 0 if i < 8 else 1,
                "osThreads": [i, i + 16],
                "apicIds": [i * 2, i * 2 + 1],
            }
            for i in range(16)
        }
        sample_dmesg = (
            "[    0.180000] mce: [Hardware Error]: Machine check events logged\n"
            "[    0.180001] mce: [Hardware Error]: CPU 24: Machine Check: 0 Bank 0: bc00400000000135\n"
            "[    0.180002] mce: [Hardware Error]: TSC 0 ADDR 1ffff80001000 SYND 4d000000 IPID 1000b000000000\n"
            "[    0.180003] mce: [Hardware Error]: PROCESSOR 2:b40f40 TIME 1735340000 SOCKET 0 APIC 11 microcode b404023\n"
            "[    0.180004] mce: [Hardware Error]: CPU 0: Machine Check: 0 Bank 18: 9c00400000000813\n"
            "[    0.180005] mce: [Hardware Error]: TSC 0 IPID 1002e00000000\n"
        )
        parsed_mces = parse_dmesg_mce_events(sample_dmesg, topo16)
        self.assertEqual(len(parsed_mces), 2)
        self.assertEqual(parsed_mces[0]["bankName"], "LS")
        self.assertEqual(parsed_mces[0]["cpu"], 24)
        self.assertTrue(parsed_mces[0]["uncorrected"])
        self.assertEqual(parsed_mces[1]["bankName"], "PIE")
        attr_dm = attribute_smca_events(parsed_mces, topo16)
        self.assertEqual(attr_dm["failingCoreHint"], 8)
        self.assertEqual(attr_dm["attributedCcd"], 1)

        # APIC hex fallback when CPU number does not exist in osThreads (e.g. CPU 99 with APIC 0x11 = 17 -> Core 8)
        dmesg_apic_fb = (
            "[    0.180001] mce: [Hardware Error]: CPU 99: Machine Check: 0 Bank 5: bc00400000050135\n"
            "[    0.180002] mce: [Hardware Error]: TSC 0 IPID 500b000000000\n"
            "[    0.180003] mce: [Hardware Error]: PROCESSOR 2:b40f40 TIME 1735340000 SOCKET 0 APIC 11 microcode b404023\n"
        )
        fb_mces = parse_dmesg_mce_events(dmesg_apic_fb, topo16)
        self.assertEqual(len(fb_mces), 1)
        self.assertEqual(fb_mces[0]["cpu"], 24)
        self.assertEqual(attribute_smca_events(fb_mces, topo16)["failingCoreHint"], 8)

        # Multi-active-CO Phase 6 crash: heuristic marker.core=0 (soak_mwaitx_pulse), boot dmesg reports Core 8 -> blame Core 8 ONLY!
        with tempfile.TemporaryDirectory(prefix="uv-test-dmesg-override-") as td:
            class DmesgMceSim(SimHardwareBackend):
                def read_boot_dmesg(self) -> str:
                    # SimHardwareBackend uses osThreads=[i*2, i*2+1], so Core 8 is CPU 16/17!
                    return (
                        "[    0.190001] mce: [Hardware Error]: CPU 17: Machine Check: 0 Bank 0: bc00400000000135\n"
                        "[    0.190002] mce: [Hardware Error]: TSC 0 IPID 1000b000000000\n"
                    )

            sim_dm = DmesgMceSim(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            o_dm = UndervoltyOrchestrator(data_root=td, backend=sim_dm, profile_name="SelfTest", use_watchdog=False)
            st_dm = o_dm._init_fresh_state(sim_dm.info())
            st_dm["currentPhase"] = "Phase6_LongSoak"
            st_dm["safetyBufferCo"] = 2
            co_map_dm = {i: (-28 if i == 8 else -34) for i in range(16)}
            for cid in st_dm["cores"]:
                v = co_map_dm[int(cid)]
                st_dm["cores"][cid]["combinedLimit"] = v - 2
                st_dm["cores"][cid]["discoveredFinalCo"] = v
                st_dm["cores"][cid]["finalRecommendedCo"] = v
            o_dm.state = st_dm
            o_dm.save_state()
            o_dm.write_precommit("Phase6_LongSoak", 0, -34, "soak_mwaitx_pulse", {"coMap": co_map_dm})
            ev_rec = o_dm._recover_from_precommit_crash()
            self.assertIsNotNone(ev_rec)
            self.assertEqual(ev_rec["core"], 8)
            self.assertEqual(ev_rec["offset"], -28)
            self.assertEqual(ev_rec.get("heuristicMarkerCore"), 0)
            self.assertEqual(ev_rec.get("dmesgBootMceEvents"), 1)
            self.assertEqual(o_dm.state["cores"]["8"]["finalRecommendedCo"], -27)
            self.assertEqual(o_dm.state["cores"]["0"]["finalRecommendedCo"], -34)

        # 3. Direct k10temp hwmon polling in _run_external_pinned (zero telemetry() fork/exec calls!)
        with tempfile.TemporaryDirectory(prefix="uv-test-hwmon-") as td:
            hw0 = os.path.join(td, "hwmon0")
            hw1 = os.path.join(td, "hwmon1")
            os.makedirs(hw0)
            os.makedirs(hw1)
            with open(os.path.join(hw0, "name"), "w", encoding="utf-8") as f:
                f.write("nvme\n")
            with open(os.path.join(hw0, "temp1_input"), "w", encoding="utf-8") as f:
                f.write("42000\n")
            with open(os.path.join(hw1, "name"), "w", encoding="utf-8") as f:
                f.write("k10temp\n")
            temp_file = os.path.join(hw1, "temp1_input")
            with open(temp_file, "w", encoding="utf-8") as f:
                f.write("71500\n")

            found_hwmon = find_k10temp_hwmon_path(os.path.join(td, "hwmon*"))
            self.assertEqual(found_hwmon, temp_file)

            hb_hm = HardwareBackend(hwctl_bin="/bin/true")
            hb_hm._hwmon_temp_path = found_hwmon
            hb_hm._hwmon_checked = True
            hb_hm.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
            hb_hm.telemetry = mock.Mock(side_effect=AssertionError("telemetry() must NOT be called when k10temp hwmon works!"))
            r_hm = hb_hm._run_external_pinned([sys.executable, "-c", "import time; time.sleep(0.35)"], "test", "y-cruncher", [0], 3.0, 95.0, 0, None)
            self.assertTrue(r_hm["passed"])
            self.assertAlmostEqual(r_hm["peakTempC"], 71.5, places=1)
            hb_hm.telemetry.assert_not_called()

        # 4. baseline_ycruncher_vt3 selects Komari (Zen 5) / Kizuna (Zen 4), NOT Kagari; mprime cpuset + live results.txt early abort!
        with tempfile.TemporaryDirectory(prefix="uv-test-vt3-mp-") as td:
            bdir = os.path.join(td, "y-cruncher v0.8.7-static", "Binaries")
            os.makedirs(bdir, exist_ok=True)
            for name in ("24-ZN5 ~ Komari", "22-ZN4 ~ Kizuna", "19-ZN2 ~ Kagari"):
                p = os.path.join(bdir, name)
                with open(p, "w", encoding="utf-8") as f:
                    f.write("#!/bin/sh\nexit 0\n")
                os.chmod(p, 0o755)
            found_yc = find_stress_binaries(extra_dirs=[td])
            vt3_picked: List[str] = []
            for arch_name, flags_set, expected_bin in (
                ("Zen5", {"avx2", "avx512f"}, "24-ZN5 ~ Komari"),
                ("Zen4", {"avx2", "avx512f"}, "22-ZN4 ~ Kizuna"),
                ("Zen5", {"avx2"}, "19-ZN2 ~ Kagari"),
            ):
                hb_v = HardwareBackend(hwctl_bin="/bin/true")
                hb_v.arch_gen = arch_name
                hb_v.cpu_flags = flags_set
                hb_v.stress_bins = found_yc
                hb_v.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
                hb_v._run_linux_ycruncher = lambda b, *a, **kw: (vt3_picked.append(os.path.basename(b)) or {"passed": True, "reason": "OK"})  # type: ignore[method-assign]
                hb_v.run_workload("baseline_ycruncher_vt3", [], -1, 5.0, 95.0)
                self.assertEqual(vt3_picked[-1], expected_bin)

            # Hex cpuset attribution overrides mismatched Worker #3 / CPU core #3 label!
            # topo16 maps OS CPUs 8 & 24 -> logicalCore 8 (bitmask 0x01000100)!
            os_map16 = {i: i for i in range(16)}
            os_map16.update({i + 16: i for i in range(16)})
            mp_cpuset_out = (
                "[Worker #3 Dec 28 03:00] Setting affinity to run worker on CPU core #3\n"
                "[Worker #3 Dec 28 03:00] Affinity set to cpuset 0x01000100\n"
                "[Worker #3 Dec 28 03:00] FATAL ERROR: Rounding was 0.5, expected less than 0.4\n"
            )
            self.assertEqual(
                parse_mprime_failing_cores(mp_cpuset_out, "", physical_cores=16, is_all_core=True, os_cpu_to_core=os_map16),
                [8],
                "Hex cpuset 0x01000100 (OS CPUs 8,24) must map to logicalCore 8 via os_cpu_to_core!",
            )
            # Multi-word >32-CPU hwloc cpuset mask (bit 32 = OS CPU 32 -> logicalCore 16)
            os_map32 = {32: 16, 33: 17}
            mp_multiword = (
                "[Worker #1 Dec 28 03:00] Affinity set to cpuset 0x00000001,0x00000000\n"
                "[Worker #1 Dec 28 03:00] FATAL ERROR: Rounding was 0.5\n"
            )
            self.assertEqual(
                parse_mprime_failing_cores(mp_multiword, "", physical_cores=32, is_all_core=True, os_cpu_to_core=os_map32),
                [16],
            )

            # Live results.txt early abort: mock mprime with 30s limit writes FATAL ERROR to results.txt at 0.15s
            # and keeps surviving workers alive -> MUST abort in < 3.0s and attribute Core 8 via hex cpuset!
            mp_early = os.path.join(td, "mprime")
            with open(mp_early, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import os, signal, sys, time\n"
                    "signal.signal(signal.SIGTERM, lambda s, fr: sys.exit(0))\n"
                    "wdir = [a[2:] for a in sys.argv[1:] if a.startswith('-W')][0]\n"
                    "print('[Worker #3 Dec 28 03:00] Affinity set to cpuset 0x01000100', flush=True)\n"
                    "time.sleep(0.15)\n"
                    "with open(os.path.join(wdir, 'results.txt'), 'w') as rf:\n"
                    "    rf.write('[Worker #3 Dec 28 03:00] FATAL ERROR: Rounding was 0.5, expected less than 0.4\\n')\n"
                    "while True:\n"
                    "    time.sleep(0.05)\n"
                )
            os.chmod(mp_early, 0o755)
            hb_early = HardwareBackend(hwctl_bin="/bin/true")
            hb_early.set_topology_cache(topo16, arch_gen="Zen5", threads_per_core=2)
            hb_early.stress_bins = {"mprime": mp_early}
            hb_early.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
            hb_early.telemetry = mock.Mock(return_value={"ok": True, "tctlC": 66.0})
            hb_early._hwmon_checked = True
            hb_early._hwmon_temp_path = None
            t_e0 = time.monotonic()
            r_early = hb_early.run_workload("mprime_blend", [], -1, 30.0, 95.0)
            dt_early = time.monotonic() - t_e0
            self.assertFalse(r_early["passed"])
            self.assertEqual(r_early["reason"], "CALC_ERROR")
            self.assertEqual(r_early.get("failingCoreHint"), 8)
            self.assertLess(dt_early, 3.0, f"mprime live results.txt polling did not abort early (took {dt_early:.2f}s)!")

        # 5. Phase 6 soak caching (1x set_co_map / set_cs across multiple clean blocks) & profile block scaling
        self.assertEqual(PROFILES["Express"]["soakBlockSec"], 20.0)
        self.assertEqual(PROFILES["Standard"]["soakBlockSec"], 45.0)
        self.assertEqual(PROFILES["Overnight"]["soakBlockSec"], 60.0)
        self.assertEqual(PROFILES["FullWeek"]["soakBlockSec"], 60.0)
        self.assertEqual(PROFILES["SelfTest"]["soakBlockSec"], 0.3)

        with tempfile.TemporaryDirectory(prefix="uv-test-p6-cache-") as td:
            counts = {"set_co_map": 0, "set_cs": 0, "reset_cs": 0, "blocks": 0}

            class CountSmuSim(SimHardwareBackend):
                def set_co_map(self, co_map):
                    counts["set_co_map"] += 1
                    return super().set_co_map(co_map)

                def set_cs(self, spec):
                    counts["set_cs"] += 1
                    return super().set_cs(spec)

                def reset_cs(self):
                    counts["reset_cs"] += 1
                    return super().reset_cs()

                def run_workload(self, *a, **kw):
                    counts["blocks"] += 1
                    return super().run_workload(*a, **kw)

            sim_c = CountSmuSim(true_limits=[-30, -30, -30, -30], hard_crash_core=-1)
            o_c = UndervoltyOrchestrator(data_root=td, backend=sim_c, profile_name="SelfTest", use_watchdog=False)
            o_c.prof["soakTotalSec"] = 1.5  # 5 blocks of 0.3s!
            st_c = o_c._init_fresh_state(sim_c.info())
            st_c["baseline"] = {"ramGatePassed": True}
            st_c["currentPhase"] = "Phase6_LongSoak"
            st_c["curveShaper"].update({"supported": True, "done": True, "tuned": True, "medFreqFinal": -6, "spec": "med:0,-6,-6"})
            for cid in st_c["cores"]:
                st_c["cores"][cid]["combinedLimit"] = -26
            o_c.state = st_c
            o_c._phase6_soak()
            self.assertGreaterEqual(counts["blocks"], 8)
            self.assertEqual(counts["set_co_map"], 1, f"Phase 6 thrashed set_co_map {counts['set_co_map']} times across clean blocks!")
            self.assertEqual(counts["set_cs"], 1, f"Phase 6 thrashed set_cs {counts['set_cs']} times across clean blocks!")

        # 6. Phase 3 monotonic knee (confirm transient ppm dip; freeze best_no_stretch_co after confirmed stretch)
        with tempfile.TemporaryDirectory(prefix="uv-test-p3-mono-") as td:
            transient_once = {"done": False}

            class MonoStretchSim(SimHardwareBackend):
                def bench(self, core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None):
                    co = self.current_co.get(int(core or 0), 0)
                    # Core 0: transient single-sample ppm dip at -10 (stretch() confirms clean!),
                    # genuine stretch at -15 (both bench & stretch() < 996500), then deceptive clean sample at -20 & -25!
                    if core == 0 and co == -10 and not transient_once["done"]:
                        transient_once["done"] = True
                        return {"ok": True, "passed": True, "scoreOpsPerSec": 121000.0, "effectiveMhz": 5950.0, "stretchValid": True, "stretchPpm": 992000, "stretchRatio": 0.992}
                    if core == 0 and co == -15:
                        return {"ok": True, "passed": True, "scoreOpsPerSec": 120500.0, "effectiveMhz": 5940.0, "stretchValid": True, "stretchPpm": 991000, "stretchRatio": 0.991}
                    return {"ok": True, "passed": True, "scoreOpsPerSec": 122000.0, "effectiveMhz": 5950.0, "stretchValid": True, "stretchPpm": 999850, "stretchRatio": 0.99985}

                def stretch(self, core: int, window_us: int = 250):
                    co = self.current_co.get(core, 0)
                    if core == 0 and co == -15:
                        return {"ok": True, "core": 0, "reportedMhz": 5950.0, "effectiveMhz": 5896.0, "stretchPpm": 991000, "stretchRatio": 0.991}
                    return {"ok": True, "core": 0, "reportedMhz": 5950.0, "effectiveMhz": 5949.0, "stretchPpm": 999850, "stretchRatio": 0.99985}

            sim_m = MonoStretchSim(true_limits=[-30, -30], stretch_knees=[-30, -30], hard_crash_core=-1)
            o_m = UndervoltyOrchestrator(data_root=td, backend=sim_m, profile_name="SelfTest", use_watchdog=False)
            st_m = o_m._init_fresh_state(sim_m.info())
            st_m["baseline"] = {"ramGatePassed": True}
            st_m["currentPhase"] = "Phase3_ClockStretchMap"
            st_m["cores"]["0"]["roughLimit"] = -25
            st_m["cores"]["1"]["roughLimit"] = -15
            o_m.state = st_m
            o_m._phase3_clock_stretch()
            # Transient dip at -10 must pass after confirmation; confirmed stretch at -15 MUST freeze perfKnee at -10 (NOT advance to -20/-25)!
            self.assertTrue(transient_once["done"])
            self.assertEqual(o_m.state["cores"]["0"]["perfKnee"], -10)

        # 7. Band 0 medFreqFinal preservation on Band 1/2 CS hard crash + PRECOMMIT_SLOT_BYTES==2048 + upload_cloud dual-fsync
        self.assertEqual(PRECOMMIT_SLOT_BYTES, 2048)
        with tempfile.TemporaryDirectory(prefix="uv-test-cs-preserve-") as td:
            class HighBandCrashSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if self.current_cs["High"][2] < 0:
                        raise SystemError("SIM_CS_HIGH_HARD_CRASH")
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_cs = HighBandCrashSim(true_limits=[-30] * 4, hard_crash_core=-1, cs_med_limit=-9, cs_high_limit=-12, cs_max_limit=-12)
            o_cs = UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False)
            st_cs = o_cs._init_fresh_state(sim_cs.info())
            st_cs["baseline"] = {"ramGatePassed": True}
            st_cs["currentPhase"] = "Phase5_CombinedValidation"
            for cid in st_cs["cores"]:
                st_cs["cores"][cid]["phase2Done"] = st_cs["cores"][cid]["phase3Done"] = st_cs["cores"][cid]["phase4Done"] = True
                st_cs["cores"][cid]["deepIsolatedLimit"] = -15
            o_cs.state = st_cs
            o_cs.save_state()

            with self.assertRaises(SystemError):
                o_cs.run(fresh=False)
            # Pre-commit slot file on disk is exact 2048 bytes!
            self.assertEqual(os.path.getsize(os.path.join(td, "state", "precommit_marker.json")), 2048)

            # Resume recovers and preserves verified Band 0 med:0,-6,-6 while zeroing High/Max!
            o_cs2 = UndervoltyOrchestrator(data_root=td, backend=sim_cs, profile_name="SelfTest", use_watchdog=False)
            fin_cs = o_cs2.run(fresh=False)
            self.assertEqual(fin_cs["status"], "COMPLETED")
            self.assertTrue(fin_cs["curveShaper"]["tuned"])
            self.assertEqual(fin_cs["curveShaper"]["medFreqFinal"], -6)
            self.assertEqual(fin_cs["curveShaper"]["highFreqFinal"], 0)
            self.assertEqual(fin_cs["curveShaper"]["maxFreqFinal"], 0)
            self.assertEqual(fin_cs["curveShaper"]["spec"], "med:0,-6,-6")

            # Verify upload_cloud in undervolty_web persists BOTH state.json AND state.bak.json via save_state_dual_fsync!
            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            try:
                with mock.patch("undervolty_web.upload_cloud_transfer_code", return_value={"ok": True, "shareCode": "TEST-8899"}):
                    up_res = ctx.handle_action({"action": "upload_cloud"})
                self.assertTrue(up_res.get("ok"))
                for fname in ("state.json", "state.bak.json"):
                    with open(os.path.join(td, "state", fname), encoding="utf-8") as sf:
                        saved = json.load(sf)
                    self.assertEqual(saved["exports"].get("cloudShareCode"), "TEST-8899", f"{fname} missing cloudShareCode!")
            finally:
                srv.server_close()

    def test_round2_deep_review_bug_regressions(self) -> None:
        """Regression tests for Round 2 deep-review bugs:
        1. Curve Shaper hard crash + boot dmesg core-private MCE must NOT corrupt per-core combinedLimit
           or bypass Curve Shaper medFreqFinal preservation, and resume must skip re-running Phase 5 combined.
        2. Phase0_Baseline hard crash + varying boot dmesg MCEs must NOT pollute per-core failedOffsets
           or defeat the 2-strike BOOTLOOP_GUARD.
        3. parse_dmesg_mce_events() survives interleaved SMP boot log lines, RIP lines, and split KERN_CONT IPID lines.
        4. Phase 3 retries physically realistic 1.1% FID-step dips (eff_drop_pct >= 1.0%) AND skips co=0 when rough > 0.
        5. mprime stdout-only live early abort (even without results.txt) + 'Possible hardware errors!' match +
           instance-mocked telemetry() bypassing hwmon auto-discovery cleanly.
        """
        # 1. Curve Shaper High hard crash + boot dmesg MCE on Core 8 -> preserve Core 8 CO=-28 AND med:0,-6,-6!
        with tempfile.TemporaryDirectory(prefix="uv-test-cs-dmesg-mce-") as td:
            p5_combined_runs = {"n": 0}

            class CsWithDmesgMceSim(SimHardwareBackend):
                def __init__(self):
                    super().__init__(true_limits=[-32] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1, cs_med_limit=-9, cs_high_limit=-12, cs_max_limit=-12)
                    self.emit_dmesg = False

                def read_boot_dmesg(self) -> str:
                    if not self.emit_dmesg:
                        return ""
                    return (
                        "[    0.180001] mce: [Hardware Error]: CPU 17: Machine Check: 0 Bank 0: bc00400000000135\n"
                        "[    0.180002] mce: [Hardware Error]: TSC 0 IPID 1000b000000000\n"
                    )

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload == "ycruncher_kizuna" and self.current_cs["High"][2] < 0:
                        self.emit_dmesg = True
                        raise SystemError("SIM_CS_HIGH_CRASH_WITH_MCE")
                    if workload == "cliff_drop" and core_index < 0 and self.current_cs["Med"][2] == 0:
                        p5_combined_runs["n"] += 1
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope=c0_scope)

            sim_cs_mce = CsWithDmesgMceSim()
            o1 = UndervoltyOrchestrator(data_root=td, backend=sim_cs_mce, profile_name="SelfTest", use_watchdog=False)
            st1 = o1._init_fresh_state(sim_cs_mce.info())
            st1["baseline"] = {"ramGatePassed": True}
            st1["currentPhase"] = "Phase5_CombinedValidation"
            for cid in st1["cores"]:
                st1["cores"][cid]["phase2Done"] = st1["cores"][cid]["phase3Done"] = st1["cores"][cid]["phase4Done"] = True
                st1["cores"][cid]["deepIsolatedLimit"] = -28
            o1.state = st1
            o1.save_state()

            with self.assertRaises(SystemError):
                o1.run(fresh=False)
            self.assertEqual(p5_combined_runs["n"], 1)

            # Boot 2: boot dmesg reports Core 8 MCE -> MUST preserve Core 8 combinedLimit=-28, preserve med:0,-6,-6,
            # mark cs.done=True, record smcaSummary, and NOT re-run Phase 5 combined validation!
            o2 = UndervoltyOrchestrator(data_root=td, backend=sim_cs_mce, profile_name="SelfTest", use_watchdog=False)
            fin2 = o2.run(fresh=False)
            self.assertEqual(fin2["status"], "COMPLETED")
            self.assertEqual(p5_combined_runs["n"], 1, "Resume after Curve Shaper crash must NOT re-run Phase 5 combined!")
            self.assertEqual(fin2["cores"]["8"]["combinedLimit"], -28, "Curve Shaper dmesg MCE must NOT corrupt Core 8 CO!")
            self.assertNotIn(-6, fin2["cores"]["8"]["failedOffsets"])
            self.assertTrue(fin2["curveShaper"]["done"])
            self.assertTrue(fin2["curveShaper"]["tuned"])
            self.assertEqual(fin2["curveShaper"]["medFreqFinal"], -6)
            self.assertEqual(fin2["curveShaper"]["highFreqFinal"], 0)
            self.assertEqual(fin2["curveShaper"]["maxFreqFinal"], 0)
            self.assertEqual(fin2["curveShaper"]["spec"], "med:0,-6,-6")
            hc_cs = [e for e in fin2["crashHistory"] if e.get("type") == "HARD_CRASH"]
            self.assertTrue(hc_cs and hc_cs[0].get("core") is None and "C8(" in str(hc_cs[0].get("smcaSummary", "")))

        # 2. Phase0_Baseline hard crash + different core MCEs in dmesg on boot 1 & 2 -> trips BOOTLOOP_GUARD cleanly!
        with tempfile.TemporaryDirectory(prefix="uv-test-p0-dmesg-") as td:
            boot_idx = {"n": 0}

            class Phase0MceSim(SimHardwareBackend):
                def read_boot_dmesg(self) -> str:
                    cpu = 17 if boot_idx["n"] == 1 else 7
                    return (
                        f"[    0.180001] mce: [Hardware Error]: CPU {cpu}: Machine Check: 0 Bank 0: bc00400000000135\n"
                        "[    0.180002] mce: [Hardware Error]: TSC 0 IPID 1000b000000000\n"
                    )

            sim_p0 = Phase0MceSim(true_limits=[-30] * 16, dual_ccd=True, hard_crash_core=-1)
            o_p0 = UndervoltyOrchestrator(data_root=td, backend=sim_p0, profile_name="SelfTest", use_watchdog=False)
            o_p0.state = o_p0._init_fresh_state(sim_p0.info())
            o_p0.save_state()

            for step_i in (1, 2):
                boot_idx["n"] = step_i
                o_p0.write_precommit("Phase0_Baseline", None, 0, "baseline_ram_gate")
                o_p0._recover_from_precommit_crash()

            self.assertTrue(bool(o_p0.state.get("bootloopTripped")), "Phase0 2nd hard crash must trip BOOTLOOP_GUARD even with varying dmesg MCE cores!")
            self.assertEqual(o_p0.state["cores"]["8"]["failedOffsets"], [])
            self.assertEqual(o_p0.state["cores"]["3"]["failedOffsets"], [])

        # 3. Interleaved SMP boot logs + RIP line + bare KERN_CONT IPID line in parse_dmesg_mce_events()
        topo16 = {
            str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "osThreads": [i, i + 16], "apicIds": [i * 2, i * 2 + 1]}
            for i in range(16)
        }
        dmesg_noisy = (
            "[    0.180001] mce: [Hardware Error]: CPU 99: Machine Check Exception: 4 Bank 0: bc00400000000135\n"
            "[    0.180001] mce: [Hardware Error]: RIP !INEXACT! 10:<ffffffff81001234>\n"
            "[    0.180002] smpboot: CPU 25 is now online\n"
            "[    0.180002] acpi: EC initialized\n"
            "[    0.180003] mce: [Hardware Error]: TSC 0 ADDR 1ffff80001000 SYND 4d000000\n"
            "[    0.180003] IPID 1000b000000000\n"
            "[    0.180004] mce: [Hardware Error]: PROCESSOR 2:b40f40 TIME 1735340000 SOCKET 0 APIC 11 microcode b404023\n"
            "[    0.180005] mce: [Hardware Error]: CPU 0: Machine Check: 0 Bank 22: 9c00400000000813\n"
            "[    0.180006] IPID 100ff00000000\n"
        )
        noisy_mces = parse_dmesg_mce_events(dmesg_noisy, topo16)
        self.assertEqual(len(noisy_mces), 2)
        self.assertEqual(noisy_mces[0]["bankName"], "LS")
        self.assertEqual(noisy_mces[0]["cpu"], 24)  # APIC 0x11 = 17 -> Core 8 OS CPU 24
        self.assertEqual(noisy_mces[1]["bankName"], "PSP")

        # 4. Phase 3: physically realistic 1.1% transient dip (eff_drop_pct >= 1.0%) MUST retry stretch(),
        #    AND rough > 0 (+5) MUST NOT probe unstable co=0!
        with tempfile.TemporaryDirectory(prefix="uv-test-p3-11pct-") as td:
            conf_calls = {"n": 0}

            class RealisticDipAndPosRoughSim(SimHardwareBackend):
                def bench(self, core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None):
                    co = self.current_co.get(int(core or 0), 0)
                    if core == 0 and co == -10:
                        # Realistic 1.1% FID-step dip: effectiveMhz = 5950 * 0.989 = 5884.55 (eff_drop_pct = 1.10%!)
                        return {
                            "ok": True, "passed": True, "scoreOpsPerSec": 121200.0,
                            "effectiveMhz": 5884.55, "stretchValid": True, "stretchPpm": 989000, "stretchRatio": 0.989,
                        }
                    return {
                        "ok": True, "passed": True, "scoreOpsPerSec": 121500.0,
                        "effectiveMhz": 5950.0, "stretchValid": True, "stretchPpm": 999850, "stretchRatio": 0.99985,
                    }

                def stretch(self, core: int, window_us: int = 250):
                    conf_calls["n"] += 1
                    return {"ok": True, "core": core, "reportedMhz": 5950.0, "effectiveMhz": 5949.0, "stretchPpm": 999850, "stretchRatio": 0.99985}

            sim_p3 = RealisticDipAndPosRoughSim(true_limits=[-30, 5], hard_crash_core=-1)
            o_p3 = UndervoltyOrchestrator(data_root=td, backend=sim_p3, profile_name="SelfTest", use_watchdog=False)
            st_p3 = o_p3._init_fresh_state(sim_p3.info())
            st_p3["cores"]["0"]["roughLimit"] = -20
            st_p3["cores"]["1"]["roughLimit"] = 5
            o_p3.state = st_p3
            o_p3._phase3_clock_stretch()
            self.assertGreaterEqual(conf_calls["n"], 1, "Phase 3 must confirm transient 1.1% dip even when eff_drop_pct >= 1.0%!")
            self.assertEqual(o_p3.state["cores"]["0"]["perfKnee"], -20)
            self.assertEqual([pt["co"] for pt in o_p3.state["cores"]["1"]["perfCurve"]], [5], "Phase 3 must never probe unstable co=0 when rough > 0!")
            self.assertEqual(o_p3.state["cores"]["1"]["perfKnee"], 5)

        # 5. mprime stdout-only live early abort (no results.txt) + 'Possible hardware errors!' + instance-mocked telemetry()
        self.assertIsNotNone(MPRIME_ERROR_RE.search("[Worker #4 Dec 28 03:00] Possible hardware errors!"))
        with tempfile.TemporaryDirectory(prefix="uv-test-mp-stdout-early-") as td:
            mp_out_only = os.path.join(td, "mprime")
            with open(mp_out_only, "w", encoding="utf-8") as f:
                f.write(
                    "#!/usr/bin/env python3\n"
                    "import signal, sys, time\n"
                    "signal.signal(signal.SIGTERM, lambda s, fr: sys.exit(0))\n"
                    "print('[Worker #3 Dec 28 03:00] Affinity set to cpuset 0x01000100', flush=True)\n"
                    "time.sleep(0.15)\n"
                    "print('[Worker #3 Dec 28 03:00] FATAL ERROR: Rounding was 0.5, expected less than 0.4', flush=True)\n"
                    "while True:\n"
                    "    time.sleep(0.05)\n"
                )
            os.chmod(mp_out_only, 0o755)
            hb_s = HardwareBackend(hwctl_bin="/bin/true")
            hb_s.set_topology_cache(topo16, arch_gen="Zen5", threads_per_core=2)
            hb_s.stress_bins = {"mprime": mp_out_only}
            hb_s.poll_smca = mock.Mock(return_value={"ok": True, "eventCount": 0, "events": []})
            # Instance-level telemetry mock must work cleanly WITHOUT manually overriding _hwmon_checked!
            hb_s.telemetry = mock.Mock(return_value={"ok": True, "tctlC": 67.5})
            t0 = time.monotonic()
            r_so = hb_s.run_workload("mprime_blend", [], -1, 30.0, 95.0)
            dt_so = time.monotonic() - t0
            self.assertFalse(r_so["passed"])
            self.assertEqual(r_so["reason"], "CALC_ERROR")
            self.assertEqual(r_so.get("failingCoreHint"), 8)
            self.assertLess(dt_so, 3.0, f"mprime stdout-only early abort stalled ({dt_so:.2f}s)!")
            hb_s.telemetry.assert_called()

    def test_ab_benchmark_accuracy_cs_parity_schema_preservation_and_ui(self) -> None:
        """Verify A/B Benchmark guard, Phase 7 & standalone CS/CO parity, top-CPPC core selection,
        non-clobbering baseline/perCoreBench schema, live RAM IPC progress, Web API, and TUI output."""
        # 1. Empty/aborted/incomplete guards reject A/B Benchmark cleanly with clear messages
        ok_none, msg_none = can_run_ab_benchmark(None)
        self.assertFalse(ok_none)
        self.assertTrue(msg_none)
        ok_ab, msg_ab = can_run_ab_benchmark({"status": "ABORTED_THERMAL_LIMIT", "cores": {"0": {"finalRecommendedCo": -20}}})
        self.assertFalse(ok_ab)
        self.assertIn("aborted", msg_ab.lower())
        ok_inc, msg_inc = can_run_ab_benchmark({"status": "PAUSED", "hardware": {"physicalCores": 2}, "cores": {"0": {"roughLimit": -20}, "1": {}}})
        self.assertFalse(ok_inc)
        self.assertIn("incomplete", msg_inc.lower())

        with tempfile.TemporaryDirectory(prefix="uv-test-ab-guard-") as td_empty:
            srv_e, _ctx_e = create_server(data_root=td_empty, host="127.0.0.1", port=0, simulate=True)
            port_e = srv_e.server_address[1]
            th_e = threading.Thread(target=srv_e.serve_forever, daemon=True)
            th_e.start()
            try:
                base_e = f"http://127.0.0.1:{port_e}"
                with urllib.request.urlopen(f"{base_e}/api/status", timeout=5) as r:
                    st_e = json.loads(r.read().decode("utf-8"))
                self.assertFalse(st_e["canRunBenchAb"])
                self.assertTrue(st_e["benchAbBlockedReason"])
                self.assertIsNone(st_e["abSummary"])
                req_ab = urllib.request.Request(
                    f"{base_e}/api/action",
                    data=b'{"action":"bench_ab"}',
                    headers={"Content-Type": "application/json", "X-Undervolty-Csrf": st_e["csrfToken"], "Origin": base_e},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx_err:
                    urllib.request.urlopen(req_ab, timeout=5)
                self.assertEqual(ctx_err.exception.code, 400)
                err_body = json.loads(ctx_err.exception.read().decode("utf-8"))
                self.assertEqual(err_body.get("error"), "NO_TUNED_OFFSETS")
            finally:
                srv_e.shutdown()
                srv_e.server_close()

        # 2. Full Dual-CCD Zen 5 9950X3D run (8C sim: CCD0=0..3 CPPC 196..184, CCD1=4..7 CPPC 216..204 -> top core = 4!)
        with tempfile.TemporaryDirectory(prefix="uv-test-ab-full-") as td:
            sim = SimHardwareBackend(
                true_limits=[-32, -30, -34, -28, -22, -26, -30, -28],
                arch_gen="Zen5",
                is_x3d=True,
                dual_ccd=True,
                hard_crash_core=-1,
                cs_med_limit=-9,
                cs_high_limit=0,
                cs_max_limit=0,
            )
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st = orch.run(fresh=True)
            self.assertEqual(st["status"], "COMPLETED")
            self.assertEqual(select_top_boost_core(st), 4)
            self.assertTrue(st["curveShaper"]["tuned"])
            cs_spec = st["curveShaper"]["spec"]
            self.assertTrue(cs_spec.startswith("med:"))

            # Phase 7 must automatically populate abSummary, top singleCoreBench (Core 4), and reports!
            ab_p7 = st.get("abSummary")
            self.assertIsNotNone(ab_p7)
            self.assertGreater(ab_p7["allCoreDeltaPct"], 0.0)
            self.assertGreater(ab_p7["effMhzDelta"], 0.0)
            self.assertLess(ab_p7["tempDeltaC"], 0.0)
            self.assertTrue(ab_p7["hasSingleCore"])
            self.assertEqual(ab_p7["singleCoreIndex"], 4)
            self.assertGreater(ab_p7["singleCoreDeltaPct"], 0.0)
            self.assertEqual(ab_p7["curveShaperSpec"], cs_spec)
            self.assertTrue(st["baseline"]["ramGatePassed"])
            self.assertEqual(len(st["baseline"]["perCoreBench"]), 8)
            self.assertEqual(len(st["finalBench"]["perCoreBench"]), 8)

            # Verify reports include both All-Core & Single-Core (Core 4) A/B metrics
            with open(st["exports"]["markdownReportPath"], "r", encoding="utf-8") as f:
                md_txt = f.read()
            self.assertIn("Single-Core (Core 4, CCD 1)", md_txt)
            self.assertIn(cs_spec, md_txt)
            with open(st["exports"]["htmlReportPath"], "r", encoding="utf-8") as f:
                html_txt = f.read()
            self.assertIn("Single-Core (Core 4, CCD 1)", html_txt)

            # Verify TUI renders Stock vs. Tuned comparison on 100% completion screen & live running banner
            tui_done = render_dashboard_frame(td, sim.info(), {}, st, 8484)
            self.assertIn("Stock (CO=0) vs Tuned A/B:", tui_done)
            self.assertIn("All-Core:", tui_done)
            self.assertIn("1-Core (C4):", tui_done)
            tui_live = render_dashboard_frame(
                td, sim.info(), {}, st, 8484,
                bench_ab={"active": True, "step": 2, "totalSteps": 4, "percent": 40, "stageLabel": "Step 2/4: Stock Single-Core (Core 4)"},
            )
            self.assertIn("RUNNING A/B BENCHMARK (2/4, 40%)", tui_live)

            # 3. Standalone run_benchmark_ab_only() audit:
            #    - Dirty SMU with non-zero CO & CS beforehand to prove Stock pass resets BOTH!
            #    - Inject cloudShareCode into exports to verify preservation!
            st["exports"]["cloudShareCode"] = "AB99-50XD"
            orch.state = st
            orch.save_state()

            sim.set_co_single(4, -15)
            sim.set_cs("med:0,-12,-12")

            trace: list[tuple] = []
            orig_pt = sim.platform_tune
            orig_bench = sim.bench
            orig_set_cs = sim.set_cs
            orig_reset_cs = sim.reset_cs

            def _spy_pt(vcache_mode="frequency"):
                trace.append(("platform_tune", vcache_mode))
                return orig_pt(vcache_mode=vcache_mode)

            def _spy_bench(core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None, os_cpus=None):
                trace.append((
                    "bench",
                    "all" if all_cores else f"core:{core}",
                    dict(sim.current_co),
                    dict(sim.current_cs),
                ))
                return orig_bench(core=core, all_cores=all_cores, duration_sec=duration_sec, threads_per_core=threads_per_core, watchdog=watchdog, os_cpus=os_cpus)

            def _spy_set_cs(spec):
                trace.append(("set_cs", spec))
                return orig_set_cs(spec)

            def _spy_reset_cs():
                trace.append(("reset_cs",))
                return orig_reset_cs()

            sim.platform_tune = _spy_pt
            sim.bench = _spy_bench
            sim.set_cs = _spy_set_cs
            sim.reset_cs = _spy_reset_cs

            res_ab = orch.run_benchmark_ab_only()
            self.assertTrue(res_ab["ok"], f"Standalone A/B benchmark failed: {res_ab}")

            # Verify platform_tune(frequency) was invoked for +200 MHz CPPC boost unlock
            self.assertIn(("platform_tune", "frequency"), trace)

            bench_calls = [t for t in trace if t[0] == "bench"]
            # Cool Single-Core BEFORE All-Core:
            # 0,1 = Stock 1T (Core 4 top CPPC + Core 6 deepest CCD1), 2,3 = Tuned 1T (Core 4 + Core 6),
            # 4 = Stock All-Core, 5 = Tuned All-Core!
            self.assertEqual(len(bench_calls), 6)
            self.assertEqual([b[1] for b in bench_calls], ["core:4", "core:6", "core:4", "core:6", "all", "all"])
            # Stock calls (0, 1, 4) strictly at CO=0 & CS=(0,0,0)!
            for stock_idx in (0, 1, 4):
                self.assertTrue(all(v == 0 for v in bench_calls[stock_idx][2].values()))
                self.assertEqual(bench_calls[stock_idx][3]["Med"], (0, 0, 0))
            # Tuned calls (2, 3, 5) with CO AND Curve Shaper applied!
            for tuned_idx in (2, 3, 5):
                self.assertTrue(any(v < 0 for v in bench_calls[tuned_idx][2].values()))
                self.assertLess(bench_calls[tuned_idx][3]["Med"][2], 0, "Standalone A/B Tuned pass MUST apply Zen 5 Curve Shaper!")
            # After exit, SMU must be cleanly reset to safe CO=0 and CS=(0,0,0)!
            self.assertTrue(all(v == 0 for v in sim.current_co.values()))
            self.assertEqual(sim.current_cs["Med"], (0, 0, 0))

            # Verify non-clobbering state schema preservation (including archived phase7AbSummary & peakSingleCoreMhz)!
            st_after = load_state_resilient(td, repair=False)
            self.assertIsNotNone(st_after)
            self.assertEqual(st_after["status"], "COMPLETED")
            self.assertIsNotNone(st_after.get("phase7AbSummary"))
            self.assertEqual(st_after["phase7AbSummary"]["allCoreDeltaPct"], ab_p7["allCoreDeltaPct"])
            self.assertGreater(st_after["abSummary"]["peakSingleCoreMhz"], 0.0)
            self.assertTrue(st_after["baseline"].get("ramGatePassed"), "run_benchmark_ab_only() clobbered baseline.ramGatePassed!")
            self.assertEqual(len(st_after["baseline"].get("perCoreBench") or {}), 8, "run_benchmark_ab_only() clobbered baseline.perCoreBench!")
            self.assertEqual(len(st_after["finalBench"].get("perCoreBench") or {}), 8, "run_benchmark_ab_only() clobbered finalBench.perCoreBench!")
            self.assertEqual(st_after["finalBench"].get("topBoostCore"), 4)
            self.assertEqual(st_after["finalBench"].get("peakBoostCore"), 6)
            self.assertEqual((st_after.get("exports") or {}).get("cloudShareCode"), "AB99-50XD")

            # Verify terminal bench_ab_status IPC was written cleanly
            bab_done = read_bench_ab_status(td)
            self.assertIsNotNone(bab_done)
            self.assertFalse(bab_done.get("active"))
            self.assertEqual(bab_done.get("state"), "completed")

            # Verify live Web Control Center /api/status exposes abSummary, canRunBenchAb, and benchAb!
            srv, _ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/status", timeout=5) as r:
                    api_st = json.loads(r.read().decode("utf-8"))
                self.assertTrue(api_st["canRunBenchAb"])
                self.assertEqual(api_st["abSummary"]["singleCoreIndex"], 4)
                self.assertGreater(api_st["abSummary"]["allCoreDeltaPct"], 0.0)
                self.assertEqual(api_st["benchAb"]["state"], "completed")
            finally:
                srv.shutdown()
                srv.server_close()
                clear_bench_ab_status(td)

    def test_overnight_9950x3d_peak_boost_and_six_abnormalities_regressions(self) -> None:
        """Shift-left regressions for 5.95 GHz +200 MHz single-core boost unlock, CPU 0 silence,
        and Abnormalities 1-6 verified from the 2026-12-28 9950X3D Overnight forensic audit."""
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu_uapi.h"), encoding="utf-8") as uf:
            uapi_h = uf.read()
        with open(os.path.join(usb_os_root, "kmod", "undervolty_smu.c"), encoding="utf-8") as kf:
            smu_c = kf.read()
        with open(os.path.join(usb_os_root, "tools", "uv-hwctl.c"), encoding="utf-8") as cf:
            hwctl_c = cf.read()
        with open(os.path.join(usb_os_root, "build", "build-iso.sh"), encoding="utf-8") as bf:
            build_sh = bf.read()

        # 0. Kernel/UAPI/C/Boot contracts for 5.95 GHz 1T boost & zero-CPU-0-wakeup single-core bench
        self.assertIn("UV_CPPC_FLAG_RELAX_MIN_PERF", uapi_h)
        self.assertIn("UV_STRETCH_FLAG_SNAPSHOT_ONLY", uapi_h)
        self.assertIn("readback_min_perf", uapi_h)
        self.assertIn("uv_handle_sample_stretch", smu_c)
        self.assertIn("cur_cpu = get_cpu();", smu_c)
        self.assertIn("UV_STRETCH_FLAG_SNAPSHOT_ONLY", smu_c)
        self.assertIn("UV_CPPC_FLAG_RELAX_MIN_PERF", smu_c)
        self.assertIn("lowest_nl", smu_c)
        self.assertIn("is_amd_pstate_epp_cpu", hwctl_c)
        # On amd-pstate-epp, scaling_governor=powersave MUST be written BEFORE EPP=performance!
        pt_start = hwctl_c.index("static int cmd_platform_tune(")
        pt_end = hwctl_c.index("static int cmd_boost_unlock(", pt_start)
        pt_fn = hwctl_c[pt_start:pt_end]
        self.assertLess(
            pt_fn.index('write_sysfs_str(path, "powersave")'),
            pt_fn.index('write_sysfs_str(path, "performance")'),
            "cmd_platform_tune must set powersave BEFORE EPP=performance on amd-pstate-epp!",
        )
        self.assertIn("UV_STRETCH_FLAG_SNAPSHOT_ONLY", hwctl_c)
        self.assertIn("peakEffectiveMhz", hwctl_c)
        self.assertIn("peakReportedMhz", hwctl_c)
        self.assertIn('"balance_power"', hwctl_c)
        self.assertNotIn("amd_pstate.shared_mem=1", build_sh, "Obsolete amd_pstate.shared_mem=1 must be removed!")

        # 0b. TTL-cached list_ipv4_addresses() and forkless read_hwmon_telemetry() during active run
        invalidate_ipv4_cache()
        fake_ip_out = subprocess.CompletedProcess(["ip"], 0, stdout="2: eth0    inet 192.168.1.50/24 brd 192.168.1.255 scope global eth0\n", stderr="")
        with mock.patch("undervolty_net.shutil.which", return_value="/sbin/ip"), \
             mock.patch("undervolty_net.subprocess.run", return_value=fake_ip_out) as ip_run_mock:
            a1 = list_ipv4_addresses(ttl_sec=10.0)
            a2 = list_ipv4_addresses(ttl_sec=10.0)
            self.assertEqual(a1, [("eth0", "192.168.1.50")])
            self.assertEqual(a2, a1)
            self.assertEqual(ip_run_mock.call_count, 1, "list_ipv4_addresses must cache within TTL without reforking ip!")
            a3 = list_ipv4_addresses(ttl_sec=10.0, force_refresh=True)
            self.assertEqual(a3, a1)
            self.assertEqual(ip_run_mock.call_count, 2)
        invalidate_ipv4_cache()

        with tempfile.TemporaryDirectory(prefix="uv-test-hwmon-tel-") as td:
            hwdir = os.path.join(td, "hwmon0")
            os.makedirs(hwdir)
            for fn, val in (
                ("name", "k10temp\n"),
                ("temp1_label", "Tctl\n"),
                ("temp1_input", "68250\n"),
                ("temp3_label", "Tccd1\n"),
                ("temp3_input", "64500\n"),
                ("temp4_label", "Tccd2\n"),
                ("temp4_input", "66750\n"),
            ):
                with open(os.path.join(hwdir, fn), "w", encoding="utf-8") as f:
                    f.write(val)
            tel_hw = read_hwmon_telemetry(os.path.join(td, "hwmon*"))
            self.assertIsNotNone(tel_hw)
            self.assertAlmostEqual(tel_hw["tctlC"], 68.25, places=2)
            self.assertAlmostEqual(tel_hw["ccd0C"], 64.5, places=2)
            self.assertAlmostEqual(tel_hw["ccd1C"], 66.75, places=2)
            self.assertEqual(tel_hw["source"], "hwmon")

            # Web /api/status must prefer forkless read_hwmon_telemetry() while orchestrator lock is held!
            srv_hw, ctx_hw = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            try:
                spy_be = mock.Mock()
                spy_be.info.return_value = {"ok": True, "cpu": {"name": "AMD Ryzen 9 9950X3D"}, "topology": {"physicalCores": 16}, "platform": {}}
                spy_be.telemetry.side_effect = AssertionError("backend.telemetry() must NOT fork while runner_alive and hwmon works!")
                ctx_hw.backend = spy_be
                with mock.patch("undervolty_web.is_orchestrator_running", return_value=True), \
                     mock.patch("undervolty_web.read_hwmon_telemetry", return_value=tel_hw):
                    payload = ctx_hw.get_status_payload()
                self.assertEqual(payload["telemetry"]["tctlC"], 68.25)
                self.assertEqual(payload["telemetry"]["ccd1C"], 66.75)
                spy_be.telemetry.assert_not_called()
            finally:
                srv_hw.server_close()

        # 1. Abnormality 1: Phase 5b Curve Shaper uses buffered finalRecommendedCo (-34, NOT -36!),
        #    runs cliff_drop on Band 0, and reports probeVerified=False + explicit skippedReason when untuned!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn1-cs-") as td:
            cs_co_seen: list[dict] = []
            band0_wls: list[str] = []

            class CsSpySim(SimHardwareBackend):
                def set_co_map(self, co_map):
                    cs_co_seen.append(dict(co_map))
                    return super().set_co_map(co_map)

                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if self.current_cs["Med"][2] < 0:
                        band0_wls.append(workload)
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope)

            sim_cs1 = CsSpySim(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1, cs_med_limit=-6)
            o_cs1 = UndervoltyOrchestrator(data_root=td, backend=sim_cs1, profile_name="SelfTest", use_watchdog=False)
            st_cs1 = o_cs1._init_fresh_state(sim_cs1.info())
            st_cs1["baseline"] = {"ramGatePassed": True}
            st_cs1["currentPhase"] = "Phase5_CombinedValidation"
            st_cs1["safetyBufferCo"] = 2
            st_cs1["phase5CombinedDone"] = True
            for cid in st_cs1["cores"]:
                i = int(cid)
                st_cs1["cores"][cid]["combinedLimit"] = -12 if i == 8 else -36
                st_cs1["cores"][cid]["deepIsolatedLimit"] = -12 if i == 8 else -36
                st_cs1["cores"][cid]["failedOffsets"] = [-14] if i == 8 else []
            o_cs1.state = st_cs1
            o_cs1._phase5_combined_and_curve_shaper()

            # Must have applied buffered finalRecommendedCo (-34, NOT -36!) and probed Med down to -6 -> final -3!
            self.assertTrue(cs_co_seen and min(cs_co_seen[0].values()) == -34, f"Phase 5b passed unbuffered CO: {cs_co_seen}")
            self.assertIn("cliff_drop", band0_wls, f"Band 0 (Med Freq) must run cliff_drop transition check: {band0_wls}")
            cs_out = o_cs1.state["curveShaper"]
            self.assertTrue(cs_out["probeVerified"])
            self.assertTrue(cs_out["tuned"])
            self.assertEqual(cs_out["headroomCapMed"], -6)
            self.assertEqual(cs_out["medFreqRaw"], -6)
            self.assertEqual(cs_out["medFreqFinal"], -3)
            self.assertEqual(cs_out["spec"], "med:0,-3,-3")
            self.assertEqual(cs_out["skippedReason"], "")

        # Abnormality 1b: Zero-headroom Curve Shaper (all caps 0) -> probeVerified=False & explicit skippedReason!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn1-skip-") as td:
            sim_cs0 = SimHardwareBackend(true_limits=[-38] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1)
            o_cs0 = UndervoltyOrchestrator(data_root=td, backend=sim_cs0, profile_name="SelfTest", use_watchdog=False)
            st_cs0 = o_cs0._init_fresh_state(sim_cs0.info())
            st_cs0["baseline"] = {"ramGatePassed": True}
            st_cs0["currentPhase"] = "Phase5_CombinedValidation"
            st_cs0["safetyBufferCo"] = 2
            st_cs0["phase5CombinedDone"] = True
            for cid in st_cs0["cores"]:
                # combinedLimit=-38 + buf=2 => final=-36 => -40-(-36)=-4 => normalized to 0!
                st_cs0["cores"][cid]["combinedLimit"] = -38
                st_cs0["cores"][cid]["failedOffsets"] = [-40]
            o_cs0.state = st_cs0
            o_cs0._phase5_combined_and_curve_shaper()
            cs_skip = o_cs0.state["curveShaper"]
            self.assertTrue(cs_skip["done"])
            self.assertFalse(cs_skip["tuned"])
            self.assertFalse(cs_skip["probeVerified"], "Untuned zero-cap Curve Shaper must set probeVerified=False!")
            self.assertTrue(cs_skip["skippedReason"], "Untuned Curve Shaper must set explicit skippedReason!")

        # 2. Abnormality 2: y-cruncher BKT sub-test parsing + :BKT bisect propagation + _backoff_p5_group min_v-only!
        yc_bkt_stdout = (
            'Tests : [\n'
            '    "VT3"\n'
            '    "N63"\n'
            '    "BBP"\n'
            '    "BKT"\n'
            ']\n'
            'Starting: VT3 (00:00:00)\n'
            'Test Passed!\n'
            'Starting: N63 (00:01:45)\n'
            'Test Passed!\n'
            'Starting: BBP (00:03:30)\n'
            'Test Passed!\n'
            'Starting: BKT (00:05:15)\n'
            'Logical Error!\n'
            'Coefficient is too large!\n'
        )
        self.assertEqual(parse_ycruncher_failing_subtest(yc_bkt_stdout), "BKT")
        self.assertEqual(extract_ycruncher_subtest_from_workload("bisect_ycruncher_komari:BKT"), "BKT")
        cfg_bkt = build_ycruncher_stress_cfg("bisect_ycruncher_komari:BKT", [16, 17], 18.0)
        self.assertIn('"BKT"', cfg_bkt)
        self.assertNotIn('"VT3"', cfg_bkt, "Explicit :BKT bisect config must run BKT immediately instead of truncating to VT3/N63!")

        # End-to-end mock y-cruncher returning failedSubtest="BKT" and Phase 5 bisect propagating :BKT to catch Core 10!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn2-bkt-") as td:
            bisect_wls_seen: list[str] = []

            class BktOnlyCore10Sim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    if workload.startswith("bisect_"):
                        bisect_wls_seen.append(workload)
                    # Only fail on full ycruncher_kizuna (reporting failedSubtest=BKT) OR explicit :BKT bisect on Core 10!
                    c10_active = (core_index == 10) or (core_index < 0 and (not os_cpus or 20 in os_cpus or 21 in os_cpus))
                    if c10_active and self.current_co.get(10, 0) <= -36:
                        if workload == "ycruncher_kizuna":
                            return {"passed": False, "workload": workload, "engine": "y-cruncher", "reason": "CALC_ERROR", "failedSubtest": "BKT", "smcaNewErrors": 0, "peakTempC": 74.0}
                        if ":BKT" in workload:
                            return {"passed": False, "workload": workload, "engine": "y-cruncher", "reason": "CALC_ERROR", "failedSubtest": "BKT", "smcaNewErrors": 0, "peakTempC": 72.0}
                    return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 68.0}

            sim_bkt = BktOnlyCore10Sim(true_limits=[-36] * 16, combined_penalty=[0] * 16, dual_ccd=True, hard_crash_core=-1, unattributed_combined=True)
            o_bkt = UndervoltyOrchestrator(data_root=td, backend=sim_bkt, profile_name="SelfTest", use_watchdog=False)
            st_bkt = o_bkt._init_fresh_state(sim_bkt.info())
            st_bkt["baseline"] = {"ramGatePassed": True}
            st_bkt["currentPhase"] = "Phase5_CombinedValidation"
            st_bkt["curveShaper"]["done"] = True
            for cid in st_bkt["cores"]:
                st_bkt["cores"][cid]["deepIsolatedLimit"] = -36
            o_bkt.state = st_bkt
            o_bkt._phase5_combined_and_curve_shaper()
            self.assertTrue(bisect_wls_seen and all(w.endswith(":BKT") for w in bisect_wls_seen), f"Bisect dropped :BKT subtest: {bisect_wls_seen}")
            self.assertEqual(o_bkt.state["cores"]["10"]["combinedLimit"], -34)
            for other_c in [i for i in range(16) if i != 10]:
                self.assertEqual(o_bkt.state["cores"][str(other_c)]["combinedLimit"], -36)

        # Abnormality 2b: _backoff_p5_group backs off ONLY min_v tier (-36 -> -34), NEVER double-penalizing Core 6 at -34!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn2-group-") as td:
            class SharedRailDropSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    # Fail ONLY all-core when any core is <= -36 (bisect subsets pass -> hits _backoff_p5_group!)
                    if core_index < 0 and (not os_cpus) and min(self.current_co.values()) <= -36:
                        return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 75.0}
                    return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 70.0}

            sim_grp = SharedRailDropSim(true_limits=[-36] * 8, combined_penalty=[0] * 8, dual_ccd=False, hard_crash_core=-1, unattributed_combined=True)
            o_grp = UndervoltyOrchestrator(data_root=td, backend=sim_grp, profile_name="SelfTest", use_watchdog=False)
            st_grp = o_grp._init_fresh_state(sim_grp.info())
            st_grp["baseline"] = {"ramGatePassed": True}
            st_grp["currentPhase"] = "Phase5_CombinedValidation"
            st_grp["curveShaper"]["done"] = True
            for cid in st_grp["cores"]:
                # Core 6 already backed off to -34 (min_v + 2); other cores at -36 (min_v)
                st_grp["cores"][cid]["deepIsolatedLimit"] = -34 if cid == "6" else -36
            o_grp.state = st_grp
            o_grp._phase5_combined_and_curve_shaper()
            self.assertEqual(o_grp.state["cores"]["6"]["combinedLimit"], -34, "Core 6 (already at min_v+2) was double-penalized!")
            for other_c in (0, 1, 2, 3, 4, 5, 7):
                self.assertEqual(o_grp.state["cores"][str(other_c)]["combinedLimit"], -34)
            grp_evs = [e for e in o_grp.state["crashHistory"] if e.get("phase") == "Phase5_CombinedValidation" and e.get("core") is None]
            self.assertTrue(grp_evs and grp_evs[0].get("coFingerprint"), "_backoff_p5_group must record coFingerprint!")

        # 3. Abnormality 3: Phase 2 crash resume checkpoints phase2BestPass + baseline IPC/stretch
        #    and honors phase2CrashCeil so roughLimit never overwrites adaptive crash backoff!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn3-p2resume-") as td:
            probes_after_reboot: list[int] = []
            restarted = {"flag": False}

            class Phase2CrashCheckSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    if restarted["flag"] and core == 0:
                        probes_after_reboot.append(offset)
                    return super().isolate_co(core, offset)

            # Preferred Core 0 steps -3, -6, -9, -12 (passes & checkpoints phase2BestPass=-12), then HARD CRASHES at -14!
            # Recovery sets phase2CrashCeil = -14 + 3 = -11 -> resume MUST NOT re-probe 0/-3/-6/-9 or commit -12!
            sim_p2 = Phase2CrashCheckSim(
                true_limits=[-12, -20],
                stretch_knees=[-12, -20],
                hard_crash_core=0,
                hard_crash_at_or_below=-14,
            )
            o_p2a = UndervoltyOrchestrator(data_root=td, backend=sim_p2, profile_name="Standard", use_watchdog=False)
            o_p2a.prof["binStressSec"] = 0.05
            st_p2 = o_p2a._init_fresh_state(sim_p2.info())
            st_p2["baseline"] = {"ramGatePassed": True}
            st_p2["currentPhase"] = "Phase2_BinarySearch"
            o_p2a.state = st_p2
            o_p2a.save_state()
            with self.assertRaises(SystemError):
                o_p2a._phase2_binary_search()

            # Checkpointed phase2BestPass & baseline IPC/stretch survived the hard crash on disk!
            st_disk = load_state_resilient(td, repair=False)
            self.assertEqual(st_disk["cores"]["0"]["phase2BestPass"], -12)
            self.assertIsNotNone(st_disk["cores"]["0"]["baselineIpcMilli"])
            self.assertIsNotNone(st_disk["cores"]["0"]["baselineStretchPpm"])

            # Resume: recovers crash -> phase2CrashCeil = -11 -> probes ONLY -11 (never 0/-3/-6/-9 or -12)!
            restarted["flag"] = True
            o_p2b = UndervoltyOrchestrator(data_root=td, backend=sim_p2, profile_name="Standard", use_watchdog=False)
            o_p2b.prof["binStressSec"] = 0.05
            o_p2b.state = load_state_resilient(td, repair=True)
            o_p2b._recover_from_precommit_crash()
            self.assertEqual(o_p2b.state["cores"]["0"]["phase2CrashCeil"], -11)
            o_p2b._phase2_binary_search()
            self.assertEqual(o_p2b.state["cores"]["0"]["roughLimit"], -11, f"roughLimit overwrote phase2CrashCeil=-11!")
            self.assertEqual(probes_after_reboot, [-11], f"Resume restarted from CO=0 or probed past crash ceiling: {probes_after_reboot}")

        # 3b. Phase 2 crash where phase2BestPass (-10) is ABOVE phase2CrashCeil (-12): resumes from -10 (no re-walk from 0)!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn3-p2resume2-") as td:
            probes_c1: list[int] = []
            resumed2 = {"flag": False}

            class Phase2ResumeAnchorSim(SimHardwareBackend):
                def isolate_co(self, core: int, offset: int):
                    if resumed2["flag"] and core == 1:
                        probes_c1.append(offset)
                    return super().isolate_co(core, offset)

            # Non-preferred Core 1 (1 CCD, 2 cores -> Core 0 pref, Core 1 non-pref) steps -5, -10 (passes), crashes at -15!
            # Recovery sets phase2CrashCeil = -15 + 3 = -12 while keeping phase2BestPass = -10!
            sim_p2b = Phase2ResumeAnchorSim(
                true_limits=[-20, -14],
                stretch_knees=[-20, -14],
                hard_crash_core=1,
                hard_crash_at_or_below=-15,
            )
            o_p2c = UndervoltyOrchestrator(data_root=td, backend=sim_p2b, profile_name="Standard", use_watchdog=False)
            o_p2c.prof["binStressSec"] = 0.05
            st_p2c = o_p2c._init_fresh_state(sim_p2b.info())
            st_p2c["baseline"] = {"ramGatePassed": True}
            st_p2c["currentPhase"] = "Phase2_BinarySearch"
            st_p2c["cores"]["0"]["phase2Done"] = True
            st_p2c["cores"]["0"]["roughLimit"] = -18
            o_p2c.state = st_p2c
            o_p2c.save_state()
            with self.assertRaises(SystemError):
                o_p2c._phase2_binary_search()

            resumed2["flag"] = True
            o_p2d = UndervoltyOrchestrator(data_root=td, backend=sim_p2b, profile_name="Standard", use_watchdog=False)
            o_p2d.prof["binStressSec"] = 0.05
            o_p2d.state = load_state_resilient(td, repair=True)
            o_p2d._recover_from_precommit_crash()
            self.assertEqual(o_p2d.state["cores"]["1"]["phase2BestPass"], -10)
            self.assertEqual(o_p2d.state["cores"]["1"]["phase2CrashCeil"], -12)
            o_p2d._phase2_binary_search()
            self.assertEqual(o_p2d.state["cores"]["1"]["roughLimit"], -12)
            self.assertNotIn(0, probes_c1, f"Should reuse baseline IPC/stretch without re-probing 0: {probes_c1}")
            self.assertNotIn(-5, probes_c1, f"Should resume from phase2BestPass=-10 without re-probing -5: {probes_c1}")
            self.assertNotIn(-10, probes_c1, f"Should resume from phase2BestPass=-10 without re-probing -10: {probes_c1}")

        # 4, 5, 6. Phase 0/7 cool 1T-before-MT ordering, Phase 7 log + archive phase7AbSummary,
        #          stale Phase 3 lastEffectiveMhz refresh, peakSingleCoreMhz across top-CPPC & deepest CCD1,
        #          dynamic Markdown section numbering, and clean .uvprofile.json updatedUtc & exports!
        with tempfile.TemporaryDirectory(prefix="uv-test-abn456-") as td:
            p0_order: list[str] = []
            p7_order: list[str] = []
            stage_tag = {"cur": "p0"}

            class OrderAndPeakSim(SimHardwareBackend):
                def bench(self, core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None, os_cpus=None):
                    lbl = "all" if all_cores else f"core:{core}"
                    if stage_tag["cur"] == "p0":
                        p0_order.append(lbl)
                    elif stage_tag["cur"] == "p7":
                        p7_order.append(lbl)
                    res = super().bench(core=core, all_cores=all_cores, duration_sec=duration_sec, threads_per_core=threads_per_core, watchdog=watchdog, os_cpus=os_cpus)
                    # Make deepest-tuned CCD1 Core 10 (peak_cand_core) boost to 5948.4 MHz in P7 (and 5945.2 MHz in standalone A/B),
                    # while other cores cap below 5910 MHz and top-CPPC Core 8 (CO=-10) hits 5880 MHz.
                    if not all_cores:
                        if core == 10 and self.current_co.get(10, 0) <= -30:
                            res["effectiveMhz"] = 5890.0 if stage_tag["cur"] != "ab" else 5885.0
                            res["peakEffectiveMhz"] = 5948.4 if stage_tag["cur"] != "ab" else 5945.2
                            res["peakReportedMhz"] = 5950.0
                        elif core == 8 and self.current_co.get(8, 0) < 0:
                            res["effectiveMhz"] = 5810.0
                            res["peakEffectiveMhz"] = 5880.0
                            res["peakReportedMhz"] = 5900.0
                        else:
                            res["effectiveMhz"] = min(float(res.get("effectiveMhz", 5600.0)), 5820.0)
                            res["peakEffectiveMhz"] = min(float(res.get("peakEffectiveMhz", 5700.0)), 5910.0)
                    return res

            sim_456 = OrderAndPeakSim(true_limits=[-36] * 8 + [-12, -14] + [-36] * 6, dual_ccd=True, hard_crash_core=-1, cs_med_limit=0, cs_high_limit=0, cs_max_limit=0)
            o_456 = UndervoltyOrchestrator(data_root=td, backend=sim_456, profile_name="SelfTest", use_watchdog=False)
            o_456.state = o_456._init_fresh_state(sim_456.info())
            o_456._phase0_baseline()
            # Phase 0 MUST run cool Single-Core BEFORE All-Core!
            self.assertEqual(p0_order[-1], "all", f"Phase 0 must run All-Core LAST after cool Single-Core: {p0_order}")
            self.assertEqual(p0_order[0], "core:8", f"Phase 0 must run top CPPC core (Core 8) first: {p0_order[:3]}")

            # Populate stale Phase 3 clocks & final COs (Core 8=-10, Core 10..15=-34) and run Phase 7
            for cid in o_456.state["cores"]:
                i = int(cid)
                co_v = -10 if i == 8 else (-12 if i == 9 else -34)
                o_456.state["cores"][cid]["finalRecommendedCo"] = co_v
                o_456.state["cores"][cid]["discoveredFinalCo"] = co_v
                o_456.state["cores"][cid]["lastEffectiveMhz"] = 5100.0
                o_456.state["cores"][cid]["lastStretchPpm"] = 995000
            o_456.state["curveShaper"].update({"done": True, "tuned": False, "spec": "", "probeVerified": False, "skippedReason": "Zero cap"})
            self.assertEqual(select_peak_boost_candidate_core(o_456.state), 10)  # Deepest (-34) highest-CPPC on CCD1!

            stage_tag["cur"] = "p7"
            o_456._phase7_final_benchmark_and_export()
            self.assertEqual(p7_order[-1], "all", f"Phase 7 must run All-Core LAST after cool Single-Core: {p7_order}")
            self.assertEqual(p7_order[:2], ["core:8", "core:10"], f"Phase 7 must benchmark top_core & peak_cand_core first: {p7_order[:3]}")

            # Abnormality 5: Stale Phase 3 lastEffectiveMhz (5100) refreshed to Phase 7 tuned measurement!
            self.assertEqual(o_456.state["cores"]["10"]["lastEffectiveMhz"], 5890.0)
            self.assertEqual(o_456.state["cores"]["10"]["lastPeakEffectiveMhz"], 5948.4)
            self.assertGreater(o_456.state["cores"]["10"]["lastStretchPpm"], 999000)

            # Abnormality 4: Phase 7 logged A/B summary, archived phase7AbSummary, & surfaced peakSingleCoreMhz=5948.4 (C10)!
            ab7 = o_456.state["abSummary"]
            self.assertEqual(ab7["peakSingleCoreMhz"], 5948.4)
            self.assertEqual(ab7["peakSingleCoreIndex"], 10)
            self.assertEqual(o_456.state["phase7AbSummary"]["peakSingleCoreMhz"], 5948.4)
            with open(o_456.log_file, encoding="utf-8") as lf:
                log_txt = lf.read()
            self.assertIn("Phase 7 A/B Summary:", log_txt)
            self.assertIn("5948.4 MHz (C10)", log_txt)

            # Abnormality 6: Dynamic Markdown section numbering (no CS -> ## 1., ## 2., ## 3. with ZERO gap!)
            with open(o_456.state["exports"]["markdownReportPath"], encoding="utf-8") as mf:
                md_no_cs = mf.read()
            headings = [ln for ln in md_no_cs.splitlines() if ln.startswith("## ")]
            self.assertEqual(
                [h.split(".")[0] for h in headings],
                ["## 1", "## 2", "## 3"],
                f"Markdown section numbering skipped a number when CS untuned: {headings}",
            )
            self.assertIn("5948.4 MHz", md_no_cs)

            # Abnormality 6b: .uvprofile.json has fresh updatedUtc == savedUtc and clean populated exports metadata!
            with open(o_456.state["exports"]["profilePath"], encoding="utf-8") as pf:
                prof_disk = json.load(pf)
            self.assertEqual(prof_disk["state"]["updatedUtc"], prof_disk["savedUtc"])
            self.assertTrue(prof_disk["state"]["exports"].get("uv1Code", "").startswith("UV1:"))
            self.assertTrue(prof_disk["state"]["exports"].get("profilePath"))
            self.assertNotIn("exportError", prof_disk["state"]["exports"])

            # TUI surfaces Peak Single-Core Boost cleanly
            tui_pk = render_dashboard_frame(td, sim_456.info(), {}, o_456.state, 8484)
            self.assertIn("Peak:", tui_pk)
            self.assertIn("5948 MHz", tui_pk)

            # Standalone A/B updates abSummary & refreshes core clocks while preserving phase7AbSummary!
            stage_tag["cur"] = "ab"
            ab_res = o_456.run_benchmark_ab_only()
            self.assertTrue(ab_res["ok"])
            st_post_ab = load_state_resilient(td, repair=False)
            self.assertEqual(st_post_ab["phase7AbSummary"]["peakSingleCoreMhz"], 5948.4)
            self.assertEqual(st_post_ab["abSummary"]["peakSingleCoreMhz"], 5945.2)
            self.assertEqual(st_post_ab["abSummary"]["peakSingleCoreIndex"], 10)
            self.assertEqual(st_post_ab["cores"]["8"]["lastEffectiveMhz"], 5810.0)
            self.assertEqual(st_post_ab["cores"]["10"]["lastEffectiveMhz"], 5885.0)

    def test_ycruncher_ansi_table_timestamp_p2_thermal_tui_platform_and_hwctl_guards(self) -> None:
        """Regressions caught during deep adversarial review:
        - Real y-cruncher v0.8.7 ANSI+CR output, Fail: 0 tables, timestamp prefixes, & numbered startup menus.
        - _bisect_probe_workload canonicalization (ignores invalid suffixes, normalizes case).
        - Phase 2 THERMAL_LIMIT preserves already-verified best_pass instead of resetting to 0.
        - TUI merges updated state.hardware.platform (CPPC 0xFF badge).
        - uv-hwctl.c guards single_core_local to nthreads == 1U and matches snap_rep_mhz with FMA snap_eff_mhz.
        """
        # 1. Real y-cruncher v0.8.7 (24-ZN5 ~ Komari) ANSI + CR stdout with startup menu & colored failure
        yc_v087_fail_bkt = (
            " 11  \x1b[01;31mBKT  \x1b[01;37m \x1b[01;36mBasecase + Karatsuba  \x1b[01;32m27.8 KiB\n"
            " 18  \x1b[01;31mVT3  \x1b[01;37m \x1b[01;36mVector Transform (v3)  \x1b[01;32m126 MiB\n"
            "\x1b[01;37mIteration: \x1b[01;33m0\x1b[01;37m\n"
            "\rRunning BKT:     \x1b[39;49m\r\x1b[01;37mRunning BKT: \x1b[01;31mFailed\x1b[01;37m\n"
            "Total Errors: \x1b[01;31m1\x1b[01;37m\n"
        )
        self.assertEqual(parse_ycruncher_failing_subtest(yc_v087_fail_bkt), "BKT")
        self.assertIsNotNone(YCRUNCHER_ERROR_RE.search(strip_ansi_escapes(yc_v087_fail_bkt)))
        self.assertIsNone(YCRUNCHER_ERROR_RE.search(strip_ansi_escapes("Total Errors: \x1b[01;32m0\x1b[01;37m\n\x1b[01;37mRunning BKT: \x1b[01;32mPassed\x1b[01;37m")))

        # ANSI between "Test Failed:" and subtest token
        yc_ansi_fail = "\x1b[1;33mRunning: \x1b[1;36mBKT\x1b[0m\n\x1b[1;31mTest Failed: \x1b[1;33mBKT\x1b[0m\nTotal Errors: 1"
        self.assertEqual(parse_ycruncher_failing_subtest(yc_ansi_fail), "BKT")

        # Tabular summary with "Fail: 0" on passing tests MUST NOT falsely blame VT3!
        yc_table = (
            "VT3    Pass: 1    Fail: 0\n"
            "N63    Pass: 1    Fail: 0\n"
            "BKT    Pass: 0    Fail: 1\n"
            "Total Errors: 1\n"
        )
        self.assertEqual(parse_ycruncher_failing_subtest(yc_table), "BKT")

        # Timestamped execution lines after startup banner must override startup banner's last item!
        yc_ts = (
            "Running Tests:\n"
            "    BKT - Basecase Karatsuba\n"
            "    VT3 - Vector Transform 3\n"
            "00:00:00  Starting: VT3\n"
            "00:02:00  Passed: VT3\n"
            "00:02:00  Starting: BKT\n"
            "00:02:14  Coefficient mismatch!\n"
            "Total Errors: 1\n"
        )
        self.assertEqual(parse_ycruncher_failing_subtest(yc_ts), "BKT")

        # 2. _bisect_probe_workload canonicalizes valid subtests and drops invalid suffixes
        with tempfile.TemporaryDirectory(prefix="uv-test-canon-") as td:
            sim_c = SimHardwareBackend(true_limits=[-20, -20], arch_gen="Zen5", hard_crash_core=-1)
            orch_c = UndervoltyOrchestrator(data_root=td, backend=sim_c, profile_name="SelfTest", use_watchdog=False)
            orch_c.state = orch_c._init_fresh_state(sim_c.info())
            self.assertEqual(orch_c._bisect_probe_workload("ycruncher_kizuna", failed_subtest="bkt"), "bisect_ycruncher_komari:BKT")
            self.assertEqual(orch_c._bisect_probe_workload("ycruncher_kizuna", failed_subtest="sftv4"), "bisect_ycruncher_komari:SFTv4")
            self.assertEqual(orch_c._bisect_probe_workload("ycruncher_kizuna", failed_subtest="not_a_real_test"), "bisect_ycruncher_komari")

        # 3. Phase 2 THERMAL_LIMIT after an earlier pass MUST keep best_pass (never clobber to 0!)
        with tempfile.TemporaryDirectory(prefix="uv-test-p2thm-") as td:
            probed_thm: list[int] = []

            class ThermalAtDeepSim(SimHardwareBackend):
                def run_workload(self, workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                    off = self.current_co.get(core_index, 0)
                    if core_index == 0 and "ycruncher" in workload.lower():
                        probed_thm.append(off)
                        if off <= -15:
                            return {"passed": False, "workload": workload, "reason": "THERMAL_LIMIT", "smcaNewErrors": 0, "peakTempC": 99.0}
                    return super().run_workload(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope)

            sim_t = ThermalAtDeepSim(true_limits=[-30, -30], hard_crash_core=-1)
            orch_t = UndervoltyOrchestrator(data_root=td, backend=sim_t, profile_name="Standard", use_watchdog=False)
            orch_t.prof["binStressSec"] = 0.05
            st_t = orch_t._init_fresh_state(sim_t.info())
            st_t["baseline"] = {"ramGatePassed": True}
            st_t["currentPhase"] = "Phase2_BinarySearch"
            st_t["cores"]["1"]["phase2Done"] = True
            st_t["cores"]["1"]["roughLimit"] = -20
            orch_t.state = st_t
            orch_t.save_state()
            orch_t._phase2_binary_search()
            self.assertLess(
                orch_t.state["cores"]["0"]["roughLimit"],
                0,
                f"Phase 2 THERMAL_LIMIT at -15 must keep prior passing offset, not reset to 0 (probed={probed_thm})",
            )

        # 4. TUI header merges updated state["hardware"]["platform"] over boot-time hw_info
        with tempfile.TemporaryDirectory(prefix="uv-test-tuiplat-") as td:
            hw_stale = {
                "cpu": {"name": "AMD Ryzen 9 9950X3D", "archGeneration": "Zen5"},
                "platform": {"scalingDriver": "amd-pstate-epp", "governor": "powersave", "epp": "performance", "cppcBoostUnlocked": False, "nohzFullCpus": "1-31"},
                "pbo": {"fmaxMhz": 5950},
                "simMode": True,
            }
            st_fresh = {
                "status": "RUNNING",
                "profileName": "Overnight",
                "hardware": {"platform": {"cppcBoostUnlocked": True, "governor": "powersave", "epp": "performance"}},
                "cores": {},
                "progress": {"percentComplete": 25.0},
            }
            frame = render_dashboard_frame(td, hw_stale, {}, st_fresh, 8484)
            self.assertIn("CPPC: 0xFF (+PBO)", frame)

        # 5. C guardrails: single_core_local requires nthreads == 1U and uses snap_rep_mhz for FMA clock parity
        usb_root = os.path.abspath(os.path.join(APP_DIR, ".."))
        hwctl_c = open(os.path.join(usb_root, "tools", "uv-hwctl.c"), encoding="utf-8").read()
        self.assertIn("bool single_core_local = (is_single_core && fd >= 0 && nthreads == 1U);", hwctl_c)
        self.assertIn("double snap_rep_mhz = 0.0;", hwctl_c)

    def test_v340_stretch_isolation_killer_resume_bkt_tied_cppc_history_and_lottery(self) -> None:
        """v3.4.0 bare-metal & cross-ecosystem regression gates."""
        from undervolty_platform import (
            acquire_quiet_bench_lease,
            is_quiet_bench_active,
            reboot_system,
            release_quiet_bench_lease,
        )
        from undervolty_transfer import (
            compute_silicon_lottery_estimate,
            select_peak_boost_candidate_cores,
        )

        # 1. Phase 3: st_conf NEVER clamps eff_mhz down to 5700 MHz 2-CCD ceiling AND NEVER ratchets peak_eff_mhz above FMA!
        with tempfile.TemporaryDirectory(prefix="uv-test-v340-p3-") as td:
            class DualCcdStretchGuardSim(SimHardwareBackend):
                def bench(self, core=None, all_cores=False, duration_sec=0.5, threads_per_core=1, watchdog=None):
                    co = self.current_co.get(int(core or 0), 0)
                    if core == 0:
                        # 5800 MHz FMA steady-state; mild sppm dip at -5 triggers st_conf returning 5700 MHz 2-CCD!
                        if co == -5:
                            return {"ok": True, "passed": True, "scoreOpsPerSec": 180000.0, "effectiveMhz": 5800.0, "reportedMhz": 5800.0, "peakEffectiveMhz": 5925.0, "stretchValid": True, "stretchPpm": 995000, "stretchRatio": 0.995}
                        return {"ok": True, "passed": True, "scoreOpsPerSec": 180000.0, "effectiveMhz": 5800.0, "reportedMhz": 5800.0, "peakEffectiveMhz": 5925.0, "stretchValid": True, "stretchPpm": 999800, "stretchRatio": 0.9998}
                    else:
                        # Core 1: slight 1.1% FMA dip at -5 triggers st_conf returning 5950 MHz scalar burst -> MUST NOT ratchet peak_eff_mhz to 5950!
                        if co == -5:
                            return {"ok": True, "passed": True, "scoreOpsPerSec": 180000.0, "effectiveMhz": 5735.0, "reportedMhz": 5800.0, "peakEffectiveMhz": 5930.0, "stretchValid": True, "stretchPpm": 995000, "stretchRatio": 0.995}
                        return {"ok": True, "passed": True, "scoreOpsPerSec": 180000.0, "effectiveMhz": 5800.0, "reportedMhz": 5800.0, "peakEffectiveMhz": 5930.0, "stretchValid": True, "stretchPpm": 999800, "stretchRatio": 0.9998}

                def stretch(self, core: int, window_us: int = 250):
                    if core == 0:
                        return {"ok": True, "core": core, "reportedMhz": 5700.0, "effectiveMhz": 5700.0, "stretchPpm": 1000000, "stretchRatio": 1.0}
                    return {"ok": True, "core": core, "reportedMhz": 5950.0, "effectiveMhz": 5950.0, "stretchPpm": 1000000, "stretchRatio": 1.0}

            sim_g = DualCcdStretchGuardSim(true_limits=[-30, -30], hard_crash_core=-1)
            orch_g = UndervoltyOrchestrator(data_root=td, backend=sim_g, profile_name="SelfTest", use_watchdog=False)
            st_g = orch_g._init_fresh_state(sim_g.info())
            st_g["cores"]["0"]["roughLimit"] = -15
            st_g["cores"]["1"]["roughLimit"] = -15
            orch_g.state = st_g
            orch_g._phase3_clock_stretch()
            self.assertEqual(orch_g.state["cores"]["0"]["perfKnee"], -15, "5700 MHz 2-CCD st_conf must NOT falsely clamp Core 0 perfKnee!")
            self.assertEqual(orch_g.state["cores"]["1"]["perfKnee"], -15, "5950 MHz scalar st_conf must NOT ratchet peak_eff_mhz above 5800 MHz FMA!")
            pt0 = orch_g.state["cores"]["0"]["perfCurve"][-1]
            self.assertIn("scoreOpsPerSec", pt0)
            self.assertIn("stretchRatio", pt0)
            self.assertIn("peakEffectiveMhz", pt0)

        # 2. Phase 5 combined_rotate hard crash persists phase5KillerStage='rotate' & phase5KillerCore=13 across reboot
        with tempfile.TemporaryDirectory(prefix="uv-test-v340-p5kill-") as td:
            sim_k = SimHardwareBackend(true_limits=[-35] * 16, dual_ccd=True, hard_crash_core=-1)
            orch_k = UndervoltyOrchestrator(data_root=td, backend=sim_k, profile_name="Standard", use_watchdog=False)
            self.assertEqual(orch_k._bisect_probe_duration(), 18.0)
            st_k = orch_k._init_fresh_state(sim_k.info())
            st_k["currentPhase"] = "Phase5_CombinedValidation"
            co_map_16 = {i: -35 for i in range(16)}
            for cid_s in st_k["cores"]:
                st_k["cores"][cid_s]["deepIsolatedLimit"] = -35
                st_k["cores"][cid_s]["combinedLimit"] = -35
            orch_k.state = st_k
            orch_k.write_precommit(
                "Phase5_CombinedValidation",
                13,
                -35,
                "combined_rotate",
                {"coMap": co_map_16, "coFingerprint": format_co_map_fingerprint(co_map_16) + "|rot=13"},
            )
            orch_k._recover_from_precommit_crash()
            self.assertEqual(orch_k.state.get("phase5KillerStage"), "rotate")
            self.assertEqual(orch_k.state.get("phase5KillerCore"), 13)

            # Verify next Phase 5 run tests rotate on Core 13 FIRST before all_core!
            first_wl: list[tuple[str, int]] = []
            orig_rw = sim_k.run_workload

            def _spy_rw(workload, os_cpus, core_index, duration_sec, max_temp_c=92.0, watchdog=None, c0_scope=None):
                first_wl.append((workload, int(core_index)))
                return orig_rw(workload, os_cpus, core_index, duration_sec, max_temp_c, watchdog, c0_scope)

            sim_k.run_workload = _spy_rw  # type: ignore[method-assign]
            orch_k.prof["combinedSec"] = 0.05
            orch_k.profile_name = "SelfTest"
            orch_k.state["curveShaper"]["done"] = True
            orch_k._phase5_combined_and_curve_shaper()
            self.assertEqual(first_wl[0], ("mprime_sse_huge", 13), f"Expected rotate Core 13 first, got {first_wl[:3]}")
            self.assertNotIn("phase5KillerStage", orch_k.state)

        # 3. 30s Phase 5/6 subset_ycruncher_kizuna config includes BOTH VT3 and BKT!
        cfg_30 = build_ycruncher_stress_cfg("subset_ycruncher_kizuna", [0, 1], 30.0)
        self.assertIn('"VT3"', cfg_30)
        self.assertIn('"BKT"', cfg_30)
        self.assertIn('"N63"', cfg_30)
        self.assertIn('"BBP"', cfg_30)

        # 4. Tied-#1 CPPC C9 + deepest-CO C10 selection, PLL preservation (5925.0 != 5934.8), & SVI3 VID delta
        st_9950 = {
            "status": "COMPLETED",
            "profileName": "Standard",
            "completedUtc": "2026-12-28T22:23:15.072058Z",
            "hardware": {"cpuName": "AMD Ryzen 9 9950X3D 16-Core Processor", "cpuid": "0x00B40F40", "archGeneration": "Zen5", "isX3d": True, "physicalCores": 16, "ccds": 2, "effectiveMaxTempC": 95.0, "mbVendor": "ASUSTeK", "mbName": "ROG STRIX X870E-E"},
            "curveShaper": {"supported": True, "tuned": True, "spec": "med:0,-3,-3"},
            "cores": {
                str(i): {
                    "logicalCore": i, "ccd": 0 if i < 8 else 1, "physicalSlot": i % 8,
                    "cppcPerfRank": 236 if i in (8, 9) else (216 if i == 10 else 190),
                    "finalRecommendedCo": -13 if i == 8 else (-20 if i == 9 else (-34 if i == 10 else -33)),
                }
                for i in range(16)
            },
            "baseline": {
                "allCoreBench": {"totalScoreOpsPerSec": 2634605947.5, "effectiveMhz": 5352.9, "peakTempC": 76.1, "loadVidV": 1.215},
                "singleCoreBench": {"core": 8, "totalScoreOpsPerSec": 178115685.0, "effectiveMhz": 5707.1, "peakEffectiveMhz": 5846.3, "peakReportedMhz": 5850.0, "peakTempC": 62.0},
                "perCoreBench": {"10": {"core": 10, "effectiveMhz": 5645.7, "peakEffectiveMhz": 5751.3, "peakReportedMhz": 5750.0}},
            },
            "finalBench": {
                "topBoostCore": 8,
                "allCoreBench": {"totalScoreOpsPerSec": 2723175758.0, "effectiveMhz": 5511.6, "peakTempC": 66.0, "loadVidV": 1.150},
                "singleCoreBench": {"core": 8, "totalScoreOpsPerSec": 179839598.0, "effectiveMhz": 5759.7, "peakEffectiveMhz": 5921.3, "peakReportedMhz": 5925.0, "peakTempC": 54.6},
                "peakBoostCore": 10,
                "peakBoostBench": {"core": 10, "effectiveMhz": 5817.2, "peakEffectiveMhz": 5934.8, "peakReportedMhz": 5925.0},
                "perCoreBench": {"10": {"core": 10, "effectiveMhz": 5817.2, "peakEffectiveMhz": 5934.8, "peakReportedMhz": 5925.0}},
            },
        }
        cands = select_peak_boost_candidate_cores(st_9950, top_core=8)
        self.assertEqual(cands, [9, 10], f"Expected tied-#1 C9 and deepest C10, got {cands}")
        ab_9950 = compute_ab_summary(st_9950)
        self.assertIsNotNone(ab_9950)
        self.assertEqual(ab_9950["peakSingleCoreMhz"], 5934.8)
        self.assertEqual(ab_9950["peakSingleCoreReportedMhz"], 5925.0, "peakReportedMhz must stay 5925.0 PLL, not be overwritten by 5934.8 eff!")
        self.assertEqual(ab_9950["loadVidDeltaMv"], -65.0)

        # 5. Deterministic Silicon Lottery rank, non-overwriting run_history.json, collision-safe slugs, Curve Shaper HTML & live nohz_full=""
        lot = compute_silicon_lottery_estimate(st_9950)
        self.assertIsNotNone(lot)
        self.assertEqual(lot["tier"], "Diamond Silicon")
        self.assertGreaterEqual(lot["percentile"], 92)

        with tempfile.TemporaryDirectory(prefix="uv-test-v340-hist-") as td:
            ex1 = export_all_usb_artifacts(td, st_9950)
            html_txt = open(ex1["htmlReportPath"], encoding="utf-8").read()
            self.assertIn("Zen 5 Curve Shaper", html_txt)
            self.assertIn("med:0,-3,-3", html_txt)
            self.assertIn("Diamond Silicon", html_txt)
            self.assertIn("-65 mV", html_txt)
            hist_path = os.path.join(td, "state", "run_history.json")
            self.assertTrue(os.path.isfile(hist_path))
            # Second distinct run with same profile & same Avg CO gets a timestamped slug without overwriting the first!
            st_run2 = json.loads(json.dumps(st_9950))
            st_run2["completedUtc"] = "2026-12-29T04:00:00.000000Z"
            st_run2["cores"]["8"]["finalRecommendedCo"] = -14
            st_run2["cores"]["9"]["finalRecommendedCo"] = -19
            ex2 = export_all_usb_artifacts(td, st_run2)
            self.assertNotEqual(ex1["profilePath"], ex2["profilePath"])
            self.assertTrue(os.path.isfile(ex1["profilePath"]) and os.path.isfile(ex2["profilePath"]))
            hist_arr = json.loads(open(hist_path, encoding="utf-8").read())
            self.assertEqual(len(hist_arr), 2)

            # Live nohzFullCpus="" (GRUB Entry #2) MUST NOT be overwritten by stale state.json nohzFullCpus="1-31"!
            hw_e2 = {"cpu": {"name": "AMD Ryzen 9 9950X3D", "archGeneration": "Zen5"}, "platform": {"scalingDriver": "amd-pstate-epp", "governor": "powersave", "epp": "performance", "nohzFullCpus": ""}, "simMode": True}
            st_old_e1 = {"status": "COMPLETED", "hardware": {"platform": {"nohzFullCpus": "1-31", "cppcBoostUnlocked": True}}, "cores": {}}
            frame_e2 = render_dashboard_frame(td, hw_e2, {}, st_old_e1, 8484)
            self.assertIn("nohz_full: none", frame_e2)
            self.assertNotIn("nohz_full: 1-31", frame_e2)

            # Quiet-bench lease lifecycle & dry-run clean reboot
            lease_p = acquire_quiet_bench_lease(2.0, path=os.path.join(td, "qb.json"))
            self.assertTrue(is_quiet_bench_active(lease_p))
            release_quiet_bench_lease(lease_p)
            self.assertFalse(is_quiet_bench_active(lease_p))
            rb = reboot_system(dry_run=True)
            self.assertTrue(rb["ok"] and rb["dryRun"])

    def test_usb_dirty_bit_root_cause_ram_lock_quiesce_and_init_tmp_logs(self) -> None:
        """Verify FAT32 dirty-bit root-cause fixes:
        1. init redirects undervolty_web.py & --boot-auto-resume logs to /tmp (zero persistent FDs on /mnt/usb).
        2. OrchestratorLock places runtime PID lockfile in /tmp keyed by sha1(realpath(data_root))[:12],
           keeping parallel data_roots isolated and falling back to state_dir if /tmp is unwritable.
        3. quiesce_usb_mounts_readonly() redirects self fd 1/2 off /mnt/usb, SIGTERMs other holders
           (excluding self and PID 1), syncs before & after, and tries umount + remount,ro (+ busybox).
        """
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        init_path = os.path.join(usb_os_root, "init", "init")
        with open(init_path, "rb") as rf:
            init_raw = rf.read()
        self.assertNotIn(b"\r", init_raw, "usb-os/init/init must remain strictly LF-only!")
        init_txt = init_raw.decode("utf-8")
        self.assertIn(">/tmp/undervolty-web.log 2>&1 &", init_txt)
        self.assertIn(">>/tmp/undervolty-boot-resume.log 2>&1 &", init_txt)
        self.assertNotIn('>"$DATA_ROOT/logs/web.log"', init_txt)
        self.assertNotIn('>>"$DATA_ROOT/logs/boot_resume.log"', init_txt)

        # RAM-backed lockfile isolation, realpath canonicalization, and fallback when /tmp unwritable
        with tempfile.TemporaryDirectory(prefix="uv-test-ramlock-a-") as td1, \
             tempfile.TemporaryDirectory(prefix="uv-test-ramlock-b-") as td2:
            expected_hash1 = hashlib.sha1(os.path.realpath(td1).encode("utf-8")).hexdigest()[:12]
            expected_lock1 = os.path.join("/tmp", f"undervolty-orch-{expected_hash1}.lock")
            lock1 = OrchestratorLock(td1)
            lock2 = OrchestratorLock(td2)
            self.assertEqual(lock1.lock_path, expected_lock1)
            self.assertNotEqual(lock1.lock_path, lock2.lock_path)
            self.assertTrue(lock1.lock_path.startswith("/tmp/undervolty-orch-"))

            # Symlink to td1 must resolve to the exact same lockfile path via realpath()
            sym_td1 = os.path.join(td2, "link_to_td1")
            os.symlink(td1, sym_td1)
            self.assertEqual(get_orchestrator_lock_path(sym_td1), expected_lock1)

            # UndervoltyOrchestrator uses the exact same RAM lockfile
            sim_l = SimHardwareBackend(true_limits=[-20, -20], hard_crash_core=-1)
            orch_l = UndervoltyOrchestrator(data_root=td1, backend=sim_l, profile_name="SelfTest", use_watchdog=False)
            self.assertEqual(orch_l.run_lock.lock_path, expected_lock1)

            self.assertTrue(lock1.acquire())
            try:
                # Zero orchestrator.lock file ever created inside $DATA_ROOT/state!
                self.assertFalse(os.path.exists(os.path.join(td1, "state", "orchestrator.lock")))
                self.assertTrue(os.path.isfile(expected_lock1))
                self.assertTrue(is_orchestrator_running(td1))
                self.assertTrue(is_orchestrator_running(sym_td1))
                self.assertFalse(is_orchestrator_running(td2))
                self.assertFalse(OrchestratorLock(td1).acquire())
                # Parallel data_root acquires cleanly without interfering
                self.assertTrue(lock2.acquire())
                try:
                    self.assertTrue(is_orchestrator_running(td2))
                finally:
                    lock2.release()
            finally:
                lock1.release()
            self.assertFalse(is_orchestrator_running(td1))
            if os.path.exists(expected_lock1):
                os.unlink(expected_lock1)
            if os.path.exists(lock2.lock_path):
                os.unlink(lock2.lock_path)

            # Fallback to state_dir when /tmp is unavailable/unwritable
            no_tmp = os.path.join(td1, "missing_tmp")
            fb_path = get_orchestrator_lock_path(td1, tmp_dir=no_tmp)
            self.assertEqual(fb_path, os.path.join(os.path.abspath(td1), "state", "orchestrator.lock"))
            fb_lock = OrchestratorLock(td1, tmp_dir=no_tmp)
            self.assertTrue(fb_lock.acquire())
            try:
                self.assertTrue(os.path.isfile(fb_path))
                self.assertTrue(is_orchestrator_running(td1, tmp_dir=no_tmp))
            finally:
                fb_lock.release()
            self.assertFalse(is_orchestrator_running(td1, tmp_dir=no_tmp))

        # quiesce_usb_mounts_readonly() self fd 1/2 redirect, /proc/[0-9]*/fd/* SIGTERM, sync & fallback chain
        with tempfile.TemporaryDirectory(prefix="uv-test-quiesce-") as td_proc:
            self_pid = os.getpid()
            for rel_dir in (
                "self/fd",
                "1/fd",
                f"{self_pid}/fd",
                "4242/fd",
                "5151/fd",
                "6000/fd",
            ):
                os.makedirs(os.path.join(td_proc, rel_dir), exist_ok=True)
            os.symlink("/mnt/usb/undervolty/logs/web.log", os.path.join(td_proc, "self/fd/1"))
            os.symlink("/dev/tty1", os.path.join(td_proc, "self/fd/2"))
            os.symlink("/mnt/usb/undervolty/state/state.json", os.path.join(td_proc, "1/fd/3"))
            os.symlink("/mnt/usb/undervolty/state/state.json", os.path.join(td_proc, f"{self_pid}/fd/4"))
            os.symlink("/mnt/usb/undervolty/logs/rogue.log", os.path.join(td_proc, "4242/fd/5"))
            os.symlink("/mnt/usb/undervolty/state/orphan.tmp (deleted)", os.path.join(td_proc, "5151/fd/6"))
            os.symlink("/tmp/undervolty-web.log", os.path.join(td_proc, "6000/fd/7"))

            mounts_sample = (
                "tmpfs /tmp tmpfs rw,relatime 0 0\n"
                "/dev/sdb2 /mnt/usb vfat rw,noatime,flush,umask=0000 0 0\n"
            )
            events: list[tuple] = []
            duped_fds: list[int] = []
            killed_pids: list[tuple[int, int]] = []
            cmds_seen: list[list[str]] = []

            def fake_dup2(src_fd: int, dst_fd: int) -> None:
                duped_fds.append(dst_fd)
                events.append(("dup2", dst_fd))

            def fake_kill(pid: int, sig: int) -> None:
                killed_pids.append((pid, sig))
                events.append(("kill", pid, sig))
                pdir = os.path.join(td_proc, str(pid))
                if os.path.isdir(pdir):
                    shutil.rmtree(pdir)

            def fake_sync() -> None:
                events.append(("sync",))

            def fake_run(cmd, **kwargs):
                cmds_seen.append(list(cmd))
                events.append(("cmd", list(cmd)))
                # Fail umount / busybox umount / mount, succeed on busybox mount -o remount,ro!
                if cmd == ["busybox", "mount", "-o", "remount,ro", "/mnt/usb"]:
                    return subprocess.CompletedProcess(cmd, 0)
                return subprocess.CompletedProcess(cmd, 1)

            with mock.patch("undervolty_platform.os.dup2", side_effect=fake_dup2), \
                 mock.patch("undervolty_platform.os.kill", side_effect=fake_kill), \
                 mock.patch("undervolty_platform.os.sync", side_effect=fake_sync), \
                 mock.patch("undervolty_platform.subprocess.run", side_effect=fake_run):
                rem = quiesce_usb_mounts_readonly(mounts_text=mounts_sample, proc_root=td_proc, term_wait_sec=0.2)

            self.assertEqual(rem, ["/mnt/usb"])
            # Redirected ONLY fd 1 (under /mnt/usb), NOT fd 2 (/dev/tty1)!
            self.assertEqual(duped_fds, [1])
            # Sent SIGTERM ONLY to 4242 & 5151 (never PID 1, never self_pid, never 6000 in /tmp)!
            self.assertEqual(killed_pids, [(4242, signal.SIGTERM), (5151, signal.SIGTERM)])
            self.assertEqual(
                cmds_seen,
                [
                    ["umount", "/mnt/usb"],
                    ["busybox", "umount", "/mnt/usb"],
                    ["mount", "-o", "remount,ro", "/mnt/usb"],
                    ["busybox", "mount", "-o", "remount,ro", "/mnt/usb"],
                ],
            )
            # Order invariant: dup2 & kill happen BEFORE first sync, which happens BEFORE mount cmds, followed by final sync!
            sync_indices = [i for i, e in enumerate(events) if e == ("sync",)]
            cmd_indices = [i for i, e in enumerate(events) if e[0] == "cmd"]
            self.assertGreaterEqual(len(sync_indices), 2)
            self.assertLess(events.index(("dup2", 1)), sync_indices[0])
            self.assertLess(events.index(("kill", 4242, signal.SIGTERM)), sync_indices[0])
            self.assertLess(sync_indices[0], cmd_indices[0])
            self.assertGreater(sync_indices[-1], cmd_indices[-1])

    def test_web_handle_error_suppresses_benign_disconnects_and_completed_bios_first_guidance(self) -> None:
        """Verify ReusableThreadingHTTPServer.handle_error silences benign client disconnects while
        delegating unexpected errors, and verify COMPLETED BIOS-only guidance in Web SPA & TUI."""
        with tempfile.TemporaryDirectory(prefix="uv-test-web-ux-") as td:
            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            try:
                # 1. Benign disconnects (ConnectionResetError, BrokenPipeError, TimeoutError) produce ZERO traceback
                for benign_exc in (
                    ConnectionResetError(104, "Connection reset by peer"),
                    BrokenPipeError(32, "Broken pipe"),
                    TimeoutError("timed out"),
                ):
                    err_buf = io.StringIO()
                    with mock.patch("sys.stderr", err_buf):
                        try:
                            raise benign_exc
                        except Exception:
                            srv.handle_error(None, ("127.0.0.1", 55555))
                    self.assertEqual(
                        err_buf.getvalue(),
                        "",
                        f"Benign {type(benign_exc).__name__} must be silently suppressed, got: {err_buf.getvalue()!r}",
                    )

                # 2. Unexpected runtime errors still delegate to super().handle_error()
                err_buf_real = io.StringIO()
                with mock.patch("sys.stderr", err_buf_real):
                    try:
                        raise RuntimeError("unexpected_server_bug")
                    except Exception:
                        srv.handle_error(None, ("127.0.0.1", 55556))
                self.assertIn("unexpected_server_bug", err_buf_real.getvalue())

                # 3. Web SPA COMPLETED BIOS-only Option 1 vs Windows App Option 2 + zero innerHTML
                spa_html = render_spa_html(ctx)
                self.assertNotIn("innerHTML", spa_html)
                with open(os.path.join(APP_DIR, "undervolty_web.py"), encoding="utf-8") as wf:
                    web_src = wf.read()
                self.assertNotIn("innerHTML", web_src)
                self.assertIn("Option 1 — Permanent UEFI BIOS (No Windows App Needed — Works on Any OS)", spa_html)
                self.assertIn("Option 2 — Windows Undervolty App (1-Click Software Apply &amp; Cloud Lottery)", spa_html)
                self.assertIn("Phone BIOS Guide", spa_html)
                self.assertIn("Reboot to BIOS", spa_html)
                self.assertIn(".uvprofile.json", spa_html)
                self.assertIn("UV1:", spa_html)
                self.assertIn("8-char Cloud Code", spa_html)
                self.assertLess(
                    spa_html.index("Option 1 — Permanent UEFI BIOS"),
                    spa_html.index("Option 2 — Windows Undervolty App"),
                    "BIOS-only Option 1 must appear before Windows App Option 2!",
                )
            finally:
                srv.server_close()

            # 4. Monitor TUI COMPLETED screen Option 1 (BIOS-only, Any OS) vs Option 2 (Windows App)
            sim = SimHardwareBackend(true_limits=[-24, -22, -26, -20], hard_crash_core=-1)
            orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
            st_done = orch.run(fresh=True)
            self.assertEqual(st_done["status"], "COMPLETED")
            tui_done = render_dashboard_frame(td, sim.info(), {}, st_done, 8484)
            self.assertIn("Option 1 — Permanent ASUS UEFI BIOS (No Windows App Needed — Works on Any OS)", tui_done)
            self.assertIn("Phone BIOS QR", tui_done)
            self.assertIn("Reboot to BIOS", tui_done)
            self.assertIn("Option 2 — Windows Undervolty App (1-Click Software Apply & Cloud Lottery)", tui_done)
            self.assertIn("1-click Auto-Import", tui_done)
            self.assertIn(".uvprofile.json", tui_done)
            self.assertIn("UV1:", tui_done)
            self.assertIn("8-Char Cloud Code", tui_done)
            self.assertLess(
                tui_done.index("Option 1 — Permanent ASUS UEFI BIOS"),
                tui_done.index("Option 2 — Windows Undervolty App"),
                "TUI BIOS-only Option 1 must appear before Windows App Option 2!",
            )

    def test_usb_telemetry_chiph_pii_consent_live_d1_sync_and_web_api(self) -> None:
        """Verify telemetry_consent.json persistence, deterministic DMI-anchored chipHash,
        strict PII sanitizer, mock D1 POST /api/v1/telemetry live cohort sync in Phase 7 & A/B Bench,
        and Web /api/telemetry/consent + /api/telemetry/sync endpoints."""
        received_bodies: list[dict] = []

        class _MockTelemetryHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def do_POST(self):
                ln = int(self.headers.get("Content-Length", "0") or "0")
                raw = self.rfile.read(ln).decode("utf-8")
                body = json.loads(raw)
                received_bodies.append(body)
                resp = {
                    "ok": True,
                    "siliconLottery": {
                        "percentile": 94,
                        "topPercent": 6,
                        "tier": "Diamond Silicon",
                        "liveSampleCount": 42,
                        "cohortLabel": body.get("cpuName", "AMD Ryzen 9 9950X3D"),
                        "cohortType": "exact_cpu",
                    },
                }
                out = json.dumps(resp).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        mock_srv = http.server.HTTPServer(("127.0.0.1", 0), _MockTelemetryHandler)
        mock_port = mock_srv.server_address[1]
        mock_th = threading.Thread(target=mock_srv.serve_forever, daemon=True)
        mock_th.start()
        endpoint = f"http://127.0.0.1:{mock_port}/api/v1/telemetry"

        try:
            with tempfile.TemporaryDirectory(prefix="uv-test-telem-") as td, \
                 tempfile.TemporaryDirectory(prefix="uv-test-dmi-") as dmi_dir:
                raw_uuid = "A1B2C3D4-5555-6666-7777-DEADBEEF1234"
                with open(os.path.join(dmi_dir, "product_uuid"), "w", encoding="utf-8") as uf:
                    uf.write(raw_uuid + "\n")

                # 1. Default consent is opted out; set_telemetry_consent persists cleanly
                c0 = get_telemetry_consent(td)
                self.assertFalse(c0["hasDecision"])
                self.assertFalse(c0["optedIn"])
                c1 = set_telemetry_consent(td, True, source="USB_Appliance")
                self.assertTrue(c1["optedIn"])
                self.assertEqual(c1["source"], "USB_Appliance")
                with open(os.path.join(td, "state", "telemetry_consent.json"), encoding="utf-8") as cf:
                    consent_disk = json.load(cf)
                self.assertEqual(consent_disk["optedIn"], True)
                self.assertEqual(consent_disk["source"], "USB_Appliance")

                # 2. Deterministic hardware-anchored chipHash matches exact SHA256 specification
                sim = SimHardwareBackend(true_limits=[-30, -28, -32, -26], hard_crash_core=-1)
                orch = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False)
                st = orch.run(fresh=True)
                st["simulated"] = False
                st["profileName"] = "Standard"
                hw = st["hardware"]
                expected_hash = hashlib.sha256(
                    f"Undervolty-SiliconLottery-v1|{raw_uuid}|{hw['cpuid']}|{hw['cpuName']}".encode("utf-8")
                ).hexdigest()[:32]
                got_hash = compute_anonymous_chip_hash(st, dmi_dir=dmi_dir)
                self.assertEqual(got_hash, expected_hash)
                self.assertEqual(len(got_hash), 32)

                # 3. Payload builder + strict PII sanitizer (zero raw UUID / zero local paths)
                payload = build_anonymous_telemetry_payload(st, dmi_dir=dmi_dir)
                self.assertEqual(payload["chipHash"], expected_hash)
                self.assertEqual(payload["profileName"], "Standard")
                self.assertEqual(payload["appVersion"], "3.4.0")
                self.assertNotIn(raw_uuid.lower(), json.dumps(payload).lower())
                with self.assertRaises(ValueError):
                    assert_telemetry_payload_has_no_pii('{"note": "' + raw_uuid + '"}', forbidden_raw_ids=[raw_uuid])
                with self.assertRaises(ValueError):
                    assert_telemetry_payload_has_no_pii('{"path": "/mnt/usb/undervolty/state/state.json"}')
                with self.assertRaises(ValueError):
                    assert_telemetry_payload_has_no_pii('{"path": "C:\\\\Users\\\\Alice\\\\secret"}')

                # 4. Submit live telemetry -> writes telemetry_last_payload.json + updates state & .uvprofile.json
                res = submit_anonymous_telemetry(st, td, endpoint_url=endpoint, dmi_dir=dmi_dir)
                self.assertTrue(res["ok"])
                self.assertTrue(res["sent"])
                self.assertTrue(os.path.isfile(os.path.join(td, "state", "telemetry_last_payload.json")))
                self.assertEqual(st["siliconLottery"]["source"], "live-d1-cohort")
                self.assertEqual(st["siliconLottery"]["percentile"], 94)
                self.assertEqual(st["siliconLottery"]["topPercent"], 6)
                self.assertEqual(st["siliconLottery"]["sampleSize"], 42)
                self.assertEqual(st["siliconLottery"]["tier"], "Diamond Silicon")
                self.assertTrue(bool(st["siliconLottery"]["telemetrySyncedUtc"]))
                prof_path = st["exports"]["profilePath"]
                with open(prof_path, encoding="utf-8") as pf:
                    prof_disk = json.load(pf)
                self.assertEqual(prof_disk["lotterySource"], "live-d1-cohort")
                self.assertEqual(prof_disk["state"]["siliconLottery"]["sampleSize"], 42)

                # 5. Web UI /api/telemetry/consent & /api/telemetry/sync + TUI live cohort badge
                tui_live = render_dashboard_frame(td, sim.info(), {}, st, 8484)
                self.assertIn("Live Global Cohort (42 chips)", tui_live)
                self.assertIn("Diamond Silicon", tui_live)

                srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True, telemetry_endpoint_url=endpoint)
                wport = srv.server_address[1]
                wth = threading.Thread(target=srv.serve_forever, daemon=True)
                wth.start()
                try:
                    wbase = f"http://127.0.0.1:{wport}"
                    req_c = urllib.request.Request(
                        f"{wbase}/api/telemetry/consent",
                        data=json.dumps({"optedIn": False}).encode("utf-8"),
                        headers={"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token},
                        method="POST",
                    )
                    with urllib.request.urlopen(req_c, timeout=5) as r:
                        cj = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(cj["ok"])
                    self.assertFalse(cj["consent"]["optedIn"])

                    # Opted-out /api/telemetry/sync refuses politely (HTTP 400 OPTED_OUT)
                    req_s0 = urllib.request.Request(
                        f"{wbase}/api/telemetry/sync",
                        data=b"{}",
                        headers={"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token},
                        method="POST",
                    )
                    with self.assertRaises(urllib.error.HTTPError) as he:
                        urllib.request.urlopen(req_s0, timeout=5)
                    self.assertEqual(he.exception.code, 400)

                    # Re-opt-in & sync via Web API
                    req_c2 = urllib.request.Request(
                        f"{wbase}/api/telemetry/consent",
                        data=json.dumps({"optedIn": True}).encode("utf-8"),
                        headers={"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token},
                        method="POST",
                    )
                    with urllib.request.urlopen(req_c2, timeout=5) as r:
                        self.assertTrue(json.loads(r.read().decode("utf-8"))["consent"]["optedIn"])
                    req_s1 = urllib.request.Request(
                        f"{wbase}/api/telemetry/sync",
                        data=b"{}",
                        headers={"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token},
                        method="POST",
                    )
                    with urllib.request.urlopen(req_s1, timeout=5) as r:
                        sj = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(sj["ok"])
                    self.assertEqual(sj["siliconLottery"]["source"], "live-d1-cohort")
                finally:
                    srv.shutdown()
                    srv.server_close()

                # 6. Auto-sync inside Phase 7 & standalone A/B Bench when opted in + non-simulated
                before_cnt = len(received_bodies)
                orch_live = UndervoltyOrchestrator(
                    data_root=td,
                    backend=sim,
                    profile_name="SelfTest",
                    use_watchdog=False,
                    telemetry_endpoint_url=endpoint,
                )
                orig_info = sim.info

                def _non_sim_info():
                    d = orig_info()
                    d["simMode"] = False
                    return d

                with mock.patch.object(sim, "info", side_effect=_non_sim_info):
                    st_p7 = orch_live.run(fresh=True)
                self.assertEqual(st_p7["status"], "COMPLETED")
                self.assertEqual(st_p7["siliconLottery"]["source"], "live-d1-cohort")
                self.assertGreater(len(received_bodies), before_cnt)

                ab_before = len(received_bodies)
                ab_res = orch_live.run_benchmark_ab_only()
                self.assertTrue(ab_res["ok"])
                self.assertGreater(len(received_bodies), ab_before)
        finally:
            mock_srv.shutdown()
            mock_srv.server_close()

    def test_preflight_advisor_stock_vs_nonzero_and_autoskip_on_recovery(self) -> None:
        """Verify build_preflight_advisor detects stock vs non-zero CO/CS, emits vendor Watchdog 2.68s
        BIOS paths, and strictly auto-skips on AUTO_RESUMING / precommit_marker / RUNNING / PAUSED / LOCKDOWN."""
        with tempfile.TemporaryDirectory(prefix="uv-test-pf-") as td:
            hw_stock = {
                "cpu": {"name": "AMD Ryzen 9 9950X3D 16-Core Processor", "mbVendor": "ASUSTeK COMPUTER INC.", "mbName": "ROG STRIX X870E-E GAMING WIFI", "cpuid": "0x00B40F40"},
                "topology": {"physicalCores": 16, "ccds": 2},
                "pbo": {"hasNonZeroCo": False, "fmaxMhz": 5950, "isExpoActive": True},
                "curveShaper": {"supported": True, "hasNonZero": False},
            }
            pf_ok = build_preflight_advisor(hw_stock, data_root=td)
            self.assertEqual(pf_ok["vendor"], "ASUS")
            self.assertTrue(pf_ok["allReady"])
            self.assertFalse(pf_ok["hasWarnings"])
            self.assertEqual(len(pf_ok["items"]), 5)
            by_id = {it["id"]: it for it in pf_ok["items"]}
            self.assertEqual(by_id["stock_baseline"]["status"], "ok")
            self.assertIn("Stock 0 baseline verified", by_id["stock_baseline"]["detail"])
            self.assertIn("Core Watchdog -> 2.68s", by_id["core_watchdog"]["biosPath"])
            self.assertIn("+200 MHz", by_id["pbo_boost"]["badge"])
            self.assertTrue(by_id["telemetry_leaderboard"]["interactive"])
            self.assertFalse(by_id["telemetry_leaderboard"]["optedIn"])

            # Non-zero CO or CS at boot MUST raise warning on item 1
            hw_dirty = json.loads(json.dumps(hw_stock))
            hw_dirty["pbo"]["hasNonZeroCo"] = True
            hw_dirty["cpu"]["mbVendor"] = "MSI"
            hw_dirty["cpu"]["mbName"] = "MAG X870 TOMAHAWK WIFI"
            pf_warn = build_preflight_advisor(hw_dirty, data_root=td)
            self.assertEqual(pf_warn["vendor"], "MSI")
            self.assertFalse(pf_warn["allReady"])
            self.assertTrue(pf_warn["hasWarnings"])
            self.assertEqual(pf_warn["items"][0]["status"], "warn")
            self.assertIn("Core Watchdog -> 2.68s", pf_warn["items"][3]["biosPath"])

            # Auto-skip invariants
            self.assertTrue(should_show_preflight_wizard(None, auto_resume=None, data_root=td))
            self.assertFalse(should_show_preflight_wizard(None, auto_resume={"active": True, "remainingSec": 4}, data_root=td))
            self.assertFalse(should_show_preflight_wizard({"status": "RUNNING"}, data_root=td))
            self.assertFalse(should_show_preflight_wizard({"status": "PAUSED"}, data_root=td))
            self.assertFalse(should_show_preflight_wizard({"status": "COMPLETED"}, data_root=td))
            self.assertFalse(should_show_preflight_wizard({"status": "ABORTED_THERMAL_LIMIT"}, data_root=td))
            self.assertFalse(should_show_preflight_wizard(None, data_root=td, kernel_lockdown="integrity", smu_present=False))
            self.assertFalse(should_show_preflight_wizard(None, data_root=td, usb_writable=False))

            # Active precommit_marker MUST suppress Pre-Flight Wizard even when state is IDLE/None!
            mk_path = os.path.join(td, "state", "precommit_marker.json")
            write_precommit_slot(mk_path, {"phase": "Phase4_DeepIsolated", "core": 2, "offset": -24}, sync_fs=False)
            self.assertFalse(should_show_preflight_wizard(None, data_root=td))
            os.unlink(mk_path)
            self.assertTrue(should_show_preflight_wizard(None, data_root=td))

            # TUI IDLE renders Pre-Flight summary; TUI AUTO_RESUMING hides it
            tui_idle = render_dashboard_frame(td, hw_stock, {}, None, 8484)
            self.assertIn("Pre-Flight BIOS & Rig Readiness", tui_idle)
            self.assertIn("Core Watchdog -> 2.68s", tui_idle)
            tui_ar = render_dashboard_frame(td, hw_stock, {}, None, 8484, auto_resume={"active": True, "remainingSec": 4.0, "profileName": "Standard", "percentComplete": 50.0})
            self.assertNotIn("Pre-Flight BIOS & Rig Readiness", tui_ar)

    def test_progressive_deepening_skips_phases_0_to_3_and_multibclk_vf_shift(self) -> None:
        """Verify progressive deepening seeds Phase 4 from shallower completed profile and skips
        Phases 0-3 (recording upgradedFromProfile), and verify Multi-BCLK V/F shift formula & clamping."""
        # Exact Cloudflare worker vfDemandBasisCo parity checks:
        self.assertAlmostEqual(vf_demand_basis_co(100.0), 0.0, places=6)
        self.assertAlmostEqual(vf_demand_basis_co(102.5), 20.0, places=6)
        self.assertAlmostEqual(vf_demand_basis_co(104.5), 36.0 + 0.45 * 4.0, places=6)  # 37.8

        with tempfile.TemporaryDirectory(prefix="uv-test-seed-") as td:
            sim = SimHardwareBackend(true_limits=[-30, -28, -32, -26], hard_crash_core=-1)
            orch1 = UndervoltyOrchestrator(data_root=td, backend=sim, profile_name="SelfTest", use_watchdog=False, bclk_mhz=100.0)
            st1 = orch1.run(fresh=True)
            self.assertEqual(st1["status"], "COMPLETED")

            # Mark saved profile as Express @ 100.0 MHz so deepening Express -> SelfTest/Standard is scanned cleanly
            prof_path = st1["exports"]["profilePath"]
            with open(prof_path, encoding="utf-8") as pf:
                pdoc = json.load(pf)
            pdoc["tuningProfile"] = "Express"
            pdoc["state"]["profileName"] = "Express"
            save_atomic_fsync(prof_path, json.dumps(pdoc, indent=2).encode("utf-8"))

            matches_100 = scan_matching_usb_profiles(td, hw_info=sim.info(), live_bclk_mhz=100.0)
            self.assertEqual(len(matches_100), 1)
            self.assertEqual(matches_100[0]["recommendedSeedMode"], "deepen")
            self.assertTrue(matches_100[0]["sameBclk"])
            self.assertIn("Standard", matches_100[0]["canDeepenTargets"])

            # 1. Progressive Deepening (seed_mode="deepen") MUST skip Phases 0, 1, 2, 3 completely!
            orch_deep = UndervoltyOrchestrator(
                data_root=td,
                backend=sim,
                profile_name="SelfTest",
                use_watchdog=False,
                bclk_mhz=100.0,
                seed_profile_id=matches_100[0]["id"],
                seed_mode="deepen",
            )
            with mock.patch.object(orch_deep, "_phase0_baseline", side_effect=AssertionError("Phase 0 must be skipped!")), \
                 mock.patch.object(orch_deep, "_phase1_pbo_envelope", side_effect=AssertionError("Phase 1 must be skipped!")), \
                 mock.patch.object(orch_deep, "_phase2_binary_search", side_effect=AssertionError("Phase 2 must be skipped!")), \
                 mock.patch.object(orch_deep, "_phase3_clock_stretch", side_effect=AssertionError("Phase 3 must be skipped!")):
                st_deep = orch_deep.run(fresh=True)

            self.assertEqual(st_deep["status"], "COMPLETED")
            self.assertEqual(st_deep["upgradedFromProfile"], "Express")
            self.assertEqual(st_deep["seedInfo"]["mode"], "deepen")
            for i in range(4):
                ci = st_deep["cores"][str(i)]
                self.assertTrue(ci["phase2Done"])
                self.assertTrue(ci["phase3Done"])
                self.assertTrue(ci["phase4Done"])
                self.assertIsNotNone(ci["combinedCandidate"])
                self.assertIsNotNone(ci["finalRecommendedCo"])

            # 2. Multi-BCLK V/F Shift Seeding (100.0 -> 103.0 MHz => shift = round(24.1125 - 0) = +24, clamped [coMin, 0])
            matches_103 = scan_matching_usb_profiles(td, hw_info=sim.info(), live_bclk_mhz=103.0)
            self.assertGreaterEqual(len(matches_103), 1)
            m103_express = next(m for m in matches_103 if m["id"] == matches_100[0]["id"])
            self.assertEqual(m103_express["recommendedSeedMode"], "bclk_shift")
            self.assertEqual(m103_express["vfShiftCo"], round(vf_demand_basis_co(103.0) - vf_demand_basis_co(100.0)))

            orch_bclk = UndervoltyOrchestrator(
                data_root=td,
                backend=sim,
                profile_name="SelfTest",
                use_watchdog=False,
                bclk_mhz=103.0,
                seed_profile_id=m103_express["id"],
                seed_mode="bclk_shift",
            )
            orch_bclk.state = orch_bclk._init_fresh_state(sim.info())
            orch_bclk._apply_seed_profile_to_fresh_state(sim.info())
            self.assertEqual(orch_bclk.state["seedInfo"]["mode"], "bclk_shift")
            self.assertEqual(orch_bclk.state["seedInfo"]["vfShiftCo"], 24)
            self.assertEqual(orch_bclk.state["currentPhase"], "Phase0_Baseline")
            for i in range(4):
                seed_v = orch_bclk.state["cores"][str(i)]["phase2SeedCo"]
                self.assertGreaterEqual(seed_v, orch_bclk.co_min)
                self.assertLessEqual(seed_v, 0)
                orig_comb = pdoc["state"]["cores"][str(i)]["combinedLimit"]
                expected_shift = max(orch_bclk.co_min, min(0, int(orig_comb) + 24))
                self.assertEqual(seed_v, expected_shift)

            # Downward BCLK shift (103.0 -> 100.0) clamps cleanly at coMin (-40)!
            pdoc["bclkMhz"] = 103.0
            pdoc["state"]["bclkMhz"] = 103.0
            for i in range(4):
                pdoc["state"]["cores"][str(i)]["combinedLimit"] = -30
            save_atomic_fsync(prof_path, json.dumps(pdoc, indent=2).encode("utf-8"))
            orch_down = UndervoltyOrchestrator(
                data_root=td,
                backend=sim,
                profile_name="SelfTest",
                use_watchdog=False,
                bclk_mhz=100.0,
                co_min=-40,
                seed_profile_id=pdoc["id"],
                seed_mode="bclk_shift",
            )
            orch_down.state = orch_down._init_fresh_state(sim.info())
            orch_down._apply_seed_profile_to_fresh_state(sim.info())
            for i in range(4):
                self.assertEqual(orch_down.state["cores"][str(i)]["phase2SeedCo"], -40)

    def test_curve_shaper_med_band_safety_guard_unattributed_vs_attributed(self) -> None:
        """Unattributed all-core Phase 5 failures (core=None) MUST fold into headroomCapMed
        preserving safety buffer after +cs_backoff, while attributed single-core crashes (core!=None)
        keep Med governed by abs_floor_med + Band 0 cliff_drop."""
        self.assertIs(compute_curve_shaper_ceiling, compute_curve_shaper_caps)
        cores = {str(i): {"logicalCore": i, "ccd": 0 if i < 8 else 1, "cppcPerfRank": 230 - i, "failedOffsets": []} for i in range(16)}
        co_map = {i: -20 for i in range(16)}

        # 1. Attributed single-core Phase 5 rotation crash (core=8 at -22):
        #    High/Max clamped to 0, while Med remains governed by abs_floor_med (-40 - (-20) = -20 -> -12)!
        caps_attr = compute_curve_shaper_ceiling(
            cores=cores,
            co_map=co_map,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": 8, "offset": -22, "workload": "combined_rotate", "reason": "HARD_CRASH"}],
        )
        self.assertEqual(caps_attr["headroomCapHigh"], 0)
        self.assertEqual(caps_attr["headroomCapMax"], 0)
        self.assertEqual(caps_attr["headroomCapMed"], -12)

        # 2. Unattributed all-core Phase 5 failure (core=None at -28, co=-20, buf=2, cs_backoff=3):
        #    probe_cap = (-28+1)-(-20) = -7, final_cap = (-28+2+1-3)-(-20) = -8 -> Med clamped to -7 (NOT -12)!
        caps_unattr_mod = compute_curve_shaper_ceiling(
            cores=cores,
            co_map=co_map,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": None, "offset": -28, "workload": "combined_all_core", "reason": "CALC_ERROR"}],
        )
        self.assertEqual(caps_unattr_mod["headroomCapMed"], -7)
        self.assertEqual(caps_unattr_mod["phase5UnattributedMedCap"], -7)

        # 3. Tight unattributed Phase 5 failure (core=None at -23, co=-20, buf=2, cs_backoff=3):
        #    probe_cap = -2, final_cap = -3 -> raw -2 -> 0-yield normalized to 0!
        caps_unattr_tight = compute_curve_shaper_ceiling(
            cores=cores,
            co_map=co_map,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": None, "offset": -23, "workload": "combined_all_core", "reason": "HARD_CRASH"}],
        )
        self.assertEqual(caps_unattr_tight["rawHeadroomCapMed"], -2)
        self.assertEqual(caps_unattr_tight["headroomCapMed"], 0)

        # 4. Unattributed Phase 5 0-offset crash clamps Med strictly to 0!
        caps_unattr_zero = compute_curve_shaper_ceiling(
            cores=cores,
            co_map=co_map,
            safety_buffer=2,
            ccds=2,
            crash_history=[{"phase": "Phase5_CombinedValidation", "core": None, "offset": 0, "workload": "combined_all_core", "reason": "HARD_CRASH"}],
        )
        self.assertEqual(caps_unattr_zero["headroomCapMed"], 0)

    def test_experimental_gpu_lab_nvml_v1_abi_amdgpu_parser_and_uvgpu_export(self) -> None:
        """Verify NvmlClockOffsetV1 (24B, 0x01000018), mock NVML Blackwell v1 + legacy fallback,
        PCI enumeration (RTX 5080 10de:2c02 + AMD 1002:744c), amdgpu pp_od_clk_voltage parser,
        .uvgpu.json v1 export, Web /api/gpu/* endpoints, and build-iso.sh staging."""
        # 1. Exact empirical Blackwell NVML C ABI verification
        self.assertEqual(ctypes.sizeof(NvmlClockOffsetV1), 24)
        self.assertEqual(NVML_CLOCK_OFFSET_V1_SIZE, 24)
        self.assertEqual(NVML_CLOCK_OFFSET_V1_VERSION, 0x01000018)

        # 2. Mock Blackwell NVML library where legacy returns rc=3 (NOT_SUPPORTED) and v1 returns rc=0!
        seen_versions: list[int] = []

        class _FakeBlackwellNvml:
            def nvmlInit_v2(self):
                return NVML_SUCCESS

            def nvmlShutdown(self):
                return NVML_SUCCESS

            def nvmlDeviceGetHandleByIndex_v2(self, idx, out_ptr):
                out_ptr._obj.value = 0x1234
                return NVML_SUCCESS

            def nvmlSystemGetDriverVersion(self, buf, sz):
                buf.value = b"570.124.06"
                return NVML_SUCCESS

            def nvmlDeviceGetName(self, handle, buf, sz):
                buf.value = b"NVIDIA GeForce RTX 5080"
                return NVML_SUCCESS

            def nvmlDeviceGetGpcClkVfOffset(self, handle, out_ptr):
                return NVML_ERROR_NOT_SUPPORTED

            def nvmlDeviceGetClockOffsets(self, handle, st_ptr):
                st = st_ptr._obj
                seen_versions.append(int(st.version))
                if st.version != 0x01000018:
                    return NVML_ERROR_NOT_SUPPORTED
                if st.type == NVML_CLOCK_GRAPHICS:
                    st.clockOffsetMHz = 150
                    st.minClockOffsetMHz = -1000
                    st.maxClockOffsetMHz = 1000
                elif st.type == NVML_CLOCK_MEM:
                    st.clockOffsetMHz = 500
                    st.minClockOffsetMHz = -2000
                    st.maxClockOffsetMHz = 6000
                return NVML_SUCCESS

            def nvmlDeviceGetPowerManagementLimitConstraints(self, handle, min_p, max_p):
                min_p._obj.value = 250000
                max_p._obj.value = 400000
                return NVML_SUCCESS

            def nvmlDeviceGetPowerManagementDefaultLimit(self, handle, def_p):
                def_p._obj.value = 360000
                return NVML_SUCCESS

            def nvmlDeviceGetPowerManagementLimit(self, handle, cur_p):
                cur_p._obj.value = 360000
                return NVML_SUCCESS

            def nvmlDeviceGetTemperature(self, handle, sensor, out_p):
                out_p._obj.value = 44
                return NVML_SUCCESS

            def nvmlDeviceSetGpuLockedClocks(self, handle, min_m, max_m):
                return NVML_SUCCESS

            def nvmlDeviceResetGpuLockedClocks(self, handle):
                return NVML_SUCCESS

        nv_backend = NvmlGpuBackend(lib=_FakeBlackwellNvml())
        ok_init, err_init = nv_backend.load_and_init()
        self.assertTrue(ok_init, err_init)
        probed = nv_backend.probe_device(0)
        nv_backend.shutdown()
        self.assertTrue(probed["ok"])
        self.assertTrue(probed["vfUndervoltSupported"])
        self.assertEqual(probed["method"], "nvml_clock_offset_v1_locked_cap")
        self.assertEqual(probed["coreOffsetRangeMhz"], [-1000, 1000])
        self.assertEqual(probed["memOffsetRangeMhz"], [-2000, 6000])
        self.assertEqual(probed["powerLimitRangeWatts"], [250, 400])
        self.assertEqual(probed["powerLimitDefaultWatts"], 360)
        self.assertEqual(seen_versions, [0x01000018, 0x01000018])

        # 3. AMD amdgpu pp_od_clk_voltage parser & command builder
        sample_pp_od = (
            "OD_SCLK:\n0: 500Mhz\n1: 2950Mhz\n"
            "OD_MCLK:\n0: 97Mhz\n1: 1250Mhz\n"
            "OD_VDDGFX_OFFSET:\n-45mV\n"
            "OD_RANGE:\nSCLK: 500Mhz 3300Mhz\nMCLK: 97Mhz 1500Mhz\nVDDGFX_OFFSET: -200mV 0mV\n"
        )
        parsed_amd = parse_amdgpu_pp_od_clk_voltage(sample_pp_od)
        self.assertEqual(parsed_amd["sclkMinMhz"], 500)
        self.assertEqual(parsed_amd["sclkMaxMhz"], 2950)
        self.assertEqual(parsed_amd["vddgfxOffsetMv"], -45)
        self.assertEqual(parsed_amd["sclkRangeMhz"], [500, 3300])
        self.assertEqual(parsed_amd["vddgfxOffsetRangeMv"], [-200, 0])
        amd_cmds = build_amdgpu_pp_od_commands(vddgfx_offset_mv=-60, max_sclk_mhz=2850, power_limit_watts=300)
        self.assertEqual(amd_cmds["ppOdWrites"], ["s 1 2850", "vo -60", "c"])
        self.assertEqual(amd_cmds["power1CapUw"], 300_000_000)

        # 4. PCI enumeration (fake /sys/bus/pci/devices with RTX 5080 10de:2c02 + AMD 1002:744c) + .uvgpu.json export + Web API
        with tempfile.TemporaryDirectory(prefix="uv-test-gpu-") as td, \
             tempfile.TemporaryDirectory(prefix="uv-test-pci-") as pci_root:
            nv_dev = os.path.join(pci_root, "0000:01:00.0")
            os.makedirs(nv_dev, exist_ok=True)
            with open(os.path.join(nv_dev, "class"), "w", encoding="utf-8") as f:
                f.write("0x030000\n")
            with open(os.path.join(nv_dev, "vendor"), "w", encoding="utf-8") as f:
                f.write("0x10de\n")
            with open(os.path.join(nv_dev, "device"), "w", encoding="utf-8") as f:
                f.write("0x2c02\n")

            amd_dev = os.path.join(pci_root, "0000:03:00.0")
            os.makedirs(os.path.join(amd_dev, "hwmon", "hwmon0"), exist_ok=True)
            with open(os.path.join(amd_dev, "class"), "w", encoding="utf-8") as f:
                f.write("0x030000\n")
            with open(os.path.join(amd_dev, "vendor"), "w", encoding="utf-8") as f:
                f.write("0x1002\n")
            with open(os.path.join(amd_dev, "device"), "w", encoding="utf-8") as f:
                f.write("0x744c\n")
            with open(os.path.join(amd_dev, "pp_od_clk_voltage"), "w", encoding="utf-8") as f:
                f.write(sample_pp_od)
            with open(os.path.join(amd_dev, "hwmon", "hwmon0", "power1_cap"), "w", encoding="utf-8") as f:
                f.write("315000000\n")

            gpus = enumerate_pci_gpus(pci_root=pci_root)
            self.assertEqual(len(gpus), 2)
            self.assertEqual(gpus[0]["pciDeviceId"], "10de:2c02")
            self.assertEqual(gpus[0]["gpuName"], "NVIDIA GeForce RTX 5080")
            self.assertEqual(gpus[0]["activeDriver"], "unbound")
            self.assertEqual(gpus[1]["pciDeviceId"], "1002:744c")

            amd_sys = probe_amdgpu_sysfs(amd_dev)
            self.assertTrue(amd_sys["ppOdAvailable"])
            self.assertEqual(amd_sys["powerLimitWatts"], 315)

            gstat = probe_usb_gpu_status(data_root=td, pci_root=pci_root, nvml_lib_path="/nonexistent/libnvidia-ml.so.1")
            self.assertEqual(gstat["gpuCount"], 2)
            self.assertEqual(gstat["primaryGpu"]["pciDeviceId"], "10de:2c02")
            self.assertIn("nvidia-open", gstat["primaryGpu"]["explanation"])
            self.assertEqual(gstat["primaryGpu"]["method"], "probe_only")

            exp = export_uvgpu_profile(
                td,
                gpu_info=gstat["primaryGpu"],
                name="RTX 5080 Quiet Undervolt",
                core_clock_offset_mhz=200,
                max_locked_clock_mhz=2800,
                mem_clock_offset_mhz=1000,
                power_limit_watts=320,
                notes="USB GPU Lab test",
            )
            self.assertTrue(exp["ok"])
            self.assertTrue(os.path.isfile(exp["path"]))
            prof = exp["profile"]
            self.assertEqual(prof["schemaVersion"], 1)
            self.assertEqual(prof["sourcePlatform"], "UndervoltyUSB-Linux")
            self.assertEqual(prof["pciDeviceId"], "10de:2c02")
            self.assertEqual(prof["coreClockOffsetMhz"], 200)
            self.assertEqual(prof["maxLockedClockMhz"], 2800)
            self.assertEqual(prof["memClockOffsetMhz"], 1000)
            self.assertEqual(prof["powerLimitWatts"], 320)
            self.assertEqual(len(list_saved_uvgpu_profiles(td)), 1)

            # Web /api/gpu/status & /api/gpu/export endpoints
            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True, pci_root=pci_root)
            wport = srv.server_address[1]
            wth = threading.Thread(target=srv.serve_forever, daemon=True)
            wth.start()
            try:
                wbase = f"http://127.0.0.1:{wport}"
                with urllib.request.urlopen(f"{wbase}/api/gpu/status", timeout=5) as r:
                    gj = json.loads(r.read().decode("utf-8"))
                self.assertTrue(gj["ok"])
                self.assertEqual(gj["primaryGpu"]["pciDeviceId"], "10de:2c02")

                req_g = urllib.request.Request(
                    f"{wbase}/api/gpu/export",
                    data=json.dumps({"coreClockOffsetMhz": 180, "maxLockedClockMhz": 2750, "memClockOffsetMhz": 750, "powerLimitWatts": 310}).encode("utf-8"),
                    headers={"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token},
                    method="POST",
                )
                with urllib.request.urlopen(req_g, timeout=5) as r:
                    ej = json.loads(r.read().decode("utf-8"))
                self.assertTrue(ej["ok"])
                self.assertEqual(ej["profile"]["schemaVersion"], 1)
                self.assertEqual(ej["profile"]["sourcePlatform"], "UndervoltyUSB-Linux")
                self.assertGreaterEqual(len(ej["savedGpuProfiles"]), 2)
            finally:
                srv.shutdown()
                srv.server_close()

        # 5. Verify build-iso.sh explicitly stages undervolty_gpu.py, undervolty_gpu_orchestrator.py, uv-gpustress, gpu-runtime.sqfs & XCB client libs + DT_NEEDED audit
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        with open(os.path.join(usb_os_root, "build", "build-iso.sh"), encoding="utf-8") as bf:
            btxt = bf.read()
            self.assertIn("undervolty_gpu.py", btxt)
            self.assertIn("undervolty_gpu_orchestrator.py", btxt)
            self.assertIn("uv-gpustress", btxt)
            self.assertIn("gpu-runtime.sqfs", btxt)
            for req_xcb in (
                "libX11-xcb.so.1", "libxcb-dri3.so.0", "libxcb-present.so.0",
                "libxcb-glx.so.0", "libxcb-randr.so.0", "libxcb-sync.so.1", "libxcb-xfixes.so.0",
                "libx11-xcb1", "libxcb-dri3-0", "libxcb-present0",
                "libxcb-glx0", "libxcb-randr0", "libxcb-sync1", "libxcb-xfixes0",
                "ecdsa_generic", "readelf -d", "LD_DEBUG=libs",
            ):
                self.assertIn(req_xcb, btxt, f"build-iso.sh missing {req_xcb}")
        with open(os.path.join(usb_os_root, "init", "init"), encoding="utf-8") as initf:
            self.assertIn("load_mod ecdsa_generic", initf.read())

    def test_automated_5phase_gpu_undervolt_finder_dip_recovery_core_only_backoff_and_xid_guard(self) -> None:
        """Verify full USB 5-phase GPU Undervolt Finder parity with Windows (including commits af10724 & 9542def):
        - All 3 goal presets (SweetSpot / Quiet / MaxFps) + schemaVersion 1 .uvgpu.json + GPU_REPORT.md
        - Phase 1 decelerating sweep (+45 -> +30 -> +15) with fault recovery & NVML session refresh
        - Phase 2 P8<->P0 transient cliff-drop backoff (-15 MHz Core)
        - Phase 3 GDDR7 sweep at uncapped stock Core + 3x spaced re-probe rejecting transient bandwidth dip
        - Phase 4 context release + Core-only (-15 MHz) backoff on pure non-TDR CUDA math mismatch (Mem preserved!)
        - Reboot-surviving gpu_precommit_guard.json ARMED -> TRIPPED safety cap
        - Linux kernel NVRM Xid & amdgpu reset detector (timestamp filtering + fatal Xid 79 detection)
        - Live Web API /api/gpu/start, /api/gpu/stop, /api/gpu/reset, /api/gpu/stress, /api/gpu/export/<file> + traversal block."""
        # 1. Linux kernel XID / amdgpu fault detector
        sample_dmesg = [
            "[   10.120000] NVRM: Xid (PCI:0000:01:00): 13, pid=400, Graphics Engine Exception",
            "[  102.500000] NVRM: Xid (PCI:0000:01:00): 31, pid=912, Ch 00000008, intr 00000000",
            "[  150.000000] NVRM: Xid (PCI:0000:01:00): 79, GPU has fallen off the bus.",
        ]
        hit_old, _, _ = check_kernel_gpu_faults_since(200.0, dmesg_lines=sample_dmesg)
        self.assertFalse(hit_old)
        hit_x31, fatal_x31, msg_x31 = check_kernel_gpu_faults_since(50.0, dmesg_lines=sample_dmesg[:2])
        self.assertTrue(hit_x31)
        self.assertFalse(fatal_x31)
        self.assertIn("Xid 31", msg_x31)
        hit_x79, fatal_x79, msg_x79 = check_kernel_gpu_faults_since(140.0, dmesg_lines=sample_dmesg)
        self.assertTrue(hit_x79)
        self.assertTrue(fatal_x79)
        self.assertIn("Xid 79", msg_x79)
        hit_amd, _, msg_amd = check_kernel_gpu_faults_since(
            10.0,
            dmesg_lines=["3,120,25000000,-;amdgpu 0000:03:00.0: amdgpu: GPU reset begin!"],
        )
        self.assertTrue(hit_amd)
        self.assertIn("amdgpu", msg_amd)

        # 2. All 3 presets + Phase 3 transient dip rejection + Phase 4 Core-only math backoff
        with tempfile.TemporaryDirectory(prefix="uv-test-gpu5p-") as td:
            # SweetSpot with 2-probe transient dip at +1500 MHz (must recover & reach +3000 MHz knee!)
            # AND 1 pure non-TDR CUDA math failure in Phase 4 (must dock Core -15 MHz ONLY, preserving Mem +2750 MHz!)
            sim_hw = SimulatedGpuBackend(
                core_steady_fail_offset=330,
                core_transient_fail_offset=315,
                mem_knee_offset=3000,
                mem_hard_fail_offset=5500,
            )
            sim_stress = SimulatedGpuStressClient(
                sim_hw,
                transient_dip_mem_offset=1500,
                transient_dip_count=2,
                phase4_pure_core_math_fail_count=1,
            )
            orch = GpuUndervoltOrchestrator(
                data_root=td,
                hw_backend=sim_hw,
                stress_client=sim_stress,
                goal_preset="SweetSpot",
                tune_profile="SelfTest",
            )
            st = orch.run()
            self.assertEqual(st["status"], "COMPLETED")
            # Phase 1 discovers +315 (fails 330), Phase 2 backs off -15 -> +300, Phase 4 safety -15 -> +285,
            # Phase 4 pure math fail backs off Core ONLY -15 -> +270 while Mem stays +3000 - 250 = +2750!
            self.assertEqual(st["discovered"]["coreClockOffsetMhz"], 300)
            self.assertEqual(st["discovered"]["memClockOffsetMhz"], 3000)
            self.assertEqual(st["recommended"]["coreClockOffsetMhz"], 270)
            self.assertEqual(st["recommended"]["memClockOffsetMhz"], 2750)
            self.assertEqual(st["recommended"]["maxLockedClockMhz"], 2820)
            self.assertGreaterEqual(sim_stress.release_contexts_count, 2)
            self.assertGreaterEqual(sim_hw.session_refreshes, 2)
            self.assertTrue(os.path.isfile(st["activeProfilePath"]))
            self.assertTrue(os.path.isfile(st["reportPath"]))
            # Verify Phase 3 swept at uncapped stock Core (coreOffsetMhz=0, maxLockedClockMhz=None)
            p3_steps = [s for s in st["steps"] if s["phaseIndex"] == 3]
            self.assertGreater(len(p3_steps), 5)
            for p3 in p3_steps:
                self.assertEqual(p3["coreOffsetMhz"], 0)
                self.assertIsNone(p3["maxLockedClockMhz"])
            # Verify exported .uvgpu.json matches Windows schemaVersion 1
            with open(st["activeProfilePath"], "r", encoding="utf-8") as pf:
                uvgpu_doc = json.load(pf)
            self.assertEqual(uvgpu_doc["schemaVersion"], 1)
            self.assertEqual(uvgpu_doc["goalPreset"], "SweetSpot")
            self.assertEqual(uvgpu_doc["coreClockOffsetMhz"], 270)
            self.assertEqual(uvgpu_doc["memClockOffsetMhz"], 2750)
            self.assertEqual(uvgpu_doc["safetyMarginCoreMhz"], -15)
            self.assertEqual(uvgpu_doc["safetyMarginMemMhz"], -250)
            self.assertGreater(uvgpu_doc["tuned"]["vramBandwidthGbs"], uvgpu_doc["baseline"]["vramBandwidthGbs"])
            self.assertEqual(load_gpu_precommit_guard(td)["status"], "CLEAR")

            # Quiet & MaxFps presets
            for preset, exp_cap, exp_pwr in (("Quiet", 2535, 288.0), ("MaxFps", None, 400.0)):
                shw = SimulatedGpuBackend()
                sst = SimulatedGpuStressClient(shw)
                st_p = GpuUndervoltOrchestrator(td, shw, sst, goal_preset=preset, tune_profile="SelfTest").run()
                self.assertEqual(st_p["status"], "COMPLETED")
                self.assertEqual(st_p["recommended"]["maxLockedClockMhz"], exp_cap)
                self.assertEqual(st_p["recommended"]["powerLimitWatts"], exp_pwr)

            # 3. Hard-crash reboot pre-commit guard cap (ARMED -> TRIPPED caps sweep below crashed offset)
            arm_gpu_precommit_guard(
                td,
                "phase1_core_sweep",
                {"gpuName": "NVIDIA GeForce RTX 5080", "pciDeviceId": "10de:2c02"},
                {"coreClockOffsetMhz": 210, "maxLockedClockMhz": 2820, "memClockOffsetMhz": 1250, "powerLimitWatts": 360.0},
            )
            shw_g = SimulatedGpuBackend()
            sst_g = SimulatedGpuStressClient(shw_g)
            st_g = GpuUndervoltOrchestrator(td, shw_g, sst_g, goal_preset="SweetSpot", tune_profile="SelfTest").run()
            self.assertEqual(st_g["status"], "COMPLETED")
            self.assertIsNotNone(st_g["priorCrashGuard"])
            self.assertLessEqual(st_g["discovered"]["coreClockOffsetMhz"], 195)
            self.assertLessEqual(st_g["discovered"]["memClockOffsetMhz"], 1000)

            # 4. Web API GPU Finder lifecycle (/api/gpu/start, /api/gpu/status, /api/gpu/stress, /api/gpu/reset, download + traversal block)
            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            wport = srv.server_address[1]
            wth = threading.Thread(target=srv.serve_forever, daemon=True)
            wth.start()
            try:
                wbase = f"http://127.0.0.1:{wport}"
                hdrs = {"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token}

                # Standalone stress ops via HTTP API
                for sop in ("probe", "combined", "transient", "vram"):
                    req_s = urllib.request.Request(
                        f"{wbase}/api/gpu/stress",
                        data=json.dumps({"op": sop, "durationMs": 500, "pulses": 4, "passes": 4, "simulate": True}).encode("utf-8"),
                        headers=hdrs,
                        method="POST",
                    )
                    with urllib.request.urlopen(req_s, timeout=10) as r:
                        sj = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(sj["ok"], f"stress op {sop} failed: {sj}")

                # Start simulated 5-phase GPU run via /api/gpu/start and wait for completion
                req_start = urllib.request.Request(
                    f"{wbase}/api/gpu/start",
                    data=json.dumps({"goalPreset": "Quiet", "tuneProfile": "SelfTest", "simulate": True}).encode("utf-8"),
                    headers=hdrs,
                    method="POST",
                )
                with urllib.request.urlopen(req_start, timeout=10) as r:
                    st_resp = json.loads(r.read().decode("utf-8"))
                self.assertTrue(st_resp["ok"])
                deadline = time.monotonic() + 10.0
                final_g = None
                while time.monotonic() < deadline:
                    with urllib.request.urlopen(f"{wbase}/api/gpu/status", timeout=5) as r:
                        gj = json.loads(r.read().decode("utf-8"))
                    gds = gj.get("gpuDiscoveryState") or {}
                    if not gj.get("gpuRunnerAlive") and gds.get("status") == "COMPLETED" and gds.get("goalPreset") == "Quiet":
                        final_g = gj
                        break
                    time.sleep(0.1)
                self.assertIsNotNone(final_g, "Simulated /api/gpu/start did not reach COMPLETED within 10s")

                # Download saved .uvgpu.json via /api/gpu/export/<filename>
                dl_name = final_g["gpuDiscoveryState"]["activeProfileFilename"]
                with urllib.request.urlopen(f"{wbase}/api/gpu/export/{dl_name}", timeout=5) as r:
                    dl_doc = json.loads(r.read().decode("utf-8"))
                self.assertEqual(dl_doc["schemaVersion"], 1)
                self.assertEqual(dl_doc["goalPreset"], "Quiet")

                # Path traversal rejection on /api/gpu/export/
                trav_rejected = False
                try:
                    urllib.request.urlopen(f"{wbase}/api/gpu/export/..%2Fstate%2Fgpu_state.json", timeout=5)
                except urllib.error.HTTPError as e:
                    trav_rejected = (e.code == 400)
                self.assertTrue(trav_rejected)

                # Reset to stock via /api/gpu/reset
                req_rst = urllib.request.Request(f"{wbase}/api/gpu/reset", data=b"{}", headers=hdrs, method="POST")
                with urllib.request.urlopen(req_rst, timeout=5) as r:
                    rj = json.loads(r.read().decode("utf-8"))
                self.assertTrue(rj["ok"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_nvml_vf_commit_reset_rollback_ordering_and_lock_safety(self) -> None:
        """Verify hardware-safe NVML V/F commit, uncap, reset, and rollback call ordering:
        - Capping (+660 / Cap 2535): set_locked_clocks(210, 2535) BEFORE set_clock_offset(GRAPHICS, +660)
        - Uncapping (0 / None / +250): set_clock_offset(GRAPHICS, 0) BEFORE reset_locked_clocks()
        - reset_to_stock(): zero GRAPHICS & MEM offsets BEFORE reset_locked_clocks()
        - Failure mid-apply rollback: zero offsets BEFORE reset_locked_clocks()
        - NVML_ERROR_INVALID_ARGUMENT fallback on min=210 retries min=0 cleanly."""
        calls: list[tuple] = []
        fail_mem_once = {"fail": False}
        reject_min210 = {"reject": False}

        class FakeNvmlLib:
            def nvmlDeviceGetHandleByIndex_v2(self, _idx, out_ptr):
                out_ptr._obj.value = 0x1234
                return NVML_SUCCESS

            def nvmlDeviceSetGpuLockedClocks(self, _h, min_mhz, max_mhz):
                lo = int(getattr(min_mhz, "value", min_mhz))
                hi = int(getattr(max_mhz, "value", max_mhz))
                calls.append(("set_locked_clocks", lo, hi))
                if reject_min210["reject"] and lo > 0:
                    return NVML_ERROR_INVALID_ARGUMENT
                return NVML_SUCCESS

            def nvmlDeviceResetGpuLockedClocks(self, _h):
                calls.append(("reset_locked_clocks",))
                return NVML_SUCCESS

            def nvmlDeviceSetClockOffsets(self, _h, info_ptr):
                info = info_ptr._obj
                calls.append(("set_clock_offset", int(info.type), int(info.clockOffsetMHz)))
                if fail_mem_once["fail"] and int(info.type) == NVML_CLOCK_MEM and int(info.clockOffsetMHz) != 0:
                    fail_mem_once["fail"] = False
                    return 999
                return NVML_SUCCESS

            def nvmlDeviceSetPowerManagementLimit(self, _h, mw):
                calls.append(("set_power_limit", int(getattr(mw, "value", mw))))
                return NVML_SUCCESS

            def nvmlDeviceGetPowerManagementDefaultLimit(self, _h, out_ptr):
                out_ptr._obj.value = 360000
                return NVML_SUCCESS

            def nvmlDeviceGetPowerManagementLimitConstraints(self, _h, lo_ptr, hi_ptr):
                lo_ptr._obj.value = 150000
                hi_ptr._obj.value = 400000
                return NVML_SUCCESS

            def nvmlDeviceGetClockOffsets(self, _h, info_ptr):
                info = info_ptr._obj
                if int(info.type) == NVML_CLOCK_GRAPHICS:
                    info.minClockOffsetMHz = -500
                    info.maxClockOffsetMHz = 1000
                else:
                    info.minClockOffsetMHz = -2000
                    info.maxClockOffsetMHz = 6000
                return NVML_SUCCESS

        nv = NvmlGpuBackend(device_index=0)
        nv._lib = FakeNvmlLib()
        nv._initialized = True
        nv._handle = ctypes.c_void_p(0x1234)
        nv._last_caps = {
            "coreOffsetRangeMhz": [-500, 1000],
            "memOffsetRangeMhz": [-2000, 6000],
            "powerLimitDefaultWatts": 360.0,
            "powerLimitRangeWatts": [150.0, 400.0],
        }

        # Case A: Capped apply -> lock clocks FIRST before writing +660 core offset
        calls.clear()
        ok_a, err_a = nv.apply_settings({
            "coreClockOffsetMhz": 660,
            "maxLockedClockMhz": 2535,
            "memClockOffsetMhz": 6000,
            "powerLimitWatts": 288.0,
        })
        self.assertTrue(ok_a, err_a)
        idx_lock = calls.index(("set_locked_clocks", 210, 2535))
        idx_core = calls.index(("set_clock_offset", NVML_CLOCK_GRAPHICS, 660))
        idx_mem = calls.index(("set_clock_offset", NVML_CLOCK_MEM, 6000))
        self.assertLess(idx_lock, idx_core, f"set_locked_clocks MUST precede +core offset: {calls}")
        self.assertLess(idx_lock, idx_mem, f"set_locked_clocks MUST precede +mem offset: {calls}")

        # Case B: Uncapping transition (Phase 2 -> Phase 3) -> zero Core offset FIRST, THEN unlock clocks!
        calls.clear()
        ok_b, err_b = nv.apply_settings({
            "coreClockOffsetMhz": 0,
            "maxLockedClockMhz": None,
            "memClockOffsetMhz": 250,
            "powerLimitWatts": 360.0,
        })
        self.assertTrue(ok_b, err_b)
        idx_core0 = calls.index(("set_clock_offset", NVML_CLOCK_GRAPHICS, 0))
        idx_unlock = calls.index(("reset_locked_clocks",))
        self.assertLess(idx_core0, idx_unlock, f"Core offset 0 MUST precede reset_locked_clocks: {calls}")

        # Case C: reset_to_stock() -> zero Core & Mem FIRST, THEN unlock clocks!
        calls.clear()
        ok_c, err_c = nv.reset_to_stock()
        self.assertTrue(ok_c, err_c)
        idx_rc0 = calls.index(("set_clock_offset", NVML_CLOCK_GRAPHICS, 0))
        idx_rm0 = calls.index(("set_clock_offset", NVML_CLOCK_MEM, 0))
        idx_runl = calls.index(("reset_locked_clocks",))
        self.assertLess(idx_rc0, idx_runl, f"reset_to_stock must zero core before unlock: {calls}")
        self.assertLess(idx_rm0, idx_runl, f"reset_to_stock must zero mem before unlock: {calls}")

        # Case D: Failure mid-apply triggers rollback that zeroes offsets BEFORE unlocking clocks!
        calls.clear()
        fail_mem_once["fail"] = True
        ok_d, _err_d = nv.apply_settings({
            "coreClockOffsetMhz": 500,
            "maxLockedClockMhz": 2800,
            "memClockOffsetMhz": 3000,
        })
        self.assertFalse(ok_d)
        rb_start = calls.index(("set_clock_offset", NVML_CLOCK_MEM, 3000)) + 1
        rb_calls = calls[rb_start:]
        self.assertLess(
            rb_calls.index(("set_clock_offset", NVML_CLOCK_GRAPHICS, 0)),
            rb_calls.index(("reset_locked_clocks",)),
            f"Rollback must zero core before unlocking clocks: {rb_calls}",
        )

        # Case E: NVML_ERROR_INVALID_ARGUMENT fallback on min=210 retries min=0 cleanly
        calls.clear()
        reject_min210["reject"] = True
        ok_e, err_e = nv.apply_settings({"coreClockOffsetMhz": 300, "maxLockedClockMhz": 2820, "memClockOffsetMhz": 0})
        self.assertTrue(ok_e, err_e)
        self.assertIn(("set_locked_clocks", 210, 2820), calls)
        self.assertIn(("set_locked_clocks", 0, 2820), calls)
        self.assertLess(calls.index(("set_locked_clocks", 0, 2820)), calls.index(("set_clock_offset", NVML_CLOCK_GRAPHICS, 300)))

    def test_gpu_recovery_order_stop_during_recovery_and_stale_running_reconciliation(self) -> None:
        """Verify:
        1. _recover_from_failure kills stress worker FIRST, retries reset_to_stock AFTER wait_for_driver_recovery
           when initial reset fails during an XID, and clears pre-commit guard only after stock reset succeeds.
        2. User stop during recovery transitions to STOPPED (not ABORTED).
        3. Stale gpu_state.json status=RUNNING + ARMED guard reconciles to ABORTED in Web API & TUI (re-enabling controls).
        4. Web API /api/gpu/start & /api/gpu/stress reject invalid numeric params with HTTP 400 (never 500)."""
        with tempfile.TemporaryDirectory(prefix="uv-test-gpu-rec-") as td:
            events: list[str] = []

            class FlakyResetHw(SimulatedGpuBackend):
                def __init__(self) -> None:
                    super().__init__(core_steady_fail_offset=90, core_transient_fail_offset=90)
                    self.fail_next_reset = True

                def reset_to_stock(self):
                    if self.fail_next_reset:
                        self.fail_next_reset = False
                        events.append("reset_fail")
                        return False, "NVML handle stale during XID"
                    events.append("reset_ok")
                    return super().reset_to_stock()

                def wait_for_driver_recovery(self, timeout_sec: float = 15.0):
                    events.append("wait_recovery")
                    return super().wait_for_driver_recovery(timeout_sec)

            class TrackingStress(SimulatedGpuStressClient):
                def reset_contexts_after_fault(self) -> None:
                    events.append("kill_worker")
                    super().reset_contexts_after_fault()

                def initialize(self):
                    events.append("stress_init")
                    return super().initialize()

            hw1 = FlakyResetHw()
            st1 = TrackingStress(hw1)
            orch1 = GpuUndervoltOrchestrator(td, hw1, st1, goal_preset="SweetSpot", tune_profile="SelfTest")
            orch1._state = {"tdrRecoveryCount": 0}
            arm_gpu_precommit_guard(td, "phase1_core_sweep", {"gpuName": "RTX 5080"}, {"coreClockOffsetMhz": 90, "memClockOffsetMhz": 0})
            ok_rec = orch1._recover_from_failure("Phase1_CoreVfSweep", "Simulated Xid 13")
            self.assertTrue(ok_rec)
            self.assertEqual(
                events,
                ["kill_worker", "reset_fail", "wait_recovery", "reset_ok", "stress_init"],
                f"Wrong recovery call sequence: {events}",
            )
            self.assertEqual(load_gpu_precommit_guard(td)["status"], "CLEAR")

            # Case 2: Stop requested during recovery -> STOPPED (not ABORTED!)
            class StopDuringRecoveryHw(SimulatedGpuBackend):
                def __init__(self, root: str) -> None:
                    super().__init__(core_steady_fail_offset=45, core_transient_fail_offset=45)
                    self._root = root

                def wait_for_driver_recovery(self, timeout_sec: float = 15.0):
                    request_gpu_stop(self._root)
                    return False, "Interrupted by stop"

            hw2 = StopDuringRecoveryHw(td)
            st2 = SimulatedGpuStressClient(hw2)
            res_stop = GpuUndervoltOrchestrator(td, hw2, st2, goal_preset="SweetSpot", tune_profile="SelfTest").run()
            self.assertEqual(res_stop["status"], "STOPPED", f"Expected STOPPED, got {res_stop.get('status')}: {res_stop.get('abortReason')}")

            # Case 3: Stale RUNNING + ARMED guard -> reconciled to ABORTED in both Web API & TUI
            arm_gpu_precommit_guard(
                td,
                "phase1_core_sweep",
                {"gpuName": "NVIDIA GeForce RTX 5080", "pciDeviceId": "10de:2c02"},
                {"coreClockOffsetMhz": 330, "maxLockedClockMhz": 2820, "memClockOffsetMhz": 0},
            )
            save_gpu_state(td, {
                "schemaVersion": 1,
                "status": "RUNNING",
                "goalPreset": "SweetSpot",
                "tuneProfile": "Standard",
                "percentComplete": 35.0,
                "currentPhase": "Phase1_CoreVfSweep",
                "stageLabel": "Phase 1/4: Testing Core +330 MHz...",
            })
            rec_st = reconcile_gpu_state(td, load_gpu_state(td), gpu_alive=False)
            self.assertIsNotNone(rec_st)
            self.assertEqual(rec_st["status"], "ABORTED")
            self.assertIn("+330 MHz", rec_st["abortReason"])

            sim_cpu = SimHardwareBackend(true_limits=[-30, -30], hard_crash_core=-1)
            tui_frame = render_dashboard_frame(td, sim_cpu.info(), sim_cpu.telemetry(), None, 8484)
            self.assertIn("GPU FINDER ABORTED", tui_frame)
            self.assertNotIn("GPU UNDERVOLT FINDER (SweetSpot", tui_frame)

            srv, ctx = create_server(data_root=td, host="127.0.0.1", port=0, simulate=True)
            wport = srv.server_address[1]
            wth = threading.Thread(target=srv.serve_forever, daemon=True)
            wth.start()
            try:
                wbase = f"http://127.0.0.1:{wport}"
                hdrs = {"Content-Type": "application/json", "X-Undervolty-Csrf": ctx.csrf_token}
                with urllib.request.urlopen(f"{wbase}/api/gpu/status", timeout=5) as r:
                    gj = json.loads(r.read().decode("utf-8"))
                self.assertFalse(gj["gpuRunnerAlive"])
                self.assertEqual(gj["gpuDiscoveryState"]["status"], "ABORTED")
                self.assertIn("+330 MHz", gj["gpuDiscoveryState"]["abortReason"])

                # Case 4: Invalid numeric parameters return HTTP 400 INVALID_PARAMETER (never 500)
                for path_u, bad_body in (
                    ("/api/gpu/stress", {"op": "combined", "durationMs": "not-a-number"}),
                    ("/api/gpu/start", {"goalPreset": "SweetSpot", "safetyMarginCoreMhz": "bad"}),
                ):
                    req_bad = urllib.request.Request(
                        f"{wbase}{path_u}",
                        data=json.dumps(bad_body).encode("utf-8"),
                        headers=hdrs,
                        method="POST",
                    )
                    got_code = 0
                    got_err = ""
                    try:
                        urllib.request.urlopen(req_bad, timeout=5)
                    except urllib.error.HTTPError as he:
                        got_code = he.code
                        got_err = json.loads(he.read().decode("utf-8")).get("error", "")
                    self.assertEqual(got_code, 400, f"{path_u} returned {got_code} instead of 400")
                    self.assertEqual(got_err, "INVALID_PARAMETER")

                # Case 5: RAM-backed /tmp gpu_orchestrator.lock (0 FAT32 write FDs on UVDATA) + O_CLOEXEC
                lp = get_gpu_lock_path(td)
                self.assertTrue(lp.startswith("/tmp/undervolty-gpu-orch-"), f"Expected RAM /tmp GPU lock, got {lp}")
                self.assertFalse(lp.startswith(os.path.abspath(td)))
                glk = GpuOrchestratorLock(td)
                self.assertTrue(glk.acquire())
                try:
                    self.assertTrue(is_gpu_orchestrator_running(td))
                    self.assertFalse(os.path.exists(os.path.join(td, "state", "gpu_orchestrator.lock")))
                    self.assertFalse(os.get_inheritable(glk._fd))
                finally:
                    glk.release()
                self.assertFalse(is_gpu_orchestrator_running(td))
                fb_lp = get_gpu_lock_path(td, tmp_dir="/nonexistent-uv-tmp-dir")
                self.assertEqual(fb_lp, os.path.join(os.path.abspath(td), "state", "gpu_orchestrator.lock"))

                # Case 6: Real server mid-flight standalone /api/gpu/stress distinguishes gpuFinderAlive=False
                #         vs gpuStressInFlight=True, and rejects concurrent /api/gpu/reset & /api/gpu/stop cleanly!
                import undervolty_web as uw_mod
                orig_stress_fn = uw_mod.run_standalone_gpu_stress
                started_ev = threading.Event()
                release_ev = threading.Event()
                def _slow_stress(**kwargs):
                    started_ev.set()
                    release_ev.wait(timeout=4.0)
                    return {"ok": True, "op": kwargs.get("op"), "result": {"passed": True, "metrics": {"computeGflops": 52000.0}}}
                uw_mod.run_standalone_gpu_stress = _slow_stress
                try:
                    stress_out: dict = {}
                    def _run_stress_req():
                        req_st = urllib.request.Request(
                            f"{wbase}/api/gpu/stress",
                            data=json.dumps({"op": "combined", "simulate": True}).encode("utf-8"),
                            headers=hdrs,
                            method="POST",
                        )
                        with urllib.request.urlopen(req_st, timeout=6) as r:
                            stress_out["res"] = json.loads(r.read().decode("utf-8"))
                    st_th = threading.Thread(target=_run_stress_req, daemon=True)
                    st_th.start()
                    self.assertTrue(started_ev.wait(timeout=3.0), "In-flight GPU stress hook did not start")
                    with urllib.request.urlopen(f"{wbase}/api/status", timeout=5) as r:
                        mid_status = json.loads(r.read().decode("utf-8"))
                    gs_mid = mid_status["gpuStatus"]
                    self.assertTrue(gs_mid["gpuRunnerAlive"])
                    self.assertFalse(gs_mid["gpuFinderAlive"])
                    self.assertTrue(gs_mid["gpuStressInFlight"])

                    for blocked_ep in ("/api/gpu/reset", "/api/gpu/stop"):
                        req_blk = urllib.request.Request(f"{wbase}{blocked_ep}", data=b"{}", headers=hdrs, method="POST")
                        blk_code = 0
                        blk_err = ""
                        try:
                            urllib.request.urlopen(req_blk, timeout=5)
                        except urllib.error.HTTPError as he:
                            blk_code = he.code
                            blk_err = json.loads(he.read().decode("utf-8")).get("error", "")
                        self.assertEqual(blk_code, 400, f"{blocked_ep} during stress returned {blk_code}, expected 400")
                        self.assertEqual(blk_err, "GPU_STRESS_ACTIVE")
                    self.assertFalse(os.path.exists(get_gpu_stop_flag_path(td)), "Blocked /api/gpu/reset or /api/gpu/stop left stale gpu_stop.flag")

                    release_ev.set()
                    st_th.join(timeout=5.0)
                    self.assertTrue(stress_out.get("res", {}).get("ok"))
                finally:
                    release_ev.set()
                    uw_mod.run_standalone_gpu_stress = orig_stress_fn
            finally:
                srv.shutdown()
                srv.server_close()

    def test_uv_gpustress_vulkan12_contracts_compile_and_lavapipe_live(self) -> None:
        """Verify critical Vulkan 1.2 & init contracts and live Lavapipe 3D + RT + Compute + VRAM execution when available."""
        usb_os_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        with open(os.path.join(usb_os_root, "tools", "uv-gpustress.c"), encoding="utf-8") as cf:
            gs_c = cf.read()
        # Bug #1: BLAS vertexFormat MUST be VK_FORMAT_R32G32B32_SFLOAT (106), NOT R32_SFLOAT (100)!
        self.assertIn("vertexFormat = 106;", gs_c)
        self.assertNotIn("vertexFormat = 100;", gs_c)
        # Bug #2: BLAS & TLAS build-size queries MUST use DEVICE_KHR (1), NOT HOST_KHR (0)!
        self.assertGreaterEqual(gs_c.count("vk->fnAsSizes(vk->device, 1,"), 2)
        self.assertNotIn("vk->fnAsSizes(vk->device, 0,", gs_c)
        # Bug #3: run_vram_vulkan MUST emit COMPUTE->COMPUTE vkCmdPipelineBarrier between ping-pong dispatches!
        vram_idx = gs_c.index("static void run_vram_vulkan(")
        vram_end = gs_c.index("static void run_vram_check(", vram_idx)
        self.assertIn("vk_cmd_compute_barrier", gs_c[vram_idx:vram_end])
        self.assertIn("vkCmdPipelineBarrier", gs_c)
        # Bug #4: vk_submit_and_wait MUST unconditionally lock vk->queue_lock around vkQueueSubmit!
        sub_idx = gs_c.index("static int32_t vk_submit_and_wait(")
        sub_end = gs_c.index("static void vk_release(", sub_idx)
        self.assertNotIn("if (vk->shared_queue) pthread_mutex_lock", gs_c[sub_idx:sub_end])
        self.assertIn("pthread_mutex_lock(&vk->queue_lock);", gs_c[sub_idx:sub_end])

        # Bug #8: init loads nvidia-drm with modeset=0 fbdev=0 to preserve simpledrm tty1!
        with open(os.path.join(usb_os_root, "init", "init"), encoding="utf-8") as inf:
            init_sh = inf.read()
        self.assertIn("nvidia-drm.ko\" modeset=0 fbdev=0", init_sh)
        self.assertNotIn("nvidia-drm.ko\" modeset=1 fbdev=1", init_sh)

        if sys.platform.startswith("linux") and shutil.which("gcc"):
            with tempfile.TemporaryDirectory(prefix="uv-test-gpustress-cc-") as td:
                out_bin = os.path.join(td, "uv-gpustress")
                cc = subprocess.run(
                    [
                        "gcc", "-O2", "-Wall", "-Wextra", "-Werror", "-std=gnu11",
                        "-I", os.path.join(usb_os_root, "tools"),
                        os.path.join(usb_os_root, "tools", "uv-gpustress.c"),
                        "-o", out_bin, "-ldl", "-lpthread", "-lm",
                    ],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(cc.returncode, 0, f"uv-gpustress.c failed -Werror compile:\n{cc.stderr}")
                st_cp = subprocess.run([out_bin, "--selftest"], capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(st_cp.returncode, 0, st_cp.stderr)
                st_doc = json.loads(st_cp.stdout)
                self.assertTrue(st_doc["ok"] and st_doc["spirvMagicOk"] and st_doc["mismatchCaught"])

                # If Mesa Lavapipe software Vulkan 1.2 ICD is installed on host Linux, exercise the REAL Vulkan 3D + RT + Compute + VRAM paths!
                lvp_icd = "/usr/share/vulkan/icd.d/lvp_icd.x86_64.json"
                if not os.path.isfile(lvp_icd):
                    lvp_icd = "/usr/share/vulkan/icd.d/lvp_icd.json"
                if os.path.isfile(lvp_icd):
                    env = dict(os.environ)
                    env["VK_ICD_FILENAMES"] = lvp_icd
                    env["VK_DRIVER_FILES"] = lvp_icd
                    env["UV_ALLOW_SW_VULKAN"] = "1"
                    env["UV_DISABLE_CUDA"] = "1"
                    env["UV_SMALL_WORKLOAD"] = "1"
                    pr = subprocess.run([out_bin, "--probe"], capture_output=True, text=True, timeout=20, env=env, check=False)
                    self.assertEqual(pr.returncode, 0, pr.stderr)
                    pj = json.loads(pr.stdout)
                    self.assertTrue(pj["vulkan3dSupported"], f"Lavapipe Vulkan 3D failed: {pj}")
                    self.assertTrue(pj["rtCoresSupported"], f"Lavapipe Vulkan RT failed: {pj}")

                    rpc_in = "\n".join([
                        json.dumps({"op": "init"}),
                        json.dumps({"op": "combined", "durationMs": 450, "captureRef": True}),
                        json.dumps({"op": "combined", "durationMs": 450, "captureRef": False}),
                        json.dumps({"op": "vram", "passes": 4, "captureRef": True}),
                        json.dumps({"op": "vram", "passes": 4, "captureRef": False}),
                        json.dumps({"op": "release"}),
                        json.dumps({"op": "quit"}),
                    ]) + "\n"
                    wrk = subprocess.run(
                        [out_bin, "--worker"],
                        input=rpc_in, capture_output=True, text=True, timeout=45, env=env, check=False,
                    )
                    self.assertEqual(wrk.returncode, 0, wrk.stderr)
                    lines = [json.loads(ln) for ln in wrk.stdout.splitlines() if ln.strip()]
                    self.assertEqual(len(lines), 7, f"Unexpected worker output: {wrk.stdout}")
                    self.assertTrue(lines[0]["ok"] and lines[0]["vulkan3dActive"] and lines[0]["rtCoresActive"] and lines[0]["vulkanComputeFallback"])
                    self.assertTrue(lines[1]["ok"] and lines[1]["result"]["passed"])
                    self.assertTrue(lines[2]["ok"] and lines[2]["result"]["passed"])
                    self.assertEqual(lines[1]["rtRefHex"], lines[2]["rtRefHex"])
                    self.assertNotEqual(lines[1]["rtRefHex"], "0xF52D0FB3CE30B025", "RT shader hit zero triangles (degenerate BVH)!")
                    self.assertTrue(lines[3]["ok"] and lines[3]["result"]["passed"])
                    self.assertTrue(lines[4]["ok"] and lines[4]["result"]["passed"])
                    self.assertEqual(lines[3]["vramRefHex"], lines[4]["vramRefHex"])
                    self.assertGreater(lines[3]["result"]["metrics"]["vramBandwidthGbs"], 0.0)

    def test_gpu_live_heartbeat_instant_start_boot_diag_and_tui_view(self) -> None:
        """Verify instant startup gpu_state.json, RAM /tmp live heartbeat, boot_diag explanations,
        logs/gpu_orchestrator.log milestones, Web liveTelemetry merge, and live TUI GPU dashboard rendering."""
        with tempfile.TemporaryDirectory(prefix="uv-test-gpu-live-") as td, \
             tempfile.TemporaryDirectory(prefix="uv-test-gpu-tmp-") as tmp_dir, \
             tempfile.TemporaryDirectory(prefix="uv-test-gpu-pci-") as pci_root:
            # 1. write_initial_starting_gpu_state persists RUNNING gpu_state.json + live heartbeat + log in <50ms
            init_st = write_initial_starting_gpu_state(
                td,
                goal_preset="Quiet",
                tune_profile="Quick",
                safety_margin_core_mhz=-15,
                safety_margin_mem_mhz=-250,
                is_simulated=True,
                tmp_dir=tmp_dir,
            )
            self.assertEqual(init_st["status"], "RUNNING")
            self.assertEqual(init_st["percentComplete"], 1.0)
            loaded_st = load_gpu_state(td)
            self.assertIsNotNone(loaded_st)
            self.assertEqual(loaded_st["status"], "RUNNING")
            self.assertIn("Probing GPU driver", loaded_st["stageLabel"])

            hb0 = read_gpu_live_heartbeat(td, tmp_dir=tmp_dir, max_age_sec=15.0)
            self.assertIsNotNone(hb0)
            self.assertTrue(hb0["active"])
            self.assertEqual(hb0["mode"], "finder")
            self.assertTrue(get_gpu_live_path(td, tmp_dir=tmp_dir).startswith(tmp_dir))

            log_path = os.path.join(td, "logs", "gpu_orchestrator.log")
            self.assertTrue(os.path.isfile(log_path))
            with open(log_path, "r", encoding="utf-8") as lf:
                self.assertIn("[START]", lf.read())

            # 2. Heartbeat write/read + staleness expiration
            hb_path = write_gpu_live_heartbeat(
                td,
                {
                    "active": True,
                    "mode": "finder",
                    "op": "combined",
                    "phaseIndex": 1,
                    "percentComplete": 32.0,
                    "stageLabel": "Phase 1/4: Testing Core +300 MHz...",
                    "stepElapsedSec": 4.2,
                    "stepTargetSec": 8.0,
                    "runElapsedSec": 45.0,
                    "coreClockMhz": 2820,
                    "memClockMhz": 15001,
                    "powerWatts": 274.5,
                    "powerLimitWatts": 360.0,
                    "tempC": 53.0,
                    "fanPct": 42,
                    "pstate": 0,
                    "gpuUtilPct": 99,
                    "coreOffsetMhz": 300,
                    "memOffsetMhz": 0,
                    "maxLockedClockMhz": 2820,
                },
                tmp_dir=tmp_dir,
            )
            hb1 = read_gpu_live_heartbeat(td, tmp_dir=tmp_dir, max_age_sec=15.0)
            self.assertIsNotNone(hb1)
            self.assertEqual(hb1["coreClockMhz"], 2820)
            self.assertAlmostEqual(hb1["powerWatts"], 274.5, places=1)
            # Backdate updatedEpoch -> must expire cleanly
            with open(hb_path, "r", encoding="utf-8") as f:
                stale_doc = json.load(f)
            stale_doc["updatedEpoch"] = time.time() - 30.0
            with open(hb_path, "w", encoding="utf-8") as f:
                json.dump(stale_doc, f)
            self.assertIsNone(read_gpu_live_heartbeat(td, tmp_dir=tmp_dir, max_age_sec=15.0))

            # 3. Boot diagnostic Lockdown & kmodError plain-English explanations
            nv_dev = os.path.join(pci_root, "0000:01:00.0")
            os.makedirs(nv_dev, exist_ok=True)
            with open(os.path.join(nv_dev, "class"), "w", encoding="utf-8") as f:
                f.write("0x030000\n")
            with open(os.path.join(nv_dev, "vendor"), "w", encoding="utf-8") as f:
                f.write("0x10de\n")
            with open(os.path.join(nv_dev, "device"), "w", encoding="utf-8") as f:
                f.write("0x2c02\n")

            bd_lockdown = {
                "kver": "7.0.0-56-generic",
                "simMode": False,
                "hasNvidiaPci": True,
                "gpuSqfsSource": "/mnt/usb/undervolty/gpu-runtime.sqfs",
                "gpuRuntimeMounted": True,
                "loadedNvidiaMods": [],
                "devNodes": {"/dev/nvidiactl": False, "/dev/nvidia0": False},
                "kernelLockdown": "integrity",
                "mountError": "",
                "kmodError": "insmod: Key was rejected by service",
            }
            with open(os.path.join(tmp_dir, "undervolty-gpu-boot-diag.json"), "w", encoding="utf-8") as f:
                json.dump(bd_lockdown, f)
            self.assertEqual(read_gpu_boot_diag(data_root=td, tmp_dir=tmp_dir)["kernelLockdown"], "integrity")
            gs_ld = probe_usb_gpu_status(
                data_root=td,
                pci_root=pci_root,
                nvml_lib_path="/nonexistent/libnvidia-ml.so.1",
                tmp_dir=tmp_dir,
            )
            self.assertEqual(gs_ld["bootDiag"]["kernelLockdown"], "integrity")
            self.assertIn("Kernel Lockdown (integrity)", gs_ld["primaryGpu"]["explanation"])
            self.assertIn("Other OS", gs_ld["primaryGpu"]["explanation"])

            bd_kmod = dict(bd_lockdown, kernelLockdown="none", kmodError="Unknown symbol ecdsa_verify")
            with open(os.path.join(tmp_dir, "undervolty-gpu-boot-diag.json"), "w", encoding="utf-8") as f:
                json.dump(bd_kmod, f)
            gs_km = probe_usb_gpu_status(
                data_root=td,
                pci_root=pci_root,
                nvml_lib_path="/nonexistent/libnvidia-ml.so.1",
                tmp_dir=tmp_dir,
            )
            self.assertIn("Unknown symbol ecdsa_verify", gs_km["primaryGpu"]["explanation"])

            # 4. Full simulated orchestrator run populates gpu_orchestrator.log milestones + final heartbeat
            sim_hw = SimulatedGpuBackend()
            sim_st = SimulatedGpuStressClient(sim_hw)
            orch = GpuUndervoltOrchestrator(data_root=td, hw_backend=sim_hw, stress_client=sim_st, goal_preset="SweetSpot", tune_profile="SelfTest")
            done_st = orch.run()
            self.assertEqual(done_st["status"], "COMPLETED")
            with open(log_path, "r", encoding="utf-8") as lf:
                log_txt = lf.read()
            for marker in ("[START]", "[PHASE0]", "[HW_PROBED]", "[ENGINES_READY]", "[COMPLETED]"):
                self.assertIn(marker, log_txt)
            hb_done = read_gpu_live_heartbeat(td, max_age_sec=15.0)
            self.assertIsNotNone(hb_done)
            self.assertFalse(hb_done["active"])
            self.assertTrue((hb_done.get("lastResult") or {}).get("ok"))

            # 5. ControlCenterContext.get_gpu_status() merges fresh RAM gpuLive into primaryGpu.liveTelemetry
            write_gpu_live_heartbeat(td, {
                "active": True,
                "mode": "finder",
                "op": "combined",
                "phaseIndex": 1,
                "percentComplete": 42.0,
                "stageLabel": "Phase 1/4: Testing Core +315 MHz...",
                "coreClockMhz": 2835,
                "memClockMhz": 15250,
                "powerWatts": 288.4,
                "powerLimitWatts": 360.0,
                "tempC": 55.0,
                "fanPct": 44,
                "pstate": 0,
                "gpuUtilPct": 98,
                "coreOffsetMhz": 315,
                "memOffsetMhz": 0,
                "maxLockedClockMhz": 2820,
            })
            ctx = ControlCenterContext(data_root=td, simulate=True, pci_root=pci_root)
            gs_ctx = ctx.get_gpu_status(force_refresh=True)
            self.assertIsNotNone(gs_ctx.get("gpuLive"))
            lt_ctx = (gs_ctx.get("primaryGpu") or {}).get("liveTelemetry") or {}
            self.assertEqual(lt_ctx.get("coreClockMhz"), 2835)
            self.assertAlmostEqual(lt_ctx.get("powerDrawWatts"), 288.4, places=1)
            self.assertEqual(lt_ctx.get("gpuUtilizationPct"), 98)

            # 6. TUI render_gpu_dashboard_frame covers IDLE, cold-init RUNNING, active RUNNING, COMPLETED, & ABORTED
            f_idle = render_gpu_dashboard_frame(td, gs_km, None, None, 8484, gpu_alive=False)
            f_idle_plain = " ".join(strip_ansi_escapes(f_idle).split())
            self.assertIn("GPU UNDERVOLT FINDER", f_idle_plain)
            self.assertIn("IDLE", f_idle_plain)
            self.assertIn("Unknown symbol ecdsa_verify", f_idle_plain)

            f_cold = render_gpu_dashboard_frame(td, gs_ctx, None, None, 8484, gpu_alive=True)
            self.assertIn("RUNNING", f_cold)
            self.assertIn("LIVE", f_cold)

            f_run = render_gpu_dashboard_frame(
                td, gs_ctx, {"status": "RUNNING", "phaseIndex": 1, "percentComplete": 42.0, "goalPreset": "SweetSpot", "tuneProfile": "Standard", "stageLabel": "Phase 1/4: Testing Core +315 MHz..."},
                gs_ctx["gpuLive"], 8484, gpu_alive=True,
            )
            self.assertIn("2835 MHz", f_run)
            self.assertIn("288.4W", f_run)
            self.assertIn("P1 V/F", f_run)

            f_done = render_gpu_dashboard_frame(td, gs_ctx, done_st, hb_done, 8484, gpu_alive=False)
            self.assertIn("GPU TUNE COMPLETE", f_done)
            self.assertIn("GDDR7 Bandwidth", f_done)
            self.assertIn(done_st["activeProfileFilename"], f_done)

            f_ab = render_gpu_dashboard_frame(
                td, gs_ctx, {"status": "ABORTED", "phaseIndex": 1, "percentComplete": 25.0, "abortReason": "NVML recovery timed out"},
                None, 8484, gpu_alive=False,
            )
            self.assertIn("GPU FINDER ABORTED", f_ab)
            self.assertIn("NVML recovery timed out", f_ab)

            # CPU dashboard surfaces green GPU PROFILE READY banner when completed GPU state exists
            write_gpu_live_heartbeat(td, {"active": False, "mode": "finder", "op": "completed"})
            cpu_frame = render_dashboard_frame(td, {"cpu": {"name": "AMD Ryzen 9 9950X3D"}, "platform": {}}, {}, None, 8484, kernel_lockdown="none", smu_present=True)
            self.assertIn("GPU PROFILE READY", cpu_frame)


if __name__ == "__main__":
    unittest.main(verbosity=2)

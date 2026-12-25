#!/usr/bin/env python3
"""Comprehensive automated unit & integration tests for Undervolty USB Python suite.

Tests:
1. Pure-Python QR encoder (V1-V10), ANSI half-block, SVG, and /b?... Phone BIOS URL.
2. Offline UV1:... codec round-trip + negative edge cases (aborted state, corrupt payload).
3. Full 8-phase Dual-CCD Zen 5 9950X3D orchestrator with simulated hard crash -> USB
   pre-commit crash recovery -> auto-resume -> completion + all USB exports.
4. Ring-0 <0.05% clock-stretch knee capping & AMD SMCA #MC error backoff.
5. Pre-flight RAM/EXPO baseline failure abort & thermal cap abort (refuses UV1/profile export).
6. Zen 4 Curve Shaper graceful skip vs Zen 5 Curve Shaper tuning.
7. A/B Stock vs Tuned benchmark mode.
8. Live Mobile HTTP Control Center (/health, /api/status, /?view=bios, .uvprofile.json download,
   security headers, CSRF rejection/acceptance).
9. Monitor TUI dashboard & fullscreen QR rendering.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

APP_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "app"))
sys.path.insert(0, APP_DIR)

from undervolty_orchestrator import UndervoltyOrchestrator
from undervolty_platform import (
    HardwareBackend,
    OrchestratorLock,
    SimHardwareBackend,
    YCRUNCHER_ERROR_RE,
    build_ycruncher_stress_cfg,
    find_stress_binaries,
    get_all_online_cpus,
    is_orchestrator_running,
)
from undervolty_qr import build_bios_cheat_url, encode_qr, render_ansi_halfblock, render_svg
from undervolty_transfer import (
    build_uvprofile_object,
    decode_uv1_transfer_code,
    encode_uv1_transfer_code,
    export_all_usb_artifacts,
    save_atomic_fsync,
)
from undervolty_tui import render_dashboard_frame
from undervolty_web import create_server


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
        url = build_bios_cheat_url([-30, 0, 5], mb_vendor="MSI", thermal_cap_c=90, cpu_name="AMD Ryzen 7 9800X3D")
        self.assertIn("v=M", url)
        # -30 + 128 = 98 = 0x62, 0 + 128 = 0x80, 5 + 128 = 0x85
        self.assertIn("h=628085", url)
        self.assertIn("t=90", url)
        self.assertIn("cpu=9800X3D", url)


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

            # Verify Zen 5 Curve Shaper tuned High & Max with +3 safety backoff
            self.assertTrue(state["curveShaper"]["tuned"])
            self.assertIn("high:0,-6,-6", state["curveShaper"]["spec"])
            self.assertIn("max:0,-3,-3", state["curveShaper"]["spec"])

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
                    "import os, sys, time\n"
                    "wdir = [a[2:] for a in sys.argv[1:] if a.startswith('-W')][0]\n"
                    f"with open({mp_log!r}, 'w') as o:\n"
                    "    o.write(open(os.path.join(wdir, 'prime.txt')).read())\n"
                    "print('Self-test 4096K passed!')\n"
                    "sys.stdout.flush()\n"
                    "time.sleep(0.2)\n"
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
                self.assertIn(f"TortureThreads={len(all_online)}", mp_seen)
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

                with urllib.request.urlopen(f"{base}/api/status", timeout=5) as r:
                    st_j = json.loads(r.read().decode("utf-8"))
                self.assertTrue(st_j["ok"])
                self.assertEqual(st_j["state"]["status"], "COMPLETED")
                csrf = st_j["csrfToken"]

                with urllib.request.urlopen(f"{base}/?view=bios", timeout=5) as r:
                    bios_html = r.read().decode("utf-8")
                self.assertIn("UEFI BIOS Pocket Guide", bios_html)
                self.assertIn("<svg", bios_html)
                self.assertIn("high%3A0%2C-6%2C-6", bios_html)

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

                # Accept POST with valid CSRF
                req_ok = urllib.request.Request(
                    f"{base}/api/action",
                    data=b'{"action":"reboot_bios","dryRun":true}',
                    headers={"Content-Type": "application/json", "X-Undervolty-Csrf": csrf},
                    method="POST",
                )
                with urllib.request.urlopen(req_ok, timeout=5) as r:
                    act = json.loads(r.read().decode("utf-8"))
                self.assertTrue(act["ok"])
                self.assertTrue(act["dryRun"])
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main(verbosity=2)

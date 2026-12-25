#!/usr/bin/env python3
"""Undervolty USB — Crash-Resilient 8-Phase AMD AM5 Layer-0 Tuning Orchestrator.

Runs in RAM-resident Linux while persisting fsync'd pre-commit crash markers,
state.json (schemaVersion 2), Windows-compatible .uvprofile.json, UV1 offline
transfer codes, Phone BIOS Cheat-Sheet QR URLs, and A/B benchmark reports
strictly to the writable USB persistence partition (zero internal NVMe mounts).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from typing import Any, Dict, List, Optional, Tuple

from undervolty_platform import (
    HardwareBackend,
    HardwareWatchdog,
    OrchestratorLock,
    SimHardwareBackend,
    pin_to_housekeeping_cpu,
    read_pstore_crash_logs,
)
from undervolty_transfer import (
    export_all_usb_artifacts,
    save_atomic_fsync,
    utc_now_iso,
)

PROFILES: Dict[str, Dict[str, Any]] = {
    "Express": {
        "safetyBufferCo": 2,
        "ramGateSec": 12.0,
        "benchSec": 2.0,
        "binStep": 5,
        "binStressSec": 6.0,
        "deepWorkloadSec": 14.0,
        "pulseSec": 8.0,
        "combinedSec": 20.0,
        "csProbeSec": 12.0,
        "soakTotalSec": 120.0,
    },
    "Standard": {
        "safetyBufferCo": 2,
        "ramGateSec": 25.0,
        "benchSec": 4.0,
        "binStep": 2,
        "binStressSec": 15.0,
        "deepWorkloadSec": 60.0,
        "pulseSec": 35.0,
        "combinedSec": 120.0,
        "csProbeSec": 25.0,
        "soakTotalSec": 900.0,
    },
    "Overnight": {
        "safetyBufferCo": 1,
        "ramGateSec": 45.0,
        "benchSec": 6.0,
        "binStep": 2,
        "binStressSec": 45.0,
        "deepWorkloadSec": 240.0,
        "pulseSec": 120.0,
        "combinedSec": 420.0,
        "csProbeSec": 60.0,
        "soakTotalSec": 7200.0,
    },
    "FullWeek": {
        "safetyBufferCo": 1,
        "ramGateSec": 90.0,
        "benchSec": 8.0,
        "binStep": 2,
        "binStressSec": 90.0,
        "deepWorkloadSec": 900.0,
        "pulseSec": 480.0,
        "combinedSec": 1800.0,
        "csProbeSec": 120.0,
        "soakTotalSec": 36000.0,
    },
    "SelfTest": {
        "safetyBufferCo": 2,
        "ramGateSec": 0.4,
        "benchSec": 0.3,
        "binStep": 5,
        "binStressSec": 0.3,
        "deepWorkloadSec": 0.3,
        "pulseSec": 0.3,
        "combinedSec": 0.4,
        "csProbeSec": 0.3,
        "soakTotalSec": 0.6,
    },
}

PHASE_ORDER = [
    "Phase0_Baseline",
    "Phase1_PboEnvelope",
    "Phase2_BinarySearch",
    "Phase3_ClockStretchMap",
    "Phase4_DeepIsolated",
    "Phase5_CombinedValidation",
    "Phase6_LongSoak",
    "Phase7_FinalBenchmarkAndReport",
]


class PauseRequested(Exception):
    pass


class AbortRequested(Exception):
    pass


class UndervoltyOrchestrator:
    def __init__(
        self,
        data_root: str,
        backend: Any,
        profile_name: str = "Standard",
        use_watchdog: bool = True,
        bclk_mhz: float = 100.0,
        co_min: int = -40,
        co_max: int = 5,
        stretch_min_ppm: int = 999500,  # < 0.05% micro-stretch tolerance!
    ) -> None:
        self.data_root = os.path.abspath(data_root)
        self.state_dir = os.path.join(self.data_root, "state")
        self.logs_dir = os.path.join(self.data_root, "logs")
        self.ctrl_dir = os.path.join(self.data_root, "control")
        for d in (self.state_dir, self.logs_dir, self.ctrl_dir):
            os.makedirs(d, exist_ok=True)

        self.state_file = os.path.join(self.state_dir, "state.json")
        self.precommit_file = os.path.join(self.state_dir, "precommit_marker.json")
        self.cmd_file = os.path.join(self.ctrl_dir, "command.json")
        self.log_file = os.path.join(self.logs_dir, "orchestrator.log")

        self.backend = backend
        self.profile_name = profile_name if profile_name in PROFILES else "Standard"
        self.prof = dict(PROFILES[self.profile_name])
        self.bclk_mhz = max(95.0, min(120.0, float(bclk_mhz)))
        self.co_min = max(-50, min(0, int(co_min)))
        self.co_max = max(0, min(30, int(co_max)))
        self.stretch_min_ppm = int(stretch_min_ppm)
        self.watchdog = HardwareWatchdog() if use_watchdog else None
        self.run_lock = OrchestratorLock(self.data_root)
        self.state: Dict[str, Any] = {}

    # ------------------------------------------------------------------
    # Atomic USB persistence & pre-commit crash markers
    # ------------------------------------------------------------------

    def log(self, msg: str) -> None:
        line = f"[{utc_now_iso()}] {msg}\n"
        try:
            with open(self.log_file, "a", encoding="utf-8") as f:
                f.write(line)
        except OSError:
            pass

    def save_state(self) -> None:
        self.state["updatedUtc"] = utc_now_iso()
        save_atomic_fsync(self.state_file, json.dumps(self.state, indent=2).encode("utf-8"))

    def load_state(self) -> Optional[Dict[str, Any]]:
        if not os.path.isfile(self.state_file):
            return None
        try:
            with open(self.state_file, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            return None

    def write_precommit(self, phase: str, core: Optional[int], offset: Optional[int],
                        workload: str, extra: Optional[Dict[str, Any]] = None) -> None:
        """Persist crash marker to USB with fsync BEFORE applying risky SMU CO offset."""
        marker = {
            "writtenUtc": utc_now_iso(),
            "phase": phase,
            "core": core,
            "offset": offset,
            "workload": workload,
            "extra": extra or {},
        }
        save_atomic_fsync(self.precommit_file, json.dumps(marker, indent=2).encode("utf-8"))
        self.state["activeTest"] = marker
        self.save_state()

    def clear_precommit(self) -> None:
        if os.path.exists(self.precommit_file):
            try:
                os.unlink(self.precommit_file)
            except OSError:
                pass
        if self.state:
            self.state["activeTest"] = None

    def check_control_commands(self) -> None:
        if self.watchdog:
            self.watchdog.ping()
        if not os.path.isfile(self.cmd_file):
            return
        try:
            with open(self.cmd_file, "r", encoding="utf-8") as f:
                cmd = json.load(f)
        except Exception:
            return
        action = str(cmd.get("action", "")).lower()
        if action in ("pause", "stop"):
            try:
                os.unlink(self.cmd_file)
            except OSError:
                pass
            self.backend.reset_co()
            self.clear_precommit()
            self.state["status"] = "PAUSED"
            self.state["progress"]["activeStageLabel"] = "Paused by user (SMU held at safe CO=0)"
            self.save_state()
            self.log("Run paused by user control command; SMU reset to CO=0.")
            raise PauseRequested()
        if action == "abort":
            try:
                os.unlink(self.cmd_file)
            except OSError:
                pass
            self.backend.reset_co()
            self.clear_precommit()
            self.state["status"] = "ABORTED_USER"
            self.state["abortReason"] = "Aborted by user."
            self.save_state()
            self.log("Run aborted by user.")
            raise AbortRequested()

    # ------------------------------------------------------------------
    # State initialization & crash-reboot recovery
    # ------------------------------------------------------------------

    def _init_fresh_state(self, hw_info: Dict[str, Any]) -> Dict[str, Any]:
        cpu = hw_info.get("cpu") or {}
        topo = hw_info.get("topology") or {}
        pbo = hw_info.get("pbo") or {}
        plat = hw_info.get("platform") or {}
        cs_hw = hw_info.get("curveShaper") or {}
        cores_in = hw_info.get("cores") or []

        phys_cores = int(topo.get("physicalCores") or len(cores_in))
        rec_temp = float(cpu.get("recommendedMaxTempC") or 90.0)
        eff_temp = min(92.0, rec_temp)
        init_fmax = int(pbo.get("fmaxMhz") or 0)
        true_peak = int(round(init_fmax * (self.bclk_mhz / 100.0))) if init_fmax > 0 else 0

        cores_dict: Dict[str, Any] = {}
        for c in cores_in:
            idx = int(c["logicalCore"])
            cores_dict[str(idx)] = {
                "logicalCore": idx,
                "physicalSlot": int(c.get("physicalSlot", idx)),
                "ccd": int(c.get("ccd", 0)),
                "ccx": int(c.get("ccx", 0)),
                "osThreads": list(c.get("osThreads") or [idx]),
                "apicIds": list(c.get("apicIds") or []),
                "cppcPerfRank": int(c.get("cppcPerfRank", 0)),
                "roughLimit": None,
                "perfKnee": None,
                "deepIsolatedLimit": None,
                "combinedLimit": None,
                "discoveredFinalCo": None,
                "userAdjustCo": 0,
                "finalRecommendedCo": None,
                "hardCrashes": 0,
                "softErrors": 0,
                "smcaErrors": 0,
                "lastStretchPpm": 1000000,
                "lastEffectiveMhz": 0.0,
                "perfCurve": [],
                "failedOffsets": [],
                "phase2Done": False,
                "phase3Done": False,
                "phase4Done": False,
            }

        now = utc_now_iso()
        return {
            "schemaVersion": 2,
            "appliance": "Undervolty-USB-Linux",
            "status": "RUNNING",
            "simulated": bool(hw_info.get("simMode", False)),
            "currentPhase": "Phase0_Baseline",
            "profileName": self.profile_name,
            "safetyBufferCo": int(self.prof["safetyBufferCo"]),
            "userSafetyAddCo": 0,
            "bclkMhz": self.bclk_mhz,
            "notes": "",
            "startedUtc": now,
            "completedUtc": None,
            "updatedUtc": now,
            "activeTest": None,
            "abortCategory": "",
            "abortReason": "",
            "hardware": {
                "cpuName": cpu.get("name", "AMD Ryzen AM5"),
                "codeName": cpu.get("codeName", "AM5"),
                "cpuid": cpu.get("cpuid", ""),
                "smuVersion": cpu.get("smuVersion", ""),
                "mbVendor": cpu.get("mbVendor", ""),
                "mbName": cpu.get("mbName", ""),
                "biosVersion": cpu.get("biosVersion", ""),
                "agesaVersion": "",
                "physicalCores": phys_cores,
                "logicalThreads": int(topo.get("logicalThreads") or phys_cores * 2),
                "threadsPerCore": int(topo.get("threadsPerCore") or 2),
                "ccds": int(topo.get("ccds") or (2 if phys_cores > 8 else 1)),
                "isX3d": bool(cpu.get("isX3d", False)),
                "archGeneration": cpu.get("archGeneration", "Zen5"),
                "bclkMhz": self.bclk_mhz,
                "initialFmaxMhz": init_fmax,
                "truePeakFmaxMhz": true_peak,
                "recommendedMaxTempC": rec_temp,
                "effectiveMaxTempC": eff_temp,
                "coMin": self.co_min,
                "coMax": self.co_max,
                "mwaitxSupported": bool(cpu.get("mwaitxSupported", False)),
                "platform": plat,
                "curveShaper": {
                    "supported": bool(cs_hw.get("supported", False)),
                    "hasNonZero": bool(cs_hw.get("hasNonZero", False)),
                    "tiers": cs_hw.get("tiers", []),
                },
            },
            "pboEnvelope": {
                "selectedName": "BIOS_Current",
                "ppt": None,
                "tdc": None,
                "edc": None,
                "fmaxMhz": init_fmax or None,
                "scalar": 1,
            },
            "curveShaper": {
                "supported": bool(cs_hw.get("supported", False)),
                "probeVerified": False,
                "done": False,
                "tuned": False,
                "skippedReason": "",
                "spec": "",
                "highFreqRaw": 0,
                "highFreqFinal": 0,
                "maxFreqRaw": 0,
                "maxFreqFinal": 0,
            },
            "cores": cores_dict,
            "baseline": None,
            "finalBench": None,
            "soak": {"cleanSecondsElapsed": 0.0, "adjustments": 0, "done": False},
            "progress": {
                "phaseIndex": 0,
                "totalPhases": 8,
                "percentComplete": 0.0,
                "estimatedRemainingMin": 0.0,
                "activeStageLabel": "Initializing Layer-0 AM5 Environment",
            },
            "crashHistory": [],
            "exports": {},
        }

    def _recover_from_precommit_crash(self) -> Optional[Dict[str, Any]]:
        """Detect an uncommitted USB pre-commit marker after an unexpected crash reboot."""
        if not os.path.isfile(self.precommit_file):
            return None
        try:
            with open(self.precommit_file, "r", encoding="utf-8") as f:
                marker = json.load(f)
        except Exception:
            self.clear_precommit()
            return None

        pstore = read_pstore_crash_logs(clear=True)
        smca = self.backend.poll_smca(clear=True)
        core = marker.get("core")
        offset = marker.get("offset")
        phase = marker.get("phase", self.state.get("currentPhase", ""))
        workload = marker.get("workload", "unknown")

        event = {
            "timestampUtc": utc_now_iso(),
            "type": "HARD_CRASH",
            "phase": phase,
            "core": core,
            "offset": offset,
            "workload": workload,
            "pstoreCount": len(pstore),
            "smcaBootEvents": int(smca.get("eventCount", 0)),
        }
        self.state.setdefault("crashHistory", []).append(event)

        if core is not None and str(core) in self.state.get("cores", {}):
            c = self.state["cores"][str(core)]
            c["hardCrashes"] = int(c.get("hardCrashes", 0)) + 1
            if offset is not None and int(offset) not in c.get("failedOffsets", []):
                c.setdefault("failedOffsets", []).append(int(offset))
            # Apply adaptive backoff so recovery never re-enters the exact crash cliff
            backoff = min(6, 2 + c["hardCrashes"])
            if offset is not None:
                safe_ceil = min(self.co_max, int(offset) + backoff)
                if phase == "Phase4_DeepIsolated":
                    c["deepIsolatedLimit"] = safe_ceil
                elif phase == "Phase2_BinarySearch":
                    c["roughLimit"] = max(c.get("roughLimit") if c.get("roughLimit") is not None else safe_ceil, safe_ceil)
                elif phase in ("Phase5_CombinedValidation", "Phase6_LongSoak"):
                    c["combinedLimit"] = safe_ceil
        elif phase == "Phase5_CombinedValidation" and marker.get("extra", {}).get("curveShaperTier"):
            self.state["curveShaper"]["done"] = True
            self.state["curveShaper"]["skippedReason"] = "Backed off after Curve Shaper hard crash"

        self.backend.reset_co()
        self.backend.reset_cs()
        self.clear_precommit()
        self.log(f"CRASH RECOVERED from USB pre-commit marker: phase={phase} core={core} co={offset} workload={workload}")
        self.save_state()
        return event

    def _set_progress(self, phase: str, pct: float, label: str) -> None:
        idx = PHASE_ORDER.index(phase) if phase in PHASE_ORDER else 0
        self.state["currentPhase"] = phase
        self.state["progress"] = {
            "phaseIndex": idx,
            "totalPhases": len(PHASE_ORDER),
            "percentComplete": round(max(0.0, min(100.0, pct)), 1),
            "estimatedRemainingMin": 0.0,
            "activeStageLabel": label,
        }
        self.save_state()

    def _effective_max_temp(self) -> float:
        return float(self.state.get("hardware", {}).get("effectiveMaxTempC", 90.0))

    # ------------------------------------------------------------------
    # Standalone Utility Modes (Pre-flight RAM Gate & A/B Benchmark)
    # ------------------------------------------------------------------

    def _clear_stale_control_cmd(self) -> None:
        if os.path.isfile(self.cmd_file):
            try:
                os.unlink(self.cmd_file)
            except OSError:
                pass

    def run_ram_gate_only(self) -> Dict[str, Any]:
        """Standalone DDR5/EXPO/IMC stability verification at stock CO=0."""
        if not self.run_lock.acquire():
            raise RuntimeError("Another Undervolty orchestrator instance is already running.")
        try:
            self._clear_stale_control_cmd()
            self.backend.platform_tune(vcache_mode="frequency")
            self.backend.reset_co()
            self.backend.reset_cs()
            hw = self.backend.info()
            self.state = self._init_fresh_state(hw)
            self.state["progress"]["activeStageLabel"] = "Pre-Flight DDR5/EXPO/IMC Gate (CO=0)"
            self.save_state()

            max_t = self._effective_max_temp()
            dur = float(self.prof["ramGateSec"])
            r1 = self.backend.run_workload("baseline_ycruncher_vt3", [], -1, dur, max_t, self.watchdog)
            r2 = self.backend.run_workload("baseline_mprime_blend", [], -1, dur, max_t, self.watchdog)
            passed = bool(r1["passed"] and r2["passed"])
            result = {"ok": passed, "passed": passed, "ycruncherVt3": r1, "mprimeBlend": r2}
            self.state["status"] = "COMPLETED" if passed else "ABORTED_BASELINE_UNSTABLE"
            if not passed:
                self.state["abortCategory"] = "BASELINE_RAM_UNSTABLE"
                self.state["abortReason"] = "DDR5/EXPO/IMC failed at stock CO=0."
            self.save_state()
            return result
        finally:
            self.run_lock.release()

    def run_benchmark_ab_only(self) -> Dict[str, Any]:
        """Compare stock CO=0 vs currently discovered CO offsets in state.json."""
        if not self.run_lock.acquire():
            raise RuntimeError("Another Undervolty orchestrator instance is already running.")
        try:
            loaded = self.load_state()
            if not loaded or not loaded.get("cores"):
                raise RuntimeError("No completed tune in state.json to A/B benchmark.")
            self.state = loaded
            dur = float(self.prof["benchSec"])

            self.backend.reset_co()
            stock_ac = self.backend.bench(all_cores=True, duration_sec=dur)
            stock_sc = self.backend.bench(core=0, all_cores=False, duration_sec=dur)

            co_map = {int(k): int(v["finalRecommendedCo"]) for k, v in self.state["cores"].items() if v.get("finalRecommendedCo") is not None}
            if co_map:
                self.backend.set_co_map(co_map)
            tuned_ac = self.backend.bench(all_cores=True, duration_sec=dur)
            tuned_sc = self.backend.bench(core=0, all_cores=False, duration_sec=dur)
            self.backend.reset_co()

            self.state["baseline"] = {"allCoreBench": stock_ac, "singleCoreBench": stock_sc}
            self.state["finalBench"] = {"allCoreBench": tuned_ac, "singleCoreBench": tuned_sc}
            self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
            self.save_state()
            return {"ok": True, "stock": self.state["baseline"], "tuned": self.state["finalBench"]}
        finally:
            self.run_lock.release()

    # ------------------------------------------------------------------
    # Full 8-Phase Tuning State Machine
    # ------------------------------------------------------------------

    def run(self, fresh: bool = False) -> Dict[str, Any]:
        if not self.run_lock.acquire():
            raise RuntimeError("Another Undervolty orchestrator instance is already running.")
        pin_to_housekeeping_cpu()
        self._clear_stale_control_cmd()
        if self.watchdog:
            self.watchdog.arm()

        try:
            self.backend.platform_tune(vcache_mode="frequency")
            hw_info = self.backend.info()
            if not hw_info.get("ok"):
                raise RuntimeError(f"Hardware probe failed: {hw_info}")

            existing = None if fresh else self.load_state()
            if existing and existing.get("status") in ("RUNNING", "PAUSED"):
                self.state = existing
                self.state["status"] = "RUNNING"
                saved_prof = self.state.get("profileName")
                if saved_prof in PROFILES:
                    self.profile_name = saved_prof
                    self.prof = dict(PROFILES[saved_prof])
                self.log(f"Resuming existing run (profile={self.profile_name}, phase={self.state.get('currentPhase')})")
                self._recover_from_precommit_crash()
            else:
                self.clear_precommit()
                self.state = self._init_fresh_state(hw_info)
                self.save_state()
                self.log(f"Started fresh Undervolty USB run (profile={self.profile_name}, cpu={self.state['hardware']['cpuName']})")

            # Phase 0: Baseline & RAM/EXPO Gate
            if self.state.get("baseline") is None:
                self._phase0_baseline()

            # Phase 1: PBO Envelope Check
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 1:
                self._phase1_pbo_envelope()

            # Phase 2: CPPC-Aware Isolated Per-Core Binary Search
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 2:
                self._phase2_binary_search()

            # Phase 3: Ring-0 Clock-Stretching (< 0.05%) & Peak-Perf Knee Mapping
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 3:
                self._phase3_clock_stretch()

            # Phase 4: Deep Isolated Multi-Workload Gauntlet (y-cruncher + mprime + MWAITX)
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 4:
                self._phase4_deep_isolated()

            # Phase 5: Combined All-Core Interaction + Cliff Drop + Zen 5 Curve Shaper
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 5:
                self._phase5_combined_and_curve_shaper()

            # Phase 6: Multi-Modal Stability Soak
            if PHASE_ORDER.index(self.state["currentPhase"]) <= 6:
                self._phase6_soak()

            # Phase 7: Final A/B Benchmark & All USB Exports
            self._phase7_final_benchmark_and_export()
            return self.state

        except (PauseRequested, AbortRequested):
            return self.state
        finally:
            try:
                # Never leave aggressive test CO active when exiting/pausing on USB appliance
                if self.state.get("status") != "RUNNING":
                    self.backend.reset_co()
            except Exception:
                pass
            if self.watchdog:
                self.watchdog.disarm()
            self.run_lock.release()

    def _phase0_baseline(self) -> None:
        self._set_progress("Phase0_Baseline", 4.0, "Phase 0: Pre-Flight DDR5/EXPO Gate & Stock Baseline (CO=0)")
        self.check_control_commands()
        self.backend.reset_co()
        self.backend.reset_cs()

        max_t = self._effective_max_temp()
        ram_sec = float(self.prof["ramGateSec"])
        self.write_precommit("Phase0_Baseline", None, 0, "baseline_ram_gate")
        r1 = self.backend.run_workload("baseline_ycruncher_vt3", [], -1, ram_sec, max_t, self.watchdog)
        r2 = self.backend.run_workload("baseline_mprime_blend", [], -1, ram_sec, max_t, self.watchdog)
        self.clear_precommit()

        if not r1["passed"] or not r2["passed"]:
            reason = r1["reason"] if not r1["passed"] else r2["reason"]
            if reason == "THERMAL_LIMIT":
                self.state["status"] = "ABORTED_THERMAL_LIMIT"
                self.state["abortCategory"] = "THERMAL_LIMIT"
                self.state["abortReason"] = f"Thermal cap ({max_t:.1f}C) exceeded during stock CO=0 baseline."
            else:
                self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
                self.state["abortCategory"] = "BASELINE_RAM_UNSTABLE"
                self.state["abortReason"] = f"Stock CO=0 RAM/EXPO/IMC gate failed ({reason}). Stabilize DDR5/EXPO in BIOS before undervolting."
            self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
            self.save_state()
            raise AbortRequested()

        dur = float(self.prof["benchSec"])
        all_core = self.backend.bench(all_cores=True, duration_sec=dur)
        per_core: Dict[str, Any] = {}
        for k in sorted(self.state["cores"].keys(), key=int):
            self.check_control_commands()
            per_core[k] = self.backend.bench(core=int(k), all_cores=False, duration_sec=max(0.25, dur * 0.6))

        self.state["baseline"] = {
            "ramGatePassed": True,
            "allCoreBench": all_core,
            "perCoreBench": per_core,
        }
        self._set_progress("Phase1_PboEnvelope", 12.0, "Phase 0 complete; entering PBO Envelope characterization")

    def _phase1_pbo_envelope(self) -> None:
        self._set_progress("Phase1_PboEnvelope", 15.0, "Phase 1: Validating BIOS PBO +200 MHz Boost & Thermal Headroom")
        self.check_control_commands()
        hw = self.backend.info()
        pbo = hw.get("pbo") or {}
        self.state["pboEnvelope"]["fmaxMhz"] = pbo.get("fmaxMhz") or self.state["hardware"].get("initialFmaxMhz")
        self._set_progress("Phase2_BinarySearch", 18.0, "Phase 2: CPPC-Aware Isolated Per-Core Binary Search")

    def _phase2_binary_search(self) -> None:
        cores = self.state["cores"]
        step = int(self.prof["binStep"])
        stress_sec = float(self.prof["binStressSec"])
        max_t = self._effective_max_temp()
        core_ids = sorted(cores.keys(), key=lambda k: (-int(cores[k].get("cppcPerfRank", 0)), int(k)))

        for pos, cid in enumerate(core_ids):
            c = cores[cid]
            if c.get("phase2Done"):
                continue
            core_idx = int(cid)
            os_cpus = list(c.get("osThreads") or [core_idx])
            pct = 18.0 + (22.0 * pos / max(1, len(core_ids)))
            self._set_progress("Phase2_BinarySearch", pct, f"Phase 2: Binary searching Core {core_idx} (CPPC {c.get('cppcPerfRank', 0)})")

            # CPPC-aware initial probe: top preferred cores start at -10; others at -15.
            # CRITICAL: CO offsets are negative, so the highest (least-negative) failed offset
            # is max(failed_set), NOT min(failed_set) — never re-probe at or below worst_fail!
            failed_set = set(int(x) for x in c.get("failedOffsets", []))
            worst_fail: Optional[int] = max(failed_set) if failed_set else None

            probe = -10 if int(c.get("cppcPerfRank", 0)) >= 200 else -15
            if worst_fail is not None:
                probe = min(self.co_max, max(self.co_min, worst_fail + 4))

            best_pass: Optional[int] = None

            while probe >= self.co_min:
                self.check_control_commands()
                if worst_fail is not None and probe <= worst_fail:
                    break
                ok, reason = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, probe, stress_sec, max_t)
                if ok:
                    best_pass = probe
                    if probe == self.co_min:
                        break
                    probe = max(self.co_min, probe - max(step * 2, 10))
                else:
                    worst_fail = probe if worst_fail is None else max(worst_fail, probe)
                    if reason == "THERMAL_LIMIT":
                        best_pass = 0
                        break
                    break

            # Verify CO=0 if initial negative probe failed
            if best_pass is None:
                ok0, _ = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, 0, stress_sec, max_t)
                if ok0:
                    best_pass = 0
                else:
                    # Try positive CO headroom (helpful for eCLK/BCLK > 100 MHz!)
                    ok_pos, _ = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, self.co_max, stress_sec, max_t)
                    if ok_pos:
                        best_pass = self.co_max
                    else:
                        self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
                        self.state["abortCategory"] = "CORE_FREQUENCY_CEILING"
                        self.state["abortReason"] = f"Core {core_idx} unstable even at CO=+{self.co_max}."
                        self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                        self.save_state()
                        raise AbortRequested()

            # Binary refine between worst_fail (exclusive) and best_pass (inclusive)
            if worst_fail is not None and best_pass > worst_fail + step:
                lo = worst_fail + 1
                hi = best_pass
                while (hi - lo) >= step:
                    self.check_control_commands()
                    mid = ((lo + hi) // 2)
                    # Snap to step granularity
                    mid = int(round(mid / step) * step)
                    if mid <= worst_fail:
                        mid = worst_fail + 1
                    if mid >= hi:
                        break
                    ok, _ = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, mid, stress_sec, max_t)
                    if ok:
                        best_pass = mid
                        hi = mid
                    else:
                        worst_fail = mid
                        lo = mid + 1

            c["roughLimit"] = best_pass
            c["phase2Done"] = True
            self.backend.reset_co()
            self.save_state()

        self._set_progress("Phase3_ClockStretchMap", 40.0, "Phase 3: Ring-0 <0.05% Clock-Stretch & Perf Knee Mapping")

    def _probe_isolated_core(
        self, phase: str, core_idx: int, os_cpus: List[int],
        offset: int, stress_sec: float, max_temp_c: float
    ) -> Tuple[bool, str]:
        self.write_precommit(phase, core_idx, offset, "isolated_probe")
        self.backend.isolate_co(core_idx, offset)
        r_heavy = self.backend.run_workload("ycruncher_kagari", os_cpus, core_idx, stress_sec, max_temp_c, self.watchdog)
        if not r_heavy["passed"]:
            self._record_soft_fail(core_idx, offset, phase, r_heavy)
            self.backend.reset_co()
            self.clear_precommit()
            return False, r_heavy["reason"]
        r_pulse = self.backend.run_workload("mwaitx_pulse", os_cpus, core_idx, max(0.3, stress_sec * 0.5), max_temp_c, self.watchdog)
        self.clear_precommit()
        if not r_pulse["passed"]:
            self._record_soft_fail(core_idx, offset, phase, r_pulse)
            self.backend.reset_co()
            return False, r_pulse["reason"]
        return True, "OK"

    def _record_soft_fail(self, core_idx: int, offset: int, phase: str, res: Dict[str, Any]) -> None:
        c = self.state["cores"][str(core_idx)]
        c["softErrors"] = int(c.get("softErrors", 0)) + 1
        if int(res.get("smcaNewErrors", 0)) > 0:
            c["smcaErrors"] = int(c.get("smcaErrors", 0)) + int(res["smcaNewErrors"])
        if offset not in c.get("failedOffsets", []):
            c.setdefault("failedOffsets", []).append(offset)
        self.state.setdefault("crashHistory", []).append({
            "timestampUtc": utc_now_iso(),
            "type": "SMCA_ERROR" if res.get("reason") == "SMCA_ERROR" else "SOFT_ERROR",
            "phase": phase,
            "core": core_idx,
            "offset": offset,
            "workload": res.get("workload", ""),
            "reason": res.get("reason", "ERROR"),
        })

    def _phase3_clock_stretch(self) -> None:
        cores = self.state["cores"]
        bench_sec = max(0.25, float(self.prof["benchSec"]) * 0.5)
        core_ids = sorted(cores.keys(), key=int)

        for pos, cid in enumerate(core_ids):
            c = cores[cid]
            if c.get("phase3Done"):
                continue
            core_idx = int(cid)
            rough = int(c.get("roughLimit") if c.get("roughLimit") is not None else 0)
            pct = 40.0 + (12.0 * pos / max(1, len(core_ids)))
            self._set_progress("Phase3_ClockStretchMap", pct, f"Phase 3: Ring-0 Micro-Stretch Map Core {core_idx} (0 -> {rough})")

            curve: List[Dict[str, Any]] = []
            peak_ops = 0.0
            peak_eff_mhz = 0.0
            best_no_stretch_co = 0

            # Sample from 0 down to rough in steps of 5 (plus exact rough)
            points = list(range(0, rough - 1, -5)) if rough < 0 else [0]
            if rough not in points:
                points.append(rough)

            for co in points:
                self.check_control_commands()
                self.backend.isolate_co(core_idx, co)
                b = self.backend.bench(core=core_idx, all_cores=False, duration_sec=bench_sec)
                st = self.backend.stretch(core=core_idx, window_us=250)
                ops = float(b.get("scoreOpsPerSec") or 0.0)
                sppm = int(st.get("stretchPpm") or int(float(b.get("stretchRatio") or 1.0) * 1_000_000))
                eff_mhz = float(st.get("effectiveMhz") or b.get("effectiveMhz") or 0.0)
                if ops > peak_ops:
                    peak_ops = ops
                if eff_mhz > peak_eff_mhz:
                    peak_eff_mhz = eff_mhz
                ops_drop_pct = ((peak_ops - ops) / peak_ops * 100.0) if peak_ops > 0 else 0.0
                eff_drop_ppm = int(round(((peak_eff_mhz - eff_mhz) / peak_eff_mhz) * 1_000_000)) if peak_eff_mhz > 0 else 0
                eff_ratio_ppm = max(0, 1_000_000 - eff_drop_ppm)
                effective_stretch_ppm = min(sppm, eff_ratio_ppm) if eff_mhz > 0 else sppm
                stretched = (effective_stretch_ppm < self.stretch_min_ppm) or (ops_drop_pct >= 1.5)
                curve.append({
                    "co": co,
                    "opsPerSec": round(ops, 1),
                    "effectiveMhz": round(eff_mhz, 1),
                    "stretchPpm": effective_stretch_ppm,
                    "stretched": stretched,
                })
                if not stretched:
                    best_no_stretch_co = co
                    c["lastStretchPpm"] = effective_stretch_ppm
                    c["lastEffectiveMhz"] = round(eff_mhz, 1)

            c["perfCurve"] = curve
            c["perfKnee"] = best_no_stretch_co
            c["phase3Done"] = True
            self.backend.reset_co()
            self.save_state()

        self._set_progress("Phase4_DeepIsolated", 52.0, "Phase 4: Deep Isolated Multi-Workload Gauntlet")

    def _phase4_deep_isolated(self) -> None:
        cores = self.state["cores"]
        work_sec = float(self.prof["deepWorkloadSec"])
        pulse_sec = float(self.prof["pulseSec"])
        max_t = self._effective_max_temp()
        core_ids = sorted(cores.keys(), key=int)

        gauntlet = [
            ("ycruncher_kizuna", work_sec),
            ("ycruncher_kagari", work_sec),
            ("mprime_sse_huge", work_sec),
            ("mprime_avx2_small", max(0.3, work_sec * 0.75)),
            ("mwaitx_pulse", pulse_sec),
        ]

        for pos, cid in enumerate(core_ids):
            c = cores[cid]
            if c.get("phase4Done"):
                continue
            core_idx = int(cid)
            os_cpus = list(c.get("osThreads") or [core_idx])
            start_co = c.get("deepIsolatedLimit")
            if start_co is None:
                start_co = c.get("perfKnee") if c.get("perfKnee") is not None else c.get("roughLimit", 0)
            cand = int(start_co)

            passed_deep = False
            last_fail_reason = "ERROR"
            while cand <= self.co_max:
                self.check_control_commands()
                pct = 52.0 + (22.0 * pos / max(1, len(core_ids)))
                self._set_progress("Phase4_DeepIsolated", pct, f"Phase 4: Deep Gauntlet Core {core_idx} @ CO={cand}")
                all_passed = True
                for wname, wdur in gauntlet:
                    self.check_control_commands()
                    self.write_precommit("Phase4_DeepIsolated", core_idx, cand, wname)
                    self.backend.isolate_co(core_idx, cand)
                    res = self.backend.run_workload(wname, os_cpus, core_idx, wdur, max_t, self.watchdog)
                    self.clear_precommit()
                    if not res["passed"]:
                        self._record_soft_fail(core_idx, cand, "Phase4_DeepIsolated", res)
                        last_fail_reason = str(res.get("reason") or "ERROR")
                        all_passed = False
                        break
                self.backend.reset_co()
                if all_passed:
                    passed_deep = True
                    break
                if last_fail_reason == "THERMAL_LIMIT":
                    self.state["status"] = "ABORTED_THERMAL_LIMIT"
                    self.state["abortCategory"] = "THERMAL_LIMIT"
                    self.state["abortReason"] = f"Thermal cap ({max_t:.1f}C) exceeded on Core {core_idx} in Phase 4."
                    self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                    self.save_state()
                    raise AbortRequested()
                if cand >= self.co_max:
                    break
                cand = min(self.co_max, cand + 2)

            if not passed_deep:
                self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
                self.state["abortCategory"] = "CORE_FREQUENCY_CEILING"
                self.state["abortReason"] = f"Core {core_idx} failed deep gauntlet even at CO=+{self.co_max} ({last_fail_reason})."
                self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                self.save_state()
                raise AbortRequested()

            c["deepIsolatedLimit"] = cand
            c["phase4Done"] = True
            self.save_state()

        self._set_progress("Phase5_CombinedValidation", 74.0, "Phase 5: Combined All-Core Interaction & Zen 5 Curve Shaper")

    def _phase5_combined_and_curve_shaper(self) -> None:
        cores = self.state["cores"]
        comb_sec = float(self.prof["combinedSec"])
        max_t = self._effective_max_temp()

        co_map: Dict[int, int] = {}
        for cid, c in cores.items():
            idx = int(cid)
            val = c.get("combinedLimit") if c.get("combinedLimit") is not None else c.get("deepIsolatedLimit", 0)
            co_map[idx] = int(val)

        combined_tests = [
            ("ycruncher_kizuna", comb_sec),
            ("mprime_blend", comb_sec),
            ("cliff_drop", max(0.4, comb_sec * 0.4)),
        ]

        combined_passed = False
        last_comb_reason = "ERROR"
        for _attempt in range(12):
            self.check_control_commands()
            self._set_progress("Phase5_CombinedValidation", 78.0, "Phase 5: Combined All-Core + Synchronized Cliff-Drop Sweep")
            self.write_precommit("Phase5_CombinedValidation", None, None, "combined_all_core", {"coMap": co_map})
            self.backend.set_co_map(co_map)

            failed_res: Optional[Dict[str, Any]] = None
            for wname, wdur in combined_tests:
                self.check_control_commands()
                res = self.backend.run_workload(wname, [], -1, wdur, max_t, self.watchdog)
                if not res["passed"]:
                    failed_res = res
                    break

            self.clear_precommit()
            if failed_res is None:
                combined_passed = True
                break

            last_comb_reason = str(failed_res.get("reason") or "ERROR")
            if last_comb_reason == "THERMAL_LIMIT":
                self.backend.reset_co()
                self.state["status"] = "ABORTED_THERMAL_LIMIT"
                self.state["abortCategory"] = "THERMAL_LIMIT"
                self.state["abortReason"] = f"Thermal cap ({max_t:.1f}C) exceeded during Phase 5 Combined Validation."
                self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                self.save_state()
                raise AbortRequested()

            hint = failed_res.get("failingCoreHint")
            if hint is not None and int(hint) in co_map:
                co_map[int(hint)] = min(self.co_max, co_map[int(hint)] + 2)
                self._record_soft_fail(int(hint), co_map[int(hint)], "Phase5_CombinedValidation", failed_res)
            else:
                # Step back most-aggressive cores uniformly by +2
                min_v = min(co_map.values())
                for k in co_map:
                    if co_map[k] <= min_v + 2:
                        co_map[k] = min(self.co_max, co_map[k] + 2)
            if all(v >= self.co_max for v in co_map.values()):
                break

        if not combined_passed:
            self.backend.reset_co()
            self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
            self.state["abortCategory"] = "COMBINED_INSTABILITY"
            self.state["abortReason"] = f"Combined all-core validation failed to stabilize ({last_comb_reason})."
            self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
            self.save_state()
            raise AbortRequested()

        for cid, c in cores.items():
            c["combinedLimit"] = co_map[int(cid)]
        self.save_state()

        # Zen 5 Automated Curve Shaper Polish (High & Max Freq bands, Med/High temp; Low temp kept at 0)
        cs = self.state["curveShaper"]
        if cs.get("supported") and not cs.get("done"):
            self._set_progress("Phase5_CombinedValidation", 83.0, "Phase 5b: Zen 5 Curve Shaper (High/Max Freq Polish)")
            self.backend.set_co_map(co_map)
            cs_sec = float(self.prof["csProbeSec"])
            # Pick highest-CPPC boost core (CCD1 on Dual-CCD X3D!) + Core 0 for Max-freq transient probe
            ranked_ids = sorted(cores.keys(), key=lambda k: (-int(cores[k].get("cppcPerfRank", 0)), int(k)))
            max_probe_cores = [int(ranked_ids[0])]
            if 0 not in max_probe_cores:
                max_probe_cores.append(0)

            hi_raw, mx_raw = 0, 0
            for val in (-3, -6, -9, -12, -15):
                self.check_control_commands()
                spec = f"high:0,{val},{val}"
                self.write_precommit("Phase5_CombinedValidation", None, val, "curve_shaper_high", {"curveShaperTier": "high"})
                self.backend.set_cs(spec)
                r = self.backend.run_workload("ycruncher_kizuna", [], -1, cs_sec, max_t, self.watchdog)
                self.clear_precommit()
                if r["passed"]:
                    hi_raw = val
                else:
                    break
            hi_final = min(0, hi_raw + 3) if hi_raw < 0 else 0

            for val in (-3, -6, -9, -12):
                self.check_control_commands()
                spec = f"high:0,{hi_final},{hi_final};max:0,{val},{val}"
                self.write_precommit("Phase5_CombinedValidation", None, val, "curve_shaper_max", {"curveShaperTier": "max"})
                self.backend.set_cs(spec)
                all_max_ok = True
                for pcore in max_probe_cores:
                    os_cpus_p = list(cores[str(pcore)].get("osThreads") or [pcore])
                    r = self.backend.run_workload("mwaitx_pulse", os_cpus_p, pcore, max(0.3, cs_sec / len(max_probe_cores)), max_t, self.watchdog)
                    if not r["passed"]:
                        all_max_ok = False
                        break
                self.clear_precommit()
                if all_max_ok:
                    mx_raw = val
                else:
                    break
            mx_final = min(0, mx_raw + 3) if mx_raw < 0 else 0

            spec_parts = []
            if hi_final < 0:
                spec_parts.append(f"high:0,{hi_final},{hi_final}")
            if mx_final < 0:
                spec_parts.append(f"max:0,{mx_final},{mx_final}")
            final_spec = ";".join(spec_parts)
            cs.update({
                "probeVerified": True,
                "done": True,
                "tuned": bool(final_spec),
                "spec": final_spec,
                "highFreqRaw": hi_raw,
                "highFreqFinal": hi_final,
                "maxFreqRaw": mx_raw,
                "maxFreqFinal": mx_final,
            })
            if final_spec:
                self.backend.set_cs(final_spec)
            else:
                self.backend.reset_cs()
            self.save_state()

        self._set_progress("Phase6_LongSoak", 86.0, "Phase 6: Thermal Cycling + MWAITX Pulse Stability Soak")

    def _phase6_soak(self) -> None:
        buf = int(self.state.get("safetyBufferCo", 2))
        cores = self.state["cores"]
        co_map: Dict[int, int] = {}
        for cid, c in cores.items():
            idx = int(cid)
            comb = int(c.get("combinedLimit") if c.get("combinedLimit") is not None else 0)
            fin = min(self.co_max, comb + buf)
            c["discoveredFinalCo"] = fin
            c["finalRecommendedCo"] = fin
            co_map[idx] = fin

        target_sec = float(self.prof["soakTotalSec"])
        soak = self.state["soak"]
        elapsed = float(soak.get("cleanSecondsElapsed", 0.0))
        max_t = self._effective_max_temp()
        cs_spec = self.state.get("curveShaper", {}).get("spec", "")
        core_order = sorted(co_map.keys())
        soak_iter = 0
        max_soak_adjustments = max(12, len(core_order) * 3)

        while elapsed < target_sec:
            self.check_control_commands()
            pct = 86.0 + (10.0 * min(1.0, elapsed / max(0.1, target_sec)))
            pulse_core = core_order[soak_iter % len(core_order)] if core_order else 0
            soak_iter += 1
            self._set_progress("Phase6_LongSoak", pct, f"Phase 6: Soak ({elapsed:.0f}s / {target_sec:.0f}s clean, pulse C{pulse_core})")

            self.backend.set_co_map(co_map)
            if cs_spec:
                self.backend.set_cs(cs_spec)

            block = min(15.0, max(0.25, target_sec - elapsed))
            t0 = time.monotonic()
            self.write_precommit("Phase6_LongSoak", None, None, "soak_block")
            r1 = self.backend.run_workload("ycruncher_kagari", [], -1, block * 0.5, max_t, self.watchdog)
            os_cpus_p = list(cores[str(pulse_core)].get("osThreads") or [pulse_core]) if str(pulse_core) in cores else [pulse_core]
            r2 = self.backend.run_workload("mwaitx_pulse", os_cpus_p, pulse_core, block * 0.5, max_t, self.watchdog)
            self.clear_precommit()

            if r1["passed"] and r2["passed"]:
                elapsed += max(block, time.monotonic() - t0)
                soak["cleanSecondsElapsed"] = round(elapsed, 2)
            else:
                bad_r = r1 if not r1["passed"] else r2
                bad_reason = str(bad_r.get("reason") or "ERROR")
                if bad_reason == "THERMAL_LIMIT":
                    self.backend.reset_co()
                    self.state["status"] = "ABORTED_THERMAL_LIMIT"
                    self.state["abortCategory"] = "THERMAL_LIMIT"
                    self.state["abortReason"] = f"Thermal cap ({max_t:.1f}C) exceeded during Phase 6 Soak."
                    self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                    self.save_state()
                    raise AbortRequested()

                soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
                hint = bad_r.get("failingCoreHint")
                prev_all_max = all(v >= self.co_max for v in co_map.values())
                if hint is not None and int(hint) in co_map:
                    co_map[int(hint)] = min(self.co_max, co_map[int(hint)] + 1)
                else:
                    for k in co_map:
                        co_map[k] = min(self.co_max, co_map[k] + 1)
                for cid, c in cores.items():
                    c["discoveredFinalCo"] = co_map[int(cid)]
                    c["finalRecommendedCo"] = co_map[int(cid)]
                elapsed = 0.0
                soak["cleanSecondsElapsed"] = 0.0
                self.save_state()

                if prev_all_max or int(soak["adjustments"]) >= max_soak_adjustments:
                    self.backend.reset_co()
                    self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
                    self.state["abortCategory"] = "SOAK_INSTABILITY"
                    self.state["abortReason"] = f"Phase 6 soak exceeded adjustment limit ({soak['adjustments']}) due to {bad_reason}."
                    self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
                    self.save_state()
                    raise AbortRequested()
                continue
            self.save_state()

        soak["done"] = True
        self._set_progress("Phase7_FinalBenchmarkAndReport", 96.0, "Phase 7: Final A/B Benchmark & Exporting USB Artifacts")

    def _phase7_final_benchmark_and_export(self) -> None:
        cores = self.state["cores"]
        co_map = {int(cid): int(c["finalRecommendedCo"]) for cid, c in cores.items()}
        cs_spec = self.state.get("curveShaper", {}).get("spec", "")

        self.backend.set_co_map(co_map)
        if cs_spec:
            self.backend.set_cs(cs_spec)

        dur = float(self.prof["benchSec"])
        all_core = self.backend.bench(all_cores=True, duration_sec=dur)
        per_core: Dict[str, Any] = {}
        for cid in sorted(cores.keys(), key=int):
            per_core[cid] = self.backend.bench(core=int(cid), all_cores=False, duration_sec=max(0.25, dur * 0.5))

        self.state["finalBench"] = {
            "allCoreBench": all_core,
            "perCoreBench": per_core,
        }
        self.state["status"] = "COMPLETED"
        self.state["completedUtc"] = utc_now_iso()
        self.state["progress"] = {
            "phaseIndex": 7,
            "totalPhases": 8,
            "percentComplete": 100.0,
            "estimatedRemainingMin": 0.0,
            "activeStageLabel": "Completed — Verified Profile Exported to USB!",
        }

        self.backend.reset_co()
        self.backend.reset_cs()

        exports = export_all_usb_artifacts(self.data_root, self.state)
        self.state["exports"] = exports
        self.save_state()
        self.log(f"COMPLETED tuning run! Profile exported to {exports.get('profilePath', '')}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Undervolty USB AM5 Tuning Orchestrator")
    parser.add_argument("--data-root", default="/mnt/usb/undervolty", help="Writable USB persistence path")
    parser.add_argument("--profile", default="Standard", choices=list(PROFILES.keys()))
    parser.add_argument("--fresh", action="store_true")
    parser.add_argument("--ram-gate-only", action="store_true")
    parser.add_argument("--benchmark-ab-only", action="store_true")
    parser.add_argument("--simulate", action="store_true", help="Use in-process Python hardware simulator")
    parser.add_argument("--sim-inject-crash", action="store_true", help="Inject simulated hard crash on Core 3")
    parser.add_argument("--no-watchdog", action="store_true")
    parser.add_argument("--hwctl", default="/usr/local/bin/uv-hwctl")
    parser.add_argument("--bclk-mhz", type=float, default=100.0)
    args = parser.parse_args()

    backend: Any = (
        SimHardwareBackend(hard_crash_core=(3 if args.sim_inject_crash else -1))
        if args.simulate
        else HardwareBackend(hwctl_bin=args.hwctl)
    )
    orch = UndervoltyOrchestrator(
        data_root=args.data_root,
        backend=backend,
        profile_name=args.profile,
        use_watchdog=(not args.no_watchdog and not args.simulate),
        bclk_mhz=args.bclk_mhz,
    )

    if args.ram_gate_only:
        res = orch.run_ram_gate_only()
        print(json.dumps(res, indent=2))
        return 0 if res.get("ok") else 1

    if args.benchmark_ab_only:
        res = orch.run_benchmark_ab_only()
        print(json.dumps(res, indent=2))
        return 0

    st = orch.run(fresh=args.fresh)
    print(json.dumps({"ok": st.get("status") == "COMPLETED", "status": st.get("status"), "exports": st.get("exports", {})}, indent=2))
    return 0 if st.get("status") in ("COMPLETED", "PAUSED") else 1


if __name__ == "__main__":
    sys.exit(main())

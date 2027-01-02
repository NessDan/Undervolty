#!/usr/bin/env python3
"""Undervolty USB — Automated 5-Phase Linux GPU Undervolt Finder & Stress Orchestrator.

Full parity with Windows Undervolty GpuDiscoveryEngine.cs (including commits af10724 & 9542def):
  Phase 0: Stock Baseline (Reset to 0/0, warm multi-engine 3D + CUDA/Tensor + RT + GDDR7 BW baseline)
  Phase 1: Core V/F Curve Sweep ("Shift + Cap" with +45 -> +30 -> +15 MHz decelerating steps & fault recovery)
  Phase 2: Idle <-> Boost Transient Cliff-Drop Gate (P8 <-> P0 pulses + clock stretch & XID detection)
  Phase 3: GDDR7 Memory Bandwidth-Knee Sweep (+250 MHz steps at uncapped stock Core with 3x spaced re-probes)
  Phase 4: Combined Soak, Safety Margin (-15 MHz Core / -250 MHz Mem), Context Refresh, Core-Only Math Backoff,
           Stock-vs-Tuned A/B Validation, .uvgpu.json (schemaVersion 1) Export, & GPU_REPORT.md

Zero-reboot Linux GPU fault recovery:
  - Out-of-process native C stress worker (uv-gpustress) isolated from parent PID so poisoned CUDA/Vulkan
    contexts are killed and respawned cleanly while preserving Phase 0 deterministic FNV-1a reference hashes.
  - NVML session refresh + bounded recovery polling after XID/hang events.
  - Atomic fsync'd USB pre-commit guard (state/gpu_precommit_guard.json) survives hard PCIe lockup reboots.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

from undervolty_gpu import (
    AmdGpuBackend,
    DEFAULT_GPUSTRESS_BIN,
    NvmlGpuBackend,
    SimulatedGpuBackend,
    compute_gpu_delta_summary,
    compute_gpu_preset_targets,
    enumerate_pci_gpus,
    export_uvgpu_profile,
    get_gpu_goal_display_name,
    get_kernel_uptime_sec,
    normalize_gpu_goal_preset,
    normalize_gpu_tune_profile,
)
from undervolty_platform import is_orchestrator_running, pin_to_housekeeping_cpu
from undervolty_transfer import (
    sanitize_no_paths,
    save_atomic_fsync,
    save_state_dual_fsync,
    utc_now_iso,
)


# ============================================================================
# GPU State, Pre-Commit Guard, Lock & Stop-Flag Persistence (Atomic USB fsync)
# ============================================================================

def get_gpu_state_path(data_root: str) -> str:
    return os.path.join(os.path.abspath(data_root), "state", "gpu_state.json")


def get_gpu_guard_path(data_root: str) -> str:
    return os.path.join(os.path.abspath(data_root), "state", "gpu_precommit_guard.json")


def get_gpu_stop_flag_path(data_root: str) -> str:
    return os.path.join(os.path.abspath(data_root), "state", "gpu_stop.flag")


def get_gpu_lock_path(data_root: str, tmp_dir: str = "/tmp") -> str:
    """Return a RAM-backed PID lockfile path in /tmp keyed by sha1(realpath(data_root))[:12]
    so no active flock/write FD ever sits on FAT32 /mnt/usb, falling back to state_dir if /tmp is unwritable."""
    abs_root = os.path.abspath(data_root)
    real_root = os.path.realpath(abs_root)
    if tmp_dir and os.path.isdir(tmp_dir) and os.access(tmp_dir, os.W_OK):
        digest = hashlib.sha1(real_root.encode("utf-8")).hexdigest()[:12]
        return os.path.join(tmp_dir, f"undervolty-gpu-orch-{digest}.lock")
    return os.path.join(abs_root, "state", "gpu_orchestrator.lock")


def get_gpu_live_path(data_root: str, tmp_dir: str = "/tmp") -> str:
    """Return a RAM-backed live GPU telemetry heartbeat path in /tmp keyed by sha1(realpath(data_root))[:12]
    so 1s telemetry updates NEVER touch FAT32 /mnt/usb."""
    abs_root = os.path.abspath(data_root)
    real_root = os.path.realpath(abs_root)
    if tmp_dir and os.path.isdir(tmp_dir) and os.access(tmp_dir, os.W_OK):
        digest = hashlib.sha1(real_root.encode("utf-8")).hexdigest()[:12]
        return os.path.join(tmp_dir, f"undervolty-gpu-live-{digest}.json")
    return os.path.join(abs_root, "state", "gpu_live.json")


def write_gpu_live_heartbeat(
    data_root: str,
    payload: Dict[str, Any],
    tmp_dir: str = "/tmp",
) -> str:
    """Atomically write live GPU telemetry snapshot to RAM /tmp (zero FAT32 writes, O_CLOEXEC)."""
    path = get_gpu_live_path(data_root, tmp_dir=tmp_dir)
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    doc = dict(payload)
    doc["updatedUtc"] = utc_now_iso()
    doc["updatedEpoch"] = round(time.time(), 3)
    raw = json.dumps(doc).encode("utf-8")
    tmp_path = f"{path}.{os.getpid()}.{threading.get_ident()}.tmp"
    fd = -1
    try:
        fd = os.open(
            tmp_path,
            os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_CLOEXEC", 0),
            0o644,
        )
        os.write(fd, raw)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, path)
    except OSError:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            if os.path.exists(tmp_path):
                os.remove(tmp_path)
        except OSError:
            pass
    return path


def read_gpu_live_heartbeat(
    data_root: str,
    tmp_dir: str = "/tmp",
    max_age_sec: float = 15.0,
) -> Optional[Dict[str, Any]]:
    """Read live RAM GPU telemetry heartbeat if present and fresh (within max_age_sec)."""
    if not data_root:
        return None
    path = get_gpu_live_path(data_root, tmp_dir=tmp_dir)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            return None
        upd = float(doc.get("updatedEpoch") or 0.0)
        if max_age_sec > 0.0 and upd > 0.0:
            age = time.time() - upd
            if age > float(max_age_sec):
                return None
            doc["ageSec"] = round(max(0.0, age), 2)
        return doc
    except Exception:
        return None


def append_gpu_orchestrator_log(data_root: str, tag: str, message: str) -> None:
    """Append a concise milestone line to <data_root>/logs/gpu_orchestrator.log via short closed write (0 open FDs)."""
    if not data_root:
        return
    try:
        log_dir = os.path.join(os.path.abspath(data_root), "logs")
        os.makedirs(log_dir, exist_ok=True)
        log_path = os.path.join(log_dir, "gpu_orchestrator.log")
        line = f"[{utc_now_iso()}] [{str(tag or 'INFO').upper()}] {sanitize_no_paths(str(message or ''), 320)}\n"
        fd = os.open(
            log_path,
            os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_CLOEXEC", 0),
            0o644,
        )
        try:
            os.write(fd, line.encode("utf-8"))
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass


def write_initial_starting_gpu_state(
    data_root: str,
    goal_preset: str = "SweetSpot",
    tune_profile: str = "Standard",
    safety_margin_core_mhz: int = -15,
    safety_margin_mem_mhz: int = -250,
    is_simulated: bool = False,
    tmp_dir: str = "/tmp",
) -> Dict[str, Any]:
    """Immediately persist initial RUNNING gpu_state.json + RAM live heartbeat (< 50 ms after lock acquire)
    so Phone Web UI and tty1 TUI display active confirmation during cold NVML / CUDA PTX / Vulkan BVH init."""
    norm_preset = normalize_gpu_goal_preset(goal_preset)
    norm_profile = normalize_gpu_tune_profile(tune_profile)
    now_iso = utc_now_iso()
    stage = "Phase 0/4: Probing GPU driver & NVML telemetry..."
    st: Dict[str, Any] = {
        "schemaVersion": 1,
        "status": "RUNNING",
        "isSimulated": bool(is_simulated),
        "goalPreset": norm_preset,
        "tuneProfile": norm_profile,
        "phaseIndex": 0,
        "totalPhases": 5,
        "currentPhase": "Phase0_StockBaseline",
        "percentComplete": 1.0,
        "stageLabel": stage,
        "startedUtc": now_iso,
        "updatedUtc": now_iso,
        "completedUtc": "",
        "workerPid": os.getpid(),
        "abortReason": "",
        "tdrRecoveryCount": 0,
        "safetyMarginCoreMhz": -abs(int(safety_margin_core_mhz)),
        "safetyMarginMemMhz": -abs(int(safety_margin_mem_mhz)),
        "engines": {"cuda": False, "tensor": False, "vulkan3d": False, "vulkanRt": False},
        "hardware": {},
        "baseline": _empty_metrics(),
        "tuned": _empty_metrics(),
        "discovered": {},
        "recommended": {},
        "delta": compute_gpu_delta_summary(None, None),
        "activeProfileId": "",
        "activeProfileName": "",
        "activeProfileFilename": "",
        "activeProfilePath": "",
        "reportPath": "",
        "priorCrashGuard": None,
        "steps": [],
    }
    save_gpu_state(data_root, st)
    write_gpu_live_heartbeat(
        data_root,
        {
            "active": True,
            "mode": "finder",
            "op": "init",
            "phaseIndex": 0,
            "currentPhase": "Phase0_StockBaseline",
            "percentComplete": 1.0,
            "stageLabel": stage,
            "stepElapsedSec": 0.0,
            "stepTargetSec": 0.0,
            "runElapsedSec": 0.0,
            "coreClockMhz": None,
            "memClockMhz": None,
            "powerWatts": None,
            "powerLimitWatts": None,
            "tempC": None,
            "fanPct": None,
            "pstate": None,
            "gpuUtilPct": None,
            "memUtilPct": None,
            "coreOffsetMhz": 0,
            "memOffsetMhz": 0,
            "maxLockedClockMhz": None,
        },
        tmp_dir=tmp_dir,
    )
    append_gpu_orchestrator_log(
        data_root,
        "START",
        f"preset={norm_preset} profile={norm_profile} pid={os.getpid()} sim={bool(is_simulated)}",
    )
    return st


def request_gpu_stop(data_root: str) -> str:
    p = get_gpu_stop_flag_path(data_root)
    save_atomic_fsync(p, (utc_now_iso() + "\n").encode("utf-8"))
    return p


def clear_gpu_stop(data_root: str) -> None:
    p = get_gpu_stop_flag_path(data_root)
    try:
        if os.path.exists(p):
            os.remove(p)
    except OSError:
        pass


def is_gpu_stop_requested(data_root: str) -> bool:
    return bool(data_root) and os.path.exists(get_gpu_stop_flag_path(data_root))


def load_gpu_state(data_root: str) -> Optional[Dict[str, Any]]:
    st_path = get_gpu_state_path(data_root)
    for cand in (st_path, st_path + ".bak"):
        if not os.path.isfile(cand):
            continue
        try:
            with open(cand, "r", encoding="utf-8") as f:
                doc = json.load(f)
            if isinstance(doc, dict) and doc.get("schemaVersion") == 1:
                return doc
        except Exception:
            continue
    return None


def save_gpu_state(data_root: str, state: Dict[str, Any]) -> None:
    state["updatedUtc"] = utc_now_iso()
    save_state_dual_fsync(get_gpu_state_path(data_root), json.dumps(state, indent=2).encode("utf-8"))


def load_gpu_precommit_guard(data_root: str) -> Dict[str, Any]:
    gp = get_gpu_guard_path(data_root)
    if os.path.isfile(gp):
        try:
            with open(gp, "r", encoding="utf-8") as f:
                doc = json.load(f)
            if isinstance(doc, dict):
                doc.setdefault("exists", True)
                return doc
        except Exception:
            pass
    return {
        "schemaVersion": 1,
        "exists": False,
        "status": "CLEAR",
        "context": "",
        "committedUtc": "",
        "clearedUtc": "",
        "gpuName": "",
        "pciDeviceId": "",
        "coreClockOffsetMhz": 0,
        "maxLockedClockMhz": None,
        "memClockOffsetMhz": 0,
        "powerLimitWatts": None,
        "reason": "",
    }


def arm_gpu_precommit_guard(
    data_root: str,
    context: str,
    caps: Optional[Dict[str, Any]],
    settings: Dict[str, Any],
) -> Dict[str, Any]:
    c = caps if isinstance(caps, dict) else {}
    doc = {
        "schemaVersion": 1,
        "exists": True,
        "status": "ARMED",
        "context": str(context or "apply"),
        "committedUtc": utc_now_iso(),
        "clearedUtc": "",
        "gpuName": str(c.get("gpuName") or ""),
        "pciDeviceId": str(c.get("pciDeviceId") or ""),
        "coreClockOffsetMhz": int(settings.get("coreClockOffsetMhz") or 0),
        "maxLockedClockMhz": settings.get("maxLockedClockMhz"),
        "memClockOffsetMhz": int(settings.get("memClockOffsetMhz") or 0),
        "powerLimitWatts": settings.get("powerLimitWatts"),
        "reason": "",
    }
    save_atomic_fsync(get_gpu_guard_path(data_root), json.dumps(doc, indent=2).encode("utf-8"))
    return doc


def clear_gpu_precommit_guard(data_root: str, reason: str = "Verified stable") -> Dict[str, Any]:
    doc = load_gpu_precommit_guard(data_root)
    doc["exists"] = True
    doc["status"] = "CLEAR"
    doc["clearedUtc"] = utc_now_iso()
    doc["reason"] = sanitize_no_paths(reason, 200)
    save_atomic_fsync(get_gpu_guard_path(data_root), json.dumps(doc, indent=2).encode("utf-8"))
    return doc


def trip_gpu_precommit_guard(data_root: str, reason: str) -> Dict[str, Any]:
    doc = load_gpu_precommit_guard(data_root)
    doc["exists"] = True
    doc["status"] = "TRIPPED"
    doc["reason"] = sanitize_no_paths(reason, 200)
    save_atomic_fsync(get_gpu_guard_path(data_root), json.dumps(doc, indent=2).encode("utf-8"))
    return doc


class GpuOrchestratorLock:
    """Exclusive flock-based single-instance lock for the USB GPU Undervolt Finder."""

    def __init__(self, data_root: str, tmp_dir: str = "/tmp") -> None:
        self.path = get_gpu_lock_path(data_root, tmp_dir=tmp_dir)
        self._fd: Optional[int] = None

    def acquire(self) -> bool:
        lock_dir = os.path.dirname(self.path)
        if lock_dir:
            os.makedirs(lock_dir, exist_ok=True)
        fd = os.open(self.path, os.O_CREAT | os.O_RDWR | getattr(os, "O_CLOEXEC", 0), 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return False
        try:
            os.ftruncate(fd, 0)
            os.lseek(fd, 0, os.SEEK_SET)
            os.write(fd, f"{os.getpid()}\n".encode("ascii"))
        except OSError:
            pass
        self._fd = fd
        return True

    def release(self) -> None:
        if self._fd is not None:
            try:
                fcntl.flock(self._fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = None


def is_gpu_orchestrator_running(data_root: str, tmp_dir: str = "/tmp") -> bool:
    lp = get_gpu_lock_path(data_root, tmp_dir=tmp_dir)
    if not os.path.exists(lp):
        return False
    fd = -1
    try:
        fd = os.open(lp, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False
        except OSError:
            return True
    except OSError:
        return False
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def reconcile_gpu_state(
    data_root: str,
    state: Optional[Dict[str, Any]],
    gpu_alive: bool,
) -> Optional[Dict[str, Any]]:
    """Reconcile a persisted gpu_state.json whose process exited unexpectedly (e.g. hard GPU crash reboot)."""
    if not isinstance(state, dict):
        return state
    if str(state.get("status") or "") != "RUNNING" or gpu_alive:
        return state
    reconciled = dict(state)
    guard = load_gpu_precommit_guard(data_root)
    if str(guard.get("status") or "") == "ARMED":
        c_off = int(guard.get("coreClockOffsetMhz") or 0)
        m_off = int(guard.get("memClockOffsetMhz") or 0)
        g_ctx = str(guard.get("context") or "apply")
        msg = (
            f"GPU Finder terminated unexpectedly while pre-commit guard was ARMED "
            f"({g_ctx}: Core {c_off:+d} MHz, Mem {m_off:+d} MHz). "
            "Hardware reset to stock at reboot; click Reset GPU Stock or start a new run (next run will cap below crashed offset)."
        )
        reconciled["status"] = "ABORTED"
        reconciled["abortReason"] = msg
        reconciled["stageLabel"] = msg
    else:
        reconciled["status"] = "STOPPED"
        reconciled["stageLabel"] = "Previous GPU Finder run is no longer active (process exited)."
    return reconciled


# ============================================================================
# Stress Backends: Out-of-Process Native uv-gpustress Client + Simulator
# ============================================================================

def _empty_metrics() -> Dict[str, Any]:
    return {
        "coreClockMhz": 0,
        "memClockMhz": 0,
        "voltageMv": 0.0,
        "powerWatts": 0.0,
        "tempC": 0.0,
        "fanPct": 0,
        "pstate": 0,
        "computeGflops": 0.0,
        "renderScoreFps": 0.0,
        "vramBandwidthGbs": 0.0,
        "throughputPerMhz": 0.0,
        "clockStretchPct": 0.0,
    }


def _empty_stress_result() -> Dict[str, Any]:
    return {
        "passed": False,
        "tdrDetected": False,
        "mathMismatchDetected": False,
        "clockStretchDetected": False,
        "xidDetected": False,
        "deviceRemovedCode": 0,
        "failureReason": "",
        "metrics": _empty_metrics(),
        "samplesCollected": 0,
        "tensorCoresActive": False,
        "rtCoresActive": False,
        "vulkan3dActive": False,
        "rtMraysPerSec": 0.0,
    }


class OutOfProcessGpuStressClient:
    """Parent-side proxy to native C uv-gpustress --worker (isolates CUDA/Vulkan faults & carries ref hashes)."""

    def __init__(
        self,
        gpustress_bin: str = DEFAULT_GPUSTRESS_BIN,
        device_index: int = 0,
        stop_flag_path: str = "",
        simulate: bool = False,
        live_cb: Optional[Callable[[Dict[str, Any]], None]] = None,
    ) -> None:
        self.gpustress_bin = gpustress_bin
        self.device_index = max(0, int(device_index))
        self.stop_flag_path = stop_flag_path
        self.simulate = bool(simulate)
        self._live_cb: Optional[Callable[[Dict[str, Any]], None]] = live_cb
        self._live_ctx: Dict[str, Any] = {}

        self._proc: Optional[subprocess.Popen] = None
        self.current_worker_pid: int = 0
        self.fma_ref_hex: str = ""
        self.vram_ref_hex: str = ""
        self.rt_ref_hex: str = ""
        self.cuda_available: bool = False
        self.vulkan_compute_fallback: bool = False
        self.tensor_active: bool = False
        self.rt_active: bool = False
        self.vulkan3d_active: bool = False
        self.release_contexts_count: int = 0

    def set_live_callback(self, cb: Optional[Callable[[Dict[str, Any]], None]]) -> None:
        self._live_cb = cb

    def set_live_context(self, **kwargs: Any) -> None:
        self._live_ctx.update(kwargs)

    def _kill_worker(self) -> None:
        p = self._proc
        self._proc = None
        self.current_worker_pid = 0
        if p is not None:
            try:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=3)
            except Exception:
                pass
            for stream in (p.stdin, p.stdout, p.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except Exception:
                        pass

    def _ensure_started(self) -> Tuple[bool, str]:
        if self._proc is not None and self._proc.poll() is None:
            return True, ""
        self._kill_worker()
        if not self.gpustress_bin or not os.path.isfile(self.gpustress_bin):
            return False, f"uv-gpustress binary not found at {self.gpustress_bin}"
        cmd = [
            self.gpustress_bin,
            "--worker",
            "--device-index", str(self.device_index),
            "--parent-pid", str(os.getpid()),
        ]
        if self.stop_flag_path:
            cmd += ["--stop-flag", self.stop_flag_path]
        if self.simulate:
            cmd.append("--simulate")
        try:
            self._proc = subprocess.Popen(
                cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                bufsize=1,
            )
            self.current_worker_pid = int(self._proc.pid or 0)
            return True, ""
        except Exception as exc:
            self._kill_worker()
            return False, f"Failed to launch uv-gpustress worker: {exc}"

    def _rpc(self, payload: Dict[str, Any], timeout_sec: float = 60.0) -> Tuple[bool, Dict[str, Any], str]:
        ok_s, err_s = self._ensure_started()
        if not ok_s or self._proc is None or self._proc.stdin is None or self._proc.stdout is None:
            return False, {}, err_s

        req = dict(payload)
        if self.fma_ref_hex:
            req["fmaRefHex"] = self.fma_ref_hex
        if self.vram_ref_hex:
            req["vramRefHex"] = self.vram_ref_hex
        if self.rt_ref_hex:
            req["rtRefHex"] = self.rt_ref_hex

        try:
            self._proc.stdin.write(json.dumps(req) + "\n")
            self._proc.stdin.flush()
        except Exception as exc:
            self._kill_worker()
            return False, {}, f"Worker stdin write failed (GPU fault/exit): {exc}"

        result_box: List[Optional[str]] = [None]
        read_err: List[str] = [""]

        def _reader() -> None:
            try:
                assert self._proc is not None and self._proc.stdout is not None
                result_box[0] = self._proc.stdout.readline()
            except Exception as exc:
                read_err[0] = str(exc)

        th = threading.Thread(target=_reader, daemon=True)
        th.start()
        th.join(timeout=timeout_sec)
        if th.is_alive():
            self._kill_worker()
            return False, {}, f"uv-gpustress worker timed out after {timeout_sec:.0f}s (possible GPU hang/XID)."

        line = result_box[0]
        if not line:
            rc = self._proc.poll() if self._proc else -1
            self._kill_worker()
            return False, {}, f"uv-gpustress worker exited unexpectedly (rc={rc}) {read_err[0]}".strip()

        try:
            resp = json.loads(line)
        except Exception as exc:
            self._kill_worker()
            return False, {}, f"Invalid JSON from uv-gpustress worker: {exc}"

        if resp.get("fmaRefHex"):
            self.fma_ref_hex = str(resp["fmaRefHex"])
        if resp.get("vramRefHex"):
            self.vram_ref_hex = str(resp["vramRefHex"])
        if resp.get("rtRefHex"):
            self.rt_ref_hex = str(resp["rtRefHex"])
        if "cudaAvailable" in resp:
            self.cuda_available = bool(resp["cudaAvailable"])
        if "vulkanComputeFallback" in resp:
            self.vulkan_compute_fallback = bool(resp["vulkanComputeFallback"])
        if "tensorActive" in resp:
            self.tensor_active = bool(resp["tensorActive"])
        if "rtCoresActive" in resp:
            self.rt_active = bool(resp["rtCoresActive"])
        if "vulkan3dActive" in resp:
            self.vulkan3d_active = bool(resp["vulkan3dActive"])
        return bool(resp.get("ok")), resp, str(resp.get("error") or "")

    def initialize(self) -> Tuple[bool, str]:
        ok, resp, err = self._rpc({"op": "init"}, timeout_sec=30.0)
        if not ok:
            return False, err or str(resp.get("error") or "GPU stress worker init failed")
        return True, ""

    def release_gpu_contexts(self) -> None:
        self.release_contexts_count += 1
        if self._proc is not None and self._proc.poll() is None:
            self._rpc({"op": "release"}, timeout_sec=10.0)

    def reset_contexts_after_fault(self) -> None:
        self._kill_worker()

    def close(self) -> None:
        if self._proc is not None and self._proc.poll() is None:
            try:
                self._rpc({"op": "quit"}, timeout_sec=3.0)
            except Exception:
                pass
        self._kill_worker()

    def _sample_telemetry_during(
        self,
        hw: Any,
        stop_ev: threading.Event,
        warmup_sec: float,
        samples_out: List[Dict[str, Any]],
        op_name: str = "",
        step_target_sec: float = 0.0,
        step_offset_sec: float = 0.0,
    ) -> None:
        t0 = time.monotonic()
        last_live_emit = -1e9
        while not stop_ev.is_set():
            now = time.monotonic()
            elapsed = now - t0
            want_metric = elapsed >= warmup_sec
            want_live = (
                self._live_cb is not None
                and (
                    (last_live_emit < 0.0 and elapsed >= 0.15)
                    or (last_live_emit >= 0.0 and (now - last_live_emit) >= 0.80)
                )
            )
            if want_metric or want_live:
                try:
                    snap = hw.probe_capabilities()
                    if isinstance(snap, dict) and snap.get("detected"):
                        if want_metric:
                            samples_out.append(snap)
                        if want_live and self._live_cb is not None:
                            last_live_emit = now
                            ctx = dict(self._live_ctx)
                            run_t0 = float(ctx.get("runStartMono") or t0)
                            core_off = snap.get("coreClockOffsetMhz")
                            if core_off is None:
                                core_off = ctx.get("coreOffsetMhz", 0)
                            mem_off = snap.get("memClockOffsetMhz")
                            if mem_off is None:
                                mem_off = ctx.get("memOffsetMhz", 0)
                            live_payload = {
                                "active": True,
                                "mode": str(ctx.get("mode") or "finder"),
                                "op": str(op_name or ctx.get("op") or "stress"),
                                "phaseIndex": int(ctx.get("phaseIndex") or 0),
                                "currentPhase": str(ctx.get("currentPhase") or ""),
                                "percentComplete": float(ctx.get("percentComplete") or 0.0),
                                "stageLabel": str(ctx.get("stageLabel") or ""),
                                "stepElapsedSec": round(max(0.0, float(step_offset_sec) + elapsed), 1),
                                "stepTargetSec": round(max(0.0, float(step_target_sec)), 1),
                                "runElapsedSec": round(max(0.0, now - run_t0), 1),
                                "coreClockMhz": snap.get("currentCoreClockMhz"),
                                "memClockMhz": snap.get("currentMemClockMhz"),
                                "powerWatts": snap.get("powerDrawWatts"),
                                "powerLimitWatts": snap.get("powerLimitWatts") or snap.get("powerLimitDefaultWatts"),
                                "tempC": snap.get("tempC"),
                                "fanPct": snap.get("fanSpeedPct"),
                                "pstate": snap.get("pstate"),
                                "gpuUtilPct": snap.get("gpuUtilizationPct"),
                                "memUtilPct": snap.get("memUtilizationPct"),
                                "coreOffsetMhz": int(core_off or 0),
                                "memOffsetMhz": int(mem_off or 0),
                                "maxLockedClockMhz": ctx.get("maxLockedClockMhz"),
                            }
                            try:
                                self._live_cb(live_payload)
                            except Exception:
                                pass
                except Exception:
                    pass
            stop_ev.wait(0.25)

    def _merge_telemetry(self, metrics: Dict[str, Any], samples: List[Dict[str, Any]]) -> None:
        if not samples:
            return
        def _avg(key: str) -> Optional[float]:
            vals = [float(s[key]) for s in samples if s.get(key) is not None]
            return (sum(vals) / len(vals)) if vals else None

        cc = _avg("currentCoreClockMhz")
        mc = _avg("currentMemClockMhz")
        mv = _avg("coreVoltageMv")
        pw = _avg("powerDrawWatts")
        tp = _avg("tempC")
        fn = _avg("fanSpeedPct")
        if cc is not None:
            metrics["coreClockMhz"] = int(round(cc))
        if mc is not None:
            metrics["memClockMhz"] = int(round(mc))
        if mv is not None:
            metrics["voltageMv"] = round(mv, 1)
        if pw is not None:
            metrics["powerWatts"] = round(pw, 1)
        if tp is not None:
            metrics["tempC"] = round(tp, 1)
        if fn is not None:
            metrics["fanPct"] = int(round(fn))

    def run_combined_stress(
        self,
        hw: Any,
        duration_ms: int,
        baseline_tp_per_mhz: float,
        capture_ref: bool,
        stop_fn: Optional[Callable[[], bool]] = None,
        progress_cb: Optional[Callable[[int, int, Dict[str, Any]], None]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        total_ms = max(1, int(duration_ms))
        chunk_ms = 30000
        start_uptime = get_kernel_uptime_sec()
        is_steady = total_ms >= 2500

        all_tele_samples: List[Dict[str, Any]] = []
        weighted_gf = 0.0
        weighted_fps = 0.0
        weighted_rt = 0.0
        elapsed_ms = 0
        total_samples = 0
        seg_idx = 0

        while elapsed_ms < total_ms:
            if stop_fn and stop_fn():
                res["passed"] = False
                res["failureReason"] = "STOP_REQUESTED"
                return res

            seg_ms = min(chunk_ms, total_ms - elapsed_ms)
            stop_ev = threading.Event()
            seg_tele: List[Dict[str, Any]] = []
            sampler = threading.Thread(
                target=self._sample_telemetry_during,
                args=(
                    hw,
                    stop_ev,
                    0.8 if (is_steady and seg_idx == 0) else 0.0,
                    seg_tele,
                    "combined",
                    total_ms / 1000.0,
                    elapsed_ms / 1000.0,
                ),
                daemon=True,
            )
            sampler.start()
            try:
                timeout_s = max(35.0, (seg_ms / 1000.0) + 25.0)
                ok_rpc, resp, err_rpc = self._rpc(
                    {
                        "op": "combined",
                        "durationMs": int(seg_ms),
                        "baselineTpPerMhz": float(baseline_tp_per_mhz),
                        "captureRef": bool(capture_ref and seg_idx == 0),
                    },
                    timeout_sec=timeout_s,
                )
            finally:
                stop_ev.set()
                sampler.join(timeout=2.0)

            if not seg_tele:
                try:
                    snap = hw.probe_capabilities()
                    if isinstance(snap, dict) and snap.get("detected"):
                        seg_tele.append(snap)
                except Exception:
                    pass
            all_tele_samples.extend(seg_tele)

            if not ok_rpc:
                res["passed"] = False
                res["tdrDetected"] = True
                res["failureReason"] = err_rpc or "GPU stress worker fault"
                self._merge_telemetry(res["metrics"], all_tele_samples)
                return res

            raw = resp.get("result") or {}
            rm = raw.get("metrics") or {}
            seg_gf = float(rm.get("computeGflops") or 0.0)
            seg_fps = float(rm.get("renderScoreFps") or 0.0)
            seg_rt = float(raw.get("rtMraysPerSec") or 0.0)
            total_samples += int(raw.get("samplesCollected") or 0)
            elapsed_ms += seg_ms
            weighted_gf += seg_gf * float(seg_ms)
            weighted_fps += seg_fps * float(seg_ms)
            weighted_rt += seg_rt * float(seg_ms)

            res.update({
                "passed": bool(raw.get("passed")),
                "tdrDetected": bool(raw.get("tdrDetected")),
                "mathMismatchDetected": bool(raw.get("mathMismatchDetected")),
                "deviceRemovedCode": int(raw.get("deviceRemovedCode") or 0),
                "failureReason": str(raw.get("failureReason") or ""),
                "samplesCollected": total_samples,
                "tensorCoresActive": bool(raw.get("tensorCoresActive")),
                "rtCoresActive": bool(raw.get("rtCoresActive")),
                "vulkan3dActive": bool(raw.get("vulkan3dActive")),
                "rtMraysPerSec": round(weighted_rt / float(elapsed_ms), 1),
            })
            res["metrics"]["computeGflops"] = round(weighted_gf / float(elapsed_ms), 1)
            res["metrics"]["renderScoreFps"] = round(weighted_fps / float(elapsed_ms), 1)
            self._merge_telemetry(res["metrics"], all_tele_samples)

            if not res["passed"]:
                return res

            # Linux kernel XID / amdgpu reset check (Linux equivalent of Display Event 4101)
            fault_hit, _fatal_bus, fault_detail = hw.check_gpu_fault_since(start_uptime)
            if fault_hit:
                res["passed"] = False
                res["tdrDetected"] = True
                res["xidDetected"] = True
                res["failureReason"] = fault_detail
                return res

            # Clock stretching detection (>10% throughput/MHz drop on steady warm windows >= 2.5s)
            clk = int(res["metrics"]["coreClockMhz"] or 0)
            gf = float(res["metrics"]["computeGflops"] or 0.0)
            if clk > 0 and gf > 0.1:
                tp_mhz = round(gf / float(clk), 4)
                res["metrics"]["throughputPerMhz"] = tp_mhz
                if is_steady and baseline_tp_per_mhz > 0.01:
                    drop_pct = ((baseline_tp_per_mhz - tp_mhz) / baseline_tp_per_mhz) * 100.0
                    res["metrics"]["clockStretchPct"] = round(max(0.0, drop_pct), 2)
                    if drop_pct > 10.0:
                        res["passed"] = False
                        res["clockStretchDetected"] = True
                        res["failureReason"] = f"Clock stretching detected ({drop_pct:.1f}% throughput/MHz drop below steady baseline)."
                        return res

            if progress_cb is not None and total_ms > chunk_ms:
                try:
                    progress_cb(elapsed_ms, total_ms, dict(res["metrics"]))
                except Exception:
                    pass
            seg_idx += 1

        return res

    def run_transient_cliff_gate(
        self,
        hw: Any,
        pulse_count: int,
        baseline_tp_per_mhz: float,
        stop_fn: Optional[Callable[[], bool]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        total_pulses = max(4, int(pulse_count))
        batch_max = 10
        start_uptime = get_kernel_uptime_sec()
        all_tele: List[Dict[str, Any]] = []
        done_pulses = 0
        weighted_gf = 0.0
        weighted_fps = 0.0
        weighted_rt = 0.0

        while done_pulses < total_pulses:
            if stop_fn and stop_fn():
                res["passed"] = False
                res["failureReason"] = "STOP_REQUESTED"
                return res
            batch = min(batch_max, total_pulses - done_pulses)
            stop_ev = threading.Event()
            seg_tele: List[Dict[str, Any]] = []
            sampler = threading.Thread(
                target=self._sample_telemetry_during,
                args=(
                    hw,
                    stop_ev,
                    0.0,
                    seg_tele,
                    "transient",
                    round(total_pulses * 0.9, 1),
                    round(done_pulses * 0.9, 1),
                ),
                daemon=True,
            )
            sampler.start()
            try:
                timeout_s = max(45.0, batch * 3.5 + 20.0)
                ok_rpc, resp, err_rpc = self._rpc(
                    {"op": "transient", "pulses": batch, "baselineTpPerMhz": float(baseline_tp_per_mhz)},
                    timeout_sec=timeout_s,
                )
            finally:
                stop_ev.set()
                sampler.join(timeout=2.0)

            all_tele.extend(seg_tele)
            if not ok_rpc:
                res["passed"] = False
                res["tdrDetected"] = True
                res["failureReason"] = err_rpc or "Transient cliff gate worker fault"
                self._merge_telemetry(res["metrics"], all_tele)
                return res

            raw = resp.get("result") or {}
            rm = raw.get("metrics") or {}
            got_p = int(raw.get("samplesCollected") or batch)
            done_pulses += batch
            weighted_gf += float(rm.get("computeGflops") or 0.0) * float(batch)
            weighted_fps += float(rm.get("renderScoreFps") or 0.0) * float(batch)
            weighted_rt += float(raw.get("rtMraysPerSec") or 0.0) * float(batch)

            res.update({
                "passed": bool(raw.get("passed")),
                "tdrDetected": bool(raw.get("tdrDetected")),
                "mathMismatchDetected": bool(raw.get("mathMismatchDetected")),
                "deviceRemovedCode": int(raw.get("deviceRemovedCode") or 0),
                "failureReason": str(raw.get("failureReason") or ""),
                "samplesCollected": min(total_pulses, done_pulses if got_p >= batch else done_pulses - batch + got_p),
                "tensorCoresActive": bool(raw.get("tensorCoresActive")),
                "rtCoresActive": bool(raw.get("rtCoresActive")),
                "vulkan3dActive": bool(raw.get("vulkan3dActive")),
                "rtMraysPerSec": round(weighted_rt / float(done_pulses), 1),
            })
            res["metrics"]["computeGflops"] = round(weighted_gf / float(done_pulses), 1)
            res["metrics"]["renderScoreFps"] = round(weighted_fps / float(done_pulses), 1)
            self._merge_telemetry(res["metrics"], all_tele)

            if not res["passed"]:
                return res

            fault_hit, _fatal_bus, fault_detail = hw.check_gpu_fault_since(start_uptime)
            if fault_hit:
                res["passed"] = False
                res["tdrDetected"] = True
                res["xidDetected"] = True
                res["failureReason"] = fault_detail
                return res

        return res

    def run_vram_bandwidth_check(
        self,
        hw: Any,
        passes: int,
        capture_ref: bool,
        stop_fn: Optional[Callable[[], bool]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        start_uptime = get_kernel_uptime_sec()
        n_passes = max(4, int(passes))
        stop_ev = threading.Event()
        vram_tele: List[Dict[str, Any]] = []
        sampler = threading.Thread(
            target=self._sample_telemetry_during,
            args=(hw, stop_ev, 0.0, vram_tele, "vram", round(n_passes * 0.35, 1), 0.0),
            daemon=True,
        )
        sampler.start()
        try:
            ok_rpc, resp, err_rpc = self._rpc(
                {"op": "vram", "passes": n_passes, "captureRef": bool(capture_ref)},
                timeout_sec=60.0,
            )
        finally:
            stop_ev.set()
            sampler.join(timeout=2.0)

        if not ok_rpc:
            res["passed"] = False
            res["tdrDetected"] = True
            res["failureReason"] = err_rpc or "GDDR7 VRAM check worker fault"
            self._merge_telemetry(res["metrics"], vram_tele)
            return res

        raw = resp.get("result") or {}
        res.update({
            "passed": bool(raw.get("passed")),
            "tdrDetected": bool(raw.get("tdrDetected")),
            "mathMismatchDetected": bool(raw.get("mathMismatchDetected")),
            "failureReason": str(raw.get("failureReason") or ""),
            "samplesCollected": int(raw.get("samplesCollected") or 0),
        })
        rm = raw.get("metrics") or {}
        res["metrics"]["vramBandwidthGbs"] = round(float(rm.get("vramBandwidthGbs") or 0.0), 1)

        if vram_tele:
            self._merge_telemetry(res["metrics"], vram_tele)
        else:
            try:
                snap = hw.probe_capabilities()
                if isinstance(snap, dict) and snap.get("detected"):
                    self._merge_telemetry(res["metrics"], [snap])
            except Exception:
                pass

        if res["passed"]:
            fault_hit, _fatal_bus, fault_detail = hw.check_gpu_fault_since(start_uptime)
            if fault_hit:
                res["passed"] = False
                res["tdrDetected"] = True
                res["xidDetected"] = True
                res["failureReason"] = fault_detail
        return res


class SimulatedGpuStressClient:
    """Fast deterministic GPU stress client for unit tests & QEMU shift-left edge-case testing."""

    def __init__(
        self,
        sim_hw: SimulatedGpuBackend,
        fail_init_after_reset: bool = False,
        transient_dip_mem_offset: Optional[int] = None,
        transient_dip_count: int = 0,
        phase4_pure_core_math_fail_count: int = 0,
    ) -> None:
        self.sim = sim_hw
        self.fail_init_after_reset = fail_init_after_reset
        self.transient_dip_mem_offset = transient_dip_mem_offset
        self._transient_dips_remaining = int(transient_dip_count)
        self._phase4_math_fails_remaining = int(phase4_pure_core_math_fail_count)
        self._reset_occurred = False
        self.release_contexts_count = 0
        self.reset_contexts_count = 0
        self._live_cb: Optional[Callable[[Dict[str, Any]], None]] = None
        self._live_ctx: Dict[str, Any] = {}

    def set_live_callback(self, cb: Optional[Callable[[Dict[str, Any]], None]]) -> None:
        self._live_cb = cb

    def set_live_context(self, **kwargs: Any) -> None:
        self._live_ctx.update(kwargs)

    def _emit_sim_live(self, op_name: str, target_sec: float = 0.0) -> None:
        if self._live_cb is None:
            return
        try:
            m = self.sim.compute_metrics()
            ctx = dict(self._live_ctx)
            run_t0 = float(ctx.get("runStartMono") or time.monotonic())
            self._live_cb({
                "active": True,
                "mode": str(ctx.get("mode") or "finder"),
                "op": op_name,
                "phaseIndex": int(ctx.get("phaseIndex") or 0),
                "currentPhase": str(ctx.get("currentPhase") or ""),
                "percentComplete": float(ctx.get("percentComplete") or 0.0),
                "stageLabel": str(ctx.get("stageLabel") or ""),
                "stepElapsedSec": round(target_sec, 1),
                "stepTargetSec": round(target_sec, 1),
                "runElapsedSec": round(max(0.0, time.monotonic() - run_t0), 1),
                "coreClockMhz": m.get("coreClockMhz"),
                "memClockMhz": m.get("memClockMhz"),
                "powerWatts": m.get("powerWatts"),
                "powerLimitWatts": round(float(self.sim.current_power_limit_w), 1),
                "tempC": m.get("tempC"),
                "fanPct": m.get("fanPct"),
                "pstate": m.get("pstate", 0),
                "gpuUtilPct": 99,
                "memUtilPct": 85,
                "coreOffsetMhz": int(self.sim.current_core_offset_mhz),
                "memOffsetMhz": int(self.sim.current_mem_offset_mhz),
                "maxLockedClockMhz": self.sim.current_max_locked_mhz,
            })
        except Exception:
            pass

    def initialize(self) -> Tuple[bool, str]:
        if self.fail_init_after_reset and self._reset_occurred:
            return False, "CUDA PTX initialization failed: cuCtxCreate rc=999"
        return True, ""

    def release_gpu_contexts(self) -> None:
        self.release_contexts_count += 1

    def reset_contexts_after_fault(self) -> None:
        self._reset_occurred = True
        self.reset_contexts_count += 1

    def close(self) -> None:
        pass

    def run_combined_stress(
        self,
        hw: Any,
        duration_ms: int,
        baseline_tp_per_mhz: float,
        capture_ref: bool,
        stop_fn: Optional[Callable[[], bool]] = None,
        progress_cb: Optional[Callable[[int, int, Dict[str, Any]], None]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        res["tensorCoresActive"] = True
        res["rtCoresActive"] = True
        res["vulkan3dActive"] = True
        res["rtMraysPerSec"] = 6250.0
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        # Optional Phase 4 pure non-TDR CUDA math failure injector (tests Core-only -15 MHz backoff!)
        if self._phase4_math_fails_remaining > 0 and self.sim.current_core_offset_mhz > 0 and self.sim.current_mem_offset_mhz > 0:
            self._phase4_math_fails_remaining -= 1
            res["passed"] = False
            res["mathMismatchDetected"] = True
            res["metrics"] = self.sim.compute_metrics()
            res["failureReason"] = f"Simulated pure CUDA PTX math mismatch at +{self.sim.current_core_offset_mhz} MHz."
            return res

        if self.sim.current_core_offset_mhz >= self.sim.core_steady_fail_offset:
            res["passed"] = False
            res["tdrDetected"] = True
            if self.sim.trigger_xid_on_fail:
                self.sim.last_fail_was_xid = True
                res["xidDetected"] = True
                res["failureReason"] = f"Simulated Linux NVIDIA Xid 13 fault at +{self.sim.current_core_offset_mhz} MHz core offset."
            else:
                res["mathMismatchDetected"] = True
                res["failureReason"] = f"Simulated CUDA PTX math mismatch at +{self.sim.current_core_offset_mhz} MHz core offset."
            return res

        if self.sim.current_mem_offset_mhz >= self.sim.mem_hard_fail_offset:
            res["passed"] = False
            res["mathMismatchDetected"] = True
            res["failureReason"] = f"Simulated GDDR7 checksum error at +{self.sim.current_mem_offset_mhz} MHz memory offset."
            return res

        res["passed"] = True
        res["metrics"] = self.sim.compute_metrics()
        res["samplesCollected"] = 4
        self._emit_sim_live("combined", max(0.1, duration_ms / 1000.0))
        return res

    def run_transient_cliff_gate(
        self,
        hw: Any,
        pulse_count: int,
        baseline_tp_per_mhz: float,
        stop_fn: Optional[Callable[[], bool]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        res["tensorCoresActive"] = True
        res["rtCoresActive"] = True
        res["vulkan3dActive"] = True
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        if self.sim.current_core_offset_mhz >= self.sim.core_transient_fail_offset:
            res["passed"] = False
            res["mathMismatchDetected"] = True
            res["failureReason"] = f"Simulated P8<->P0 transient Vdroop mismatch at +{self.sim.current_core_offset_mhz} MHz."
            return res

        res["passed"] = True
        res["metrics"] = self.sim.compute_metrics()
        res["samplesCollected"] = max(4, int(pulse_count))
        self._emit_sim_live("transient", round(max(4, int(pulse_count)) * 0.9, 1))
        return res

    def run_vram_bandwidth_check(
        self,
        hw: Any,
        passes: int,
        capture_ref: bool,
        stop_fn: Optional[Callable[[], bool]] = None,
    ) -> Dict[str, Any]:
        res = _empty_stress_result()
        if stop_fn and stop_fn():
            res["failureReason"] = "STOP_REQUESTED"
            return res

        if self.sim.current_mem_offset_mhz >= self.sim.mem_hard_fail_offset:
            res["passed"] = False
            res["mathMismatchDetected"] = True
            res["failureReason"] = f"Simulated GDDR7 checksum mismatch at +{self.sim.current_mem_offset_mhz} MHz."
            return res

        m = self.sim.compute_metrics()
        if (
            self.transient_dip_mem_offset is not None
            and self.sim.current_mem_offset_mhz == self.transient_dip_mem_offset
            and self._transient_dips_remaining > 0
        ):
            self._transient_dips_remaining -= 1
            m["vramBandwidthGbs"] = round(m["vramBandwidthGbs"] * 0.94, 1)  # 6% transient dip!

        res["passed"] = True
        res["metrics"] = m
        res["samplesCollected"] = max(4, int(passes))
        self._emit_sim_live("vram", round(max(4, int(passes)) * 0.35, 1))
        return res


# ============================================================================
# Automated 5-Phase GPU Undervolt Finder Orchestrator
# ============================================================================

def _shorten_gpu_name(name: str) -> str:
    s = str(name or "").replace("NVIDIA GeForce ", "").replace("NVIDIA ", "").strip()
    return s or "GPU"


def _write_gpu_markdown_report(data_root: str, state: Dict[str, Any]) -> str:
    rep_dir = os.path.join(os.path.abspath(data_root), "reports")
    os.makedirs(rep_dir, exist_ok=True)
    out_p = os.path.join(rep_dir, "GPU_REPORT.md")
    hw = state.get("hardware") or {}
    rec = state.get("recommended") or {}
    base = state.get("baseline") or {}
    tuned = state.get("tuned") or {}
    delta = state.get("delta") or {}
    cap_txt = f"{rec['maxLockedClockMhz']} MHz" if rec.get("maxLockedClockMhz") else "Unlocked"
    lines = [
        f"# Undervolty USB — GPU Undervolt Finder Report",
        "",
        f"- **GPU:** {hw.get('gpuName', 'GPU')} (`{hw.get('pciDeviceId', '')}`, Driver `{hw.get('driverVersion', '')}`)",
        f"- **Goal Preset:** {get_gpu_goal_display_name(state.get('goalPreset'))} (`{state.get('goalPreset')}`)",
        f"- **Tune Profile:** `{state.get('tuneProfile')}`",
        f"- **Status:** `{state.get('status')}` (Fault/XID recoveries: {state.get('tdrRecoveryCount', 0)})",
        f"- **Completed UTC:** `{state.get('completedUtc', '')}`",
        "",
        "## Recommended Daily Settings (Verified Stable)",
        "",
        f"- **Core V/F Offset:** `{int(rec.get('coreClockOffsetMhz') or 0):+d} MHz` (safety margin `{state.get('safetyMarginCoreMhz', -15)} MHz`)",
        f"- **Boost Clock Cap:** `{cap_txt}`",
        f"- **Memory Offset:** `{int(rec.get('memClockOffsetMhz') or 0):+d} MHz` (safety margin `{state.get('safetyMarginMemMhz', -250)} MHz`)",
        f"- **Power Limit:** `{rec.get('powerLimitWatts') or '--'} W` (`{rec.get('powerLimitPct') or '--'}%`)",
        "",
        "## Stock vs. Tuned A/B Telemetry",
        "",
        "| Metric | Stock (0 / 0) | Tuned | Delta |",
        "|---|---:|---:|---:|",
        f"| Core Clock | {base.get('coreClockMhz', 0)} MHz | {tuned.get('coreClockMhz', 0)} MHz | {int(delta.get('clockDeltaMhz') or 0):+d} MHz |",
        f"| Core Voltage | {base.get('voltageMv', 0):.1f} mV | {tuned.get('voltageMv', 0):.1f} mV | {float(delta.get('voltageDeltaMv') or 0):+.1f} mV |",
        f"| Power Draw | {base.get('powerWatts', 0):.1f} W | {tuned.get('powerWatts', 0):.1f} W | {float(delta.get('powerDeltaWatts') or 0):+.1f} W ({float(delta.get('powerDeltaPct') or 0):+.1f}%) |",
        f"| Temperature | {base.get('tempC', 0):.1f} °C | {tuned.get('tempC', 0):.1f} °C | {float(delta.get('tempDeltaC') or 0):+.1f} °C |",
        f"| Compute (CUDA/Tensor) | {base.get('computeGflops', 0):.1f} GFLOPS | {tuned.get('computeGflops', 0):.1f} GFLOPS | {float(delta.get('perfDeltaPct') or 0):+.2f}% |",
        f"| GDDR7 Bandwidth | {base.get('vramBandwidthGbs', 0):.1f} GB/s | {tuned.get('vramBandwidthGbs', 0):.1f} GB/s | {float(delta.get('vramBandwidthDeltaPct') or 0):+.2f}% |",
        "",
        f"Saved cross-ecosystem `.uvgpu.json`: `{state.get('activeProfileFilename') or ''}` (imports automatically into Windows Undervolty).",
        "",
    ]
    save_atomic_fsync(out_p, ("\n".join(lines)).encode("utf-8"))
    return out_p


class GpuUndervoltOrchestrator:
    """Automated 5-phase GPU Undervolt Finder for Undervolty USB."""

    def __init__(
        self,
        data_root: str,
        hw_backend: Any,
        stress_client: Any,
        goal_preset: str = "SweetSpot",
        tune_profile: str = "Standard",
        safety_margin_core_mhz: int = -15,
        safety_margin_mem_mhz: int = -250,
        max_core_sweep_offset_mhz: int = 660,
        max_mem_sweep_offset_mhz: int = 6000,
    ) -> None:
        self.data_root = os.path.abspath(data_root)
        self.hw = hw_backend
        self.stress = stress_client
        self.goal_preset = normalize_gpu_goal_preset(goal_preset)
        self.tune_profile = normalize_gpu_tune_profile(tune_profile)
        self.safety_margin_core_mhz = -abs(int(safety_margin_core_mhz))
        self.safety_margin_mem_mhz = -abs(int(safety_margin_mem_mhz))
        self.max_core_sweep_offset_mhz = max(60, min(1000, int(max_core_sweep_offset_mhz)))
        self.max_mem_sweep_offset_mhz = max(0, min(6000, int(max_mem_sweep_offset_mhz)))
        self._state: Dict[str, Any] = {}
        self._run_t0: float = time.monotonic()
        self._last_caps: Dict[str, Any] = {}
        self._active_settings: Dict[str, Any] = {
            "coreClockOffsetMhz": 0,
            "memClockOffsetMhz": 0,
            "maxLockedClockMhz": None,
        }
        self._live_finished: bool = False

    def _get_durations(self) -> Dict[str, int]:
        if getattr(self.hw, "is_simulated", False) or self.tune_profile == "SelfTest":
            return {
                "baselineMs": 15,
                "phase1StepMs": 15,
                "phase2Pulses": 4,
                "phase3VramPasses": 4,
                "phase4SoakMs": 15,
                "phase4Pulses": 4,
                "abVerifyMs": 15,
            }
        if self.tune_profile == "Quick":
            return {
                "baselineMs": 8000,
                "phase1StepMs": 5000,
                "phase2Pulses": 10,
                "phase3VramPasses": 12,
                "phase4SoakMs": 35000,
                "phase4Pulses": 8,
                "abVerifyMs": 8000,
            }
        if self.tune_profile == "Overnight":
            return {
                "baselineMs": 20000,
                "phase1StepMs": 14000,
                "phase2Pulses": 30,
                "phase3VramPasses": 24,
                "phase4SoakMs": 1800000,
                "phase4Pulses": 24,
                "abVerifyMs": 15000,
            }
        return {
            "baselineMs": 12000,
            "phase1StepMs": 8000,
            "phase2Pulses": 16,
            "phase3VramPasses": 16,
            "phase4SoakMs": 180000,
            "phase4Pulses": 12,
            "abVerifyMs": 12000,
        }

    def _is_stopped(self) -> bool:
        return is_gpu_stop_requested(self.data_root)

    def _log_event(self, level: str, phase: str, message: str) -> None:
        try:
            log_dir = os.path.join(self.data_root, "logs")
            os.makedirs(log_dir, exist_ok=True)
            rec = {
                "timestampUtc": utc_now_iso(),
                "level": level,
                "phase": phase,
                "message": sanitize_no_paths(message, 280),
            }
            with open(os.path.join(log_dir, "gpu_events.jsonl"), "a", encoding="utf-8") as f:
                f.write(json.dumps(rec) + "\n")
        except Exception:
            pass

    def _persist(self) -> None:
        save_gpu_state(self.data_root, self._state)

    def _sync_live_context(self, op_name: str = "") -> None:
        if hasattr(self.stress, "set_live_context"):
            self.stress.set_live_context(
                mode="finder",
                op=op_name,
                phaseIndex=int(self._state.get("phaseIndex") or 0),
                currentPhase=str(self._state.get("currentPhase") or ""),
                percentComplete=float(self._state.get("percentComplete") or 0.0),
                stageLabel=str(self._state.get("stageLabel") or ""),
                runStartMono=self._run_t0,
                coreOffsetMhz=int(self._active_settings.get("coreClockOffsetMhz") or 0),
                memOffsetMhz=int(self._active_settings.get("memClockOffsetMhz") or 0),
                maxLockedClockMhz=self._active_settings.get("maxLockedClockMhz"),
            )

    def _emit_live_heartbeat(
        self,
        active: bool = True,
        op_name: str = "",
        snap: Optional[Dict[str, Any]] = None,
        last_result: Optional[Dict[str, Any]] = None,
    ) -> None:
        s = snap if isinstance(snap, dict) else self._last_caps
        payload: Dict[str, Any] = {
            "active": bool(active),
            "mode": "finder",
            "op": str(op_name or ("done" if not active else "phase")),
            "phaseIndex": int(self._state.get("phaseIndex") or 0),
            "currentPhase": str(self._state.get("currentPhase") or ""),
            "percentComplete": float(self._state.get("percentComplete") or 0.0),
            "stageLabel": str(self._state.get("stageLabel") or ""),
            "stepElapsedSec": 0.0,
            "stepTargetSec": 0.0,
            "runElapsedSec": round(max(0.0, time.monotonic() - self._run_t0), 1),
            "coreClockMhz": s.get("currentCoreClockMhz") if isinstance(s, dict) else None,
            "memClockMhz": s.get("currentMemClockMhz") if isinstance(s, dict) else None,
            "powerWatts": s.get("powerDrawWatts") if isinstance(s, dict) else None,
            "powerLimitWatts": (s.get("powerLimitWatts") or s.get("powerLimitDefaultWatts")) if isinstance(s, dict) else None,
            "tempC": s.get("tempC") if isinstance(s, dict) else None,
            "fanPct": s.get("fanSpeedPct") if isinstance(s, dict) else None,
            "pstate": s.get("pstate") if isinstance(s, dict) else None,
            "gpuUtilPct": s.get("gpuUtilizationPct") if isinstance(s, dict) else None,
            "memUtilPct": s.get("memUtilizationPct") if isinstance(s, dict) else None,
            "coreOffsetMhz": int(self._active_settings.get("coreClockOffsetMhz") or 0),
            "memOffsetMhz": int(self._active_settings.get("memClockOffsetMhz") or 0),
            "maxLockedClockMhz": self._active_settings.get("maxLockedClockMhz"),
        }
        if last_result is not None:
            payload["lastResult"] = last_result
        if not active:
            self._live_finished = True
        write_gpu_live_heartbeat(self.data_root, payload)

    def _update_progress(self, phase_idx: int, phase_name: str, pct: float, label: str) -> None:
        prev_phase = str(self._state.get("currentPhase") or "")
        self._state["phaseIndex"] = int(phase_idx)
        self._state["currentPhase"] = phase_name
        self._state["percentComplete"] = round(max(0.0, min(100.0, float(pct))), 1)
        self._state["stageLabel"] = label
        self._persist()
        self._sync_live_context()
        if str(self._state.get("status") or "") == "RUNNING":
            self._emit_live_heartbeat(active=True, op_name=phase_name)
        if phase_name and phase_name != prev_phase:
            append_gpu_orchestrator_log(self.data_root, f"PHASE{int(phase_idx)}", f"{phase_name}: {label}")

    def _record_step(
        self,
        phase_idx: int,
        phase_name: str,
        settings: Optional[Dict[str, Any]],
        outcome: str,
        detail: str,
        metrics: Optional[Dict[str, Any]],
    ) -> None:
        s = settings or {}
        m = metrics or {}
        rec = {
            "timestampUtc": utc_now_iso(),
            "phaseIndex": int(phase_idx),
            "phaseName": phase_name,
            "coreOffsetMhz": int(s.get("coreClockOffsetMhz") or 0),
            "maxLockedClockMhz": s.get("maxLockedClockMhz"),
            "memOffsetMhz": int(s.get("memClockOffsetMhz") or 0),
            "powerLimitWatts": s.get("powerLimitWatts"),
            "outcome": outcome,
            "detail": detail,
            "coreClockMhz": int(m.get("coreClockMhz") or 0),
            "memClockMhz": int(m.get("memClockMhz") or 0),
            "voltageMv": float(m.get("voltageMv") or 0.0),
            "powerWatts": float(m.get("powerWatts") or 0.0),
            "tempC": float(m.get("tempC") or 0.0),
            "computeGflops": float(m.get("computeGflops") or 0.0),
            "renderScoreFps": float(m.get("renderScoreFps") or 0.0),
            "vramBandwidthGbs": float(m.get("vramBandwidthGbs") or 0.0),
        }
        self._state["steps"].append(rec)
        self._log_event("INFO" if outcome == "PASS" else "WARN", phase_name, detail)
        if outcome in ("BACKOFF", "XID_RECOVERED", "FAIL", "KNEE_DETECTED"):
            append_gpu_orchestrator_log(self.data_root, outcome, f"{phase_name}: {detail}")
        self._persist()

    def _commit_with_guard(self, context: str, caps: Dict[str, Any], settings: Dict[str, Any]) -> Tuple[bool, str]:
        self._active_settings = {
            "coreClockOffsetMhz": int(settings.get("coreClockOffsetMhz") or 0),
            "memClockOffsetMhz": int(settings.get("memClockOffsetMhz") or 0),
            "maxLockedClockMhz": settings.get("maxLockedClockMhz"),
        }
        self._sync_live_context()
        arm_gpu_precommit_guard(self.data_root, context, caps, settings)
        return self.hw.apply_settings(settings)

    def _recover_from_failure(self, phase_name: str, reason: str) -> bool:
        self._state["tdrRecoveryCount"] = int(self._state.get("tdrRecoveryCount", 0)) + 1
        self._active_settings = {"coreClockOffsetMhz": 0, "memClockOffsetMhz": 0, "maxLockedClockMhz": None}
        self._sync_live_context()
        self._log_event("WARN", phase_name, f"GPU fault/XID caught ({reason}) — killing faulted worker, resetting to stock & recovering driver...")
        append_gpu_orchestrator_log(self.data_root, "BACKOFF", f"{phase_name}: recovery triggered ({reason})")
        # 1. Kill poisoned CUDA/Vulkan stress worker FIRST so faulted GPU channels tear down cleanly.
        self.stress.reset_contexts_after_fault()
        # 2. Attempt immediate stock reset; if NVML handle is stale during XID, we retry after wait_for_driver_recovery().
        ok_rst, err_rst = self.hw.reset_to_stock()

        rec_ok, rec_detail = self.hw.wait_for_driver_recovery(15.0)
        self._log_event("INFO" if rec_ok else "ERROR", phase_name, rec_detail)
        if not rec_ok:
            return False

        # 3. If initial reset failed before session refresh, re-apply stock reset on the fresh NVML session.
        if not ok_rst:
            ok_rst, err_rst = self.hw.reset_to_stock()
            if not ok_rst:
                self._log_event("ERROR", phase_name, f"Post-recovery stock reset failed: {err_rst}")
                return False

        clear_gpu_precommit_guard(self.data_root, f"Reset to stock during zero-reboot recovery: {reason}")

        max_attempts = 1 if getattr(self.hw, "is_simulated", False) else 4
        last_err = ""
        for attempt in range(1, max_attempts + 1):
            if self._is_stopped():
                return False
            ok_init, err_init = self.stress.initialize()
            if ok_init:
                if attempt > 1:
                    self._log_event("INFO", phase_name, f"Fresh GPU stress worker re-initialized at stock on attempt {attempt}.")
                return True
            last_err = err_init
            self.stress.reset_contexts_after_fault()
            if attempt < max_attempts:
                self._log_event("WARN", phase_name, f"Post-fault worker init attempt {attempt} waiting on driver ({err_init})...")
                time.sleep(1.0)
        self._log_event("ERROR", phase_name, f"Post-fault stress worker re-init failed at stock (0/0): {last_err}")
        return False

    def _handle_user_stop(self) -> Dict[str, Any]:
        self._active_settings = {"coreClockOffsetMhz": 0, "memClockOffsetMhz": 0, "maxLockedClockMhz": None}
        self.hw.reset_to_stock()
        clear_gpu_precommit_guard(self.data_root, "Stopped by user — GPU reset to stock.")
        clear_gpu_stop(self.data_root)
        self._state["status"] = "STOPPED"
        self._state["stageLabel"] = "Stopped by user — GPU safely reset to stock (0 / 0)."
        self._log_event("WARN", self._state.get("currentPhase", ""), self._state["stageLabel"])
        append_gpu_orchestrator_log(self.data_root, "STOPPED", self._state["stageLabel"])
        self._persist()
        self._emit_live_heartbeat(active=False, op_name="stopped", last_result={"ok": False, "status": "STOPPED", "message": self._state["stageLabel"]})
        return self._state

    def _abort(self, reason: str, phase: str) -> Dict[str, Any]:
        self._active_settings = {"coreClockOffsetMhz": 0, "memClockOffsetMhz": 0, "maxLockedClockMhz": None}
        try:
            self.hw.reset_to_stock()
        except Exception:
            pass
        clear_gpu_precommit_guard(self.data_root, f"Aborted ({reason}) — GPU reset to stock.")
        self._state["status"] = "ABORTED"
        self._state["abortReason"] = reason
        self._state["stageLabel"] = f"Aborted (GPU reset to stock): {reason}"
        self._log_event("ERROR", phase, self._state["stageLabel"])
        append_gpu_orchestrator_log(self.data_root, "ABORTED", f"{phase}: {reason}")
        self._persist()
        self._emit_live_heartbeat(active=False, op_name="aborted", last_result={"ok": False, "status": "ABORTED", "failureReason": reason})
        return self._state

    def run(self) -> Dict[str, Any]:
        clear_gpu_stop(self.data_root)
        self._run_t0 = time.monotonic()
        self._live_finished = False
        self._active_settings = {"coreClockOffsetMhz": 0, "memClockOffsetMhz": 0, "maxLockedClockMhz": None}
        self._state = {
            "schemaVersion": 1,
            "status": "RUNNING",
            "isSimulated": bool(getattr(self.hw, "is_simulated", False)),
            "goalPreset": self.goal_preset,
            "tuneProfile": self.tune_profile,
            "phaseIndex": 0,
            "totalPhases": 5,
            "currentPhase": "Phase0_StockBaseline",
            "percentComplete": 1.0,
            "stageLabel": "Phase 0/4: Probing GPU driver & NVML telemetry...",
            "startedUtc": utc_now_iso(),
            "updatedUtc": utc_now_iso(),
            "completedUtc": "",
            "workerPid": os.getpid(),
            "abortReason": "",
            "tdrRecoveryCount": 0,
            "safetyMarginCoreMhz": self.safety_margin_core_mhz,
            "safetyMarginMemMhz": self.safety_margin_mem_mhz,
            "engines": {"cuda": False, "tensor": False, "vulkan3d": False, "vulkanRt": False},
            "hardware": {},
            "baseline": _empty_metrics(),
            "tuned": _empty_metrics(),
            "discovered": {},
            "recommended": {},
            "delta": compute_gpu_delta_summary(None, None),
            "activeProfileId": "",
            "activeProfileName": "",
            "activeProfileFilename": "",
            "activeProfilePath": "",
            "reportPath": "",
            "priorCrashGuard": None,
            "steps": [],
        }
        # Persist immediately so TUI / Phone Web UI show RUNNING within milliseconds (even during cold CUDA/Vulkan JIT!)
        self._persist()
        if hasattr(self.stress, "set_live_callback"):
            self.stress.set_live_callback(lambda payload: write_gpu_live_heartbeat(self.data_root, payload))
        self._sync_live_context(op_name="init")
        self._emit_live_heartbeat(active=True, op_name="init")
        append_gpu_orchestrator_log(
            self.data_root,
            "PHASE0",
            f"Run initialized (preset={self.goal_preset}, profile={self.tune_profile})",
        )

        # Check for an uncommitted pre-commit guard left over from a hard PCIe lockup reboot
        prev_guard = load_gpu_precommit_guard(self.data_root)
        crashed_core_ceiling: Optional[int] = None
        crashed_mem_ceiling: Optional[int] = None
        if prev_guard.get("status") == "ARMED":
            c_core = int(prev_guard.get("coreClockOffsetMhz") or 0)
            c_mem = int(prev_guard.get("memClockOffsetMhz") or 0)
            ctx_lbl = str(prev_guard.get("context") or "unknown")
            trip_msg = (
                f"Detected uncommitted GPU pre-commit guard from prior reboot "
                f"({ctx_lbl}: Core {c_core:+d} MHz, Mem {c_mem:+d} MHz) — capping sweep below crashed offset."
            )
            trip_gpu_precommit_guard(self.data_root, trip_msg)
            self._state["priorCrashGuard"] = {"context": ctx_lbl, "coreOffsetMhz": c_core, "memOffsetMhz": c_mem}
            self._log_event("WARN", "PreFlight", trip_msg)
            append_gpu_orchestrator_log(self.data_root, "GUARD_TRIP", trip_msg)
            if c_core > 0:
                crashed_core_ceiling = max(0, c_core - 15)
            if c_mem > 0:
                crashed_mem_ceiling = max(0, c_mem - 250)

        caps = self.hw.probe_capabilities()
        self._last_caps = dict(caps) if isinstance(caps, dict) else {}
        self._state["hardware"] = caps
        append_gpu_orchestrator_log(
            self.data_root,
            "HW_PROBED",
            (
                f"gpu={caps.get('gpuName', 'unknown')} pci={caps.get('pciDeviceId', '')} "
                f"driver={caps.get('driverVersion', '')} vfSupported={bool(caps.get('vfUndervoltSupported'))}"
            ),
        )
        if not caps.get("detected") or not caps.get("vfUndervoltSupported"):
            reason = str(caps.get("error") or "Live GPU V/F undervolting is unavailable on this GPU/driver.")
            return self._abort(reason, "PreFlight")

        # Persist BEFORE cold CUDA sm_80 Tensor PTX JIT + Vulkan 8,192-triangle BVH build (10-25s on first boot)
        self._update_progress(
            0,
            "Phase0_StockBaseline",
            2.0,
            "Phase 0/4: Initializing CUDA PTX Tensor & Vulkan 3D/RT engines...",
        )

        ok_init, err_init = self.stress.initialize()
        if not ok_init:
            return self._abort(f"GPU stress engine initialization failed: {err_init}", "PreFlight")

        self._state["engines"] = {
            "cuda": True if getattr(self.hw, "is_simulated", False) else bool(getattr(self.stress, "cuda_available", False)),
            "tensor": bool(getattr(self.stress, "tensor_active", getattr(self.hw, "is_simulated", False))),
            "vulkan3d": bool(getattr(self.stress, "vulkan3d_active", getattr(self.hw, "is_simulated", False))),
            "vulkanRt": bool(getattr(self.stress, "rt_active", getattr(self.hw, "is_simulated", False))),
            "vulkanComputeFallback": bool(getattr(self.stress, "vulkan_compute_fallback", False)),
        }
        append_gpu_orchestrator_log(
            self.data_root,
            "ENGINES_READY",
            (
                f"cuda={self._state['engines']['cuda']} tensor={self._state['engines']['tensor']} "
                f"vulkan3d={self._state['engines']['vulkan3d']} vulkanRt={self._state['engines']['vulkanRt']}"
            ),
        )
        self._update_progress(
            0,
            "Phase0_StockBaseline",
            3.0,
            "Phase 0/4: Stress engines ready — resetting to stock for warm baseline...",
        )

        dur = self._get_durations()
        try:
            # =====================================================================
            # PHASE 0 — Stock Baseline (0 / 0, unlocked clocks, 100% default power)
            # =====================================================================
            self._update_progress(0, "Phase0_StockBaseline", 4.0, "Phase 0/4: Resetting GPU to stock & measuring warm 3D + Compute + GDDR7 baseline...")
            ok_rst, err_rst = self.hw.reset_to_stock()
            if not ok_rst:
                return self._abort(f"Failed to reset GPU to stock before Phase 0: {err_rst}", "Phase0_StockBaseline")
            if self._is_stopped():
                return self._handle_user_stop()

            base_stress = self.stress.run_combined_stress(self.hw, dur["baselineMs"], 0.0, True, self._is_stopped)
            if self._is_stopped():
                return self._handle_user_stop()
            if not base_stress["passed"]:
                return self._abort(f"Stock baseline unstable at 0/0: {base_stress['failureReason']}", "Phase0_StockBaseline")

            self._state["engines"]["tensor"] = bool(base_stress.get("tensorCoresActive"))
            self._state["engines"]["vulkan3d"] = bool(base_stress.get("vulkan3dActive"))
            self._state["engines"]["vulkanRt"] = bool(base_stress.get("rtCoresActive"))

            base_vram = self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], True, self._is_stopped)
            if self._is_stopped():
                return self._handle_user_stop()
            if not base_vram["passed"]:
                return self._abort(f"Stock GDDR7 baseline unstable: {base_vram['failureReason']}", "Phase0_StockBaseline")

            baseline = dict(base_stress["metrics"])
            baseline["vramBandwidthGbs"] = float(base_vram["metrics"].get("vramBandwidthGbs") or 0.0)
            self._state["baseline"] = baseline
            base_tp_per_mhz = float(baseline.get("throughputPerMhz") or 0.0)

            target_cap_mhz, target_pwr_w, target_pwr_pct = compute_gpu_preset_targets(
                self.goal_preset, caps, int(baseline.get("coreClockMhz") or 0)
            )
            cap_disp = f"{target_cap_mhz} MHz" if target_cap_mhz else "Unlocked"
            self._record_step(
                0,
                "Phase0_StockBaseline",
                {"coreClockOffsetMhz": 0, "maxLockedClockMhz": None, "memClockOffsetMhz": 0, "powerLimitWatts": caps.get("powerLimitDefaultWatts")},
                "PASS",
                (
                    f"Stock Baseline: {baseline.get('coreClockMhz', 0)} MHz @ {baseline.get('voltageMv', 0):.0f} mV · "
                    f"{baseline.get('powerWatts', 0):.0f} W · {baseline.get('tempC', 0):.0f}°C · "
                    f"{baseline.get('computeGflops', 0):.0f} GFLOPS · {baseline.get('vramBandwidthGbs', 0):.1f} GB/s | "
                    f"Target ({get_gpu_goal_display_name(self.goal_preset)}): Cap {cap_disp}, Power {target_pwr_w or 0:.0f} W"
                ),
                baseline,
            )

            # =====================================================================
            # PHASE 1 — Core V/F Curve Sweep ("Shift + Cap")
            # Decelerating schedule: +45 -> +30 -> +15 MHz with zero-reboot recovery
            # =====================================================================
            core_rng = caps.get("coreOffsetRangeMhz")
            hw_max_core = int(core_rng[1]) if (isinstance(core_rng, (list, tuple)) and len(core_rng) == 2 and core_rng[1]) else 1000
            max_core_limit = min(self.max_core_sweep_offset_mhz, hw_max_core)
            if crashed_core_ceiling is not None:
                max_core_limit = min(max_core_limit, crashed_core_ceiling)

            step_schedule = (45, 30, 15)
            best_core_offset = 0
            lowest_failed_core = max_core_limit + 1
            best_core_metrics = dict(baseline)
            step_idx = 0

            self._update_progress(1, "Phase1_CoreVfSweep", 18.0, "Phase 1/4: Sweeping Core V/F curve (+45 -> +30 -> +15 MHz) under 3D + CUDA + RT checksums...")

            while step_idx < len(step_schedule):
                if self._is_stopped():
                    return self._handle_user_stop()
                delta = step_schedule[step_idx]
                cand = best_core_offset + delta
                if cand > max_core_limit or cand >= lowest_failed_core:
                    step_idx += 1
                    continue

                p1_pct = 18.0 + min(32.0, (float(cand) / max(1.0, float(max_core_limit))) * 32.0)
                self._update_progress(
                    1,
                    "Phase1_CoreVfSweep",
                    p1_pct,
                    f"Phase 1/4: Testing Core +{cand} MHz (step +{delta} MHz, Cap {cap_disp})...",
                )
                cand_settings = {
                    "coreClockOffsetMhz": cand,
                    "maxLockedClockMhz": target_cap_mhz,
                    "memClockOffsetMhz": 0,
                    "powerLimitWatts": target_pwr_w,
                    "powerLimitPct": target_pwr_pct,
                }
                ok_ap, err_ap = self._commit_with_guard("phase1_core_sweep", caps, cand_settings)
                if not ok_ap:
                    lowest_failed_core = min(lowest_failed_core, cand)
                    self._record_step(1, "Phase1_CoreVfSweep", cand_settings, "FAIL", f"Driver apply rejected: {err_ap}", None)
                    if not self._recover_from_failure("Phase1_CoreVfSweep", err_ap):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"GPU driver failed to recover after apply error: {err_ap}", "Phase1_CoreVfSweep")
                    step_idx += 1
                    continue

                step_res = self.stress.run_combined_stress(self.hw, dur["phase1StepMs"], base_tp_per_mhz, False, self._is_stopped)
                if self._is_stopped():
                    return self._handle_user_stop()

                if step_res["passed"]:
                    best_core_offset = cand
                    best_core_metrics = dict(step_res["metrics"])
                    mv_d = float(best_core_metrics.get("voltageMv") or 0.0) - float(baseline.get("voltageMv") or 0.0)
                    self._record_step(
                        1,
                        "Phase1_CoreVfSweep",
                        cand_settings,
                        "PASS",
                        (
                            f"Core +{cand} MHz PASS: {best_core_metrics.get('coreClockMhz', 0)} MHz @ "
                            f"{best_core_metrics.get('voltageMv', 0):.0f} mV ({mv_d:+.1f} mV) · "
                            f"{best_core_metrics.get('powerWatts', 0):.0f} W · {best_core_metrics.get('tempC', 0):.0f}°C"
                        ),
                        best_core_metrics,
                    )
                else:
                    lowest_failed_core = min(lowest_failed_core, cand)
                    tag = "XID_RECOVERED" if step_res.get("tdrDetected") else ("STRETCH" if step_res.get("clockStretchDetected") else "FAIL")
                    self._record_step(
                        1,
                        "Phase1_CoreVfSweep",
                        cand_settings,
                        tag,
                        f"Core +{cand} MHz {tag}: {step_res['failureReason']}",
                        step_res.get("metrics"),
                    )
                    if not self._recover_from_failure("Phase1_CoreVfSweep", step_res["failureReason"]):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"GPU driver did not recover after fault at +{cand} MHz.", "Phase1_CoreVfSweep")
                    step_idx += 1

            # =====================================================================
            # PHASE 2 — Idle <-> Boost Transient Cliff-Drop Gate (P8 <-> P0 pulses)
            # =====================================================================
            self._update_progress(2, "Phase2_TransientCliffGate", 54.0, "Phase 2/4: Running P8 Idle <-> P0 100% transient cliff-drop gate...")
            while True:
                if self._is_stopped():
                    return self._handle_user_stop()
                trans_settings = {
                    "coreClockOffsetMhz": best_core_offset,
                    "maxLockedClockMhz": target_cap_mhz,
                    "memClockOffsetMhz": 0,
                    "powerLimitWatts": target_pwr_w,
                    "powerLimitPct": target_pwr_pct,
                }
                ok_ap, err_ap = self._commit_with_guard("phase2_transient_gate", caps, trans_settings)
                if not ok_ap:
                    if not self._recover_from_failure("Phase2_TransientCliffGate", err_ap):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"Driver failed to recover during Phase 2 apply ({err_ap}).", "Phase2_TransientCliffGate")
                    if best_core_offset <= 0:
                        break
                    best_core_offset = max(0, best_core_offset - 15)
                    continue

                trans_res = self.stress.run_transient_cliff_gate(self.hw, dur["phase2Pulses"], base_tp_per_mhz, self._is_stopped)
                if self._is_stopped():
                    return self._handle_user_stop()

                if trans_res["passed"]:
                    best_core_metrics = dict(trans_res["metrics"])
                    self._record_step(
                        2,
                        "Phase2_TransientCliffGate",
                        trans_settings,
                        "PASS",
                        f"Transient Cliff Gate PASS ({trans_res.get('samplesCollected', 0)} pulses) at Core +{best_core_offset} MHz @ {best_core_metrics.get('voltageMv', 0):.0f} mV",
                        best_core_metrics,
                    )
                    break

                self._record_step(
                    2,
                    "Phase2_TransientCliffGate",
                    trans_settings,
                    "BACKOFF",
                    f"Transient failure at Core +{best_core_offset} MHz ({trans_res['failureReason']}) — backing off -15 MHz.",
                    trans_res.get("metrics"),
                )
                if not self._recover_from_failure("Phase2_TransientCliffGate", trans_res["failureReason"]):
                    if self._is_stopped():
                        return self._handle_user_stop()
                    return self._abort("Driver failed to recover during Phase 2 transient gate.", "Phase2_TransientCliffGate")
                if best_core_offset <= 0:
                    break
                best_core_offset = max(0, best_core_offset - 15)

            # =====================================================================
            # PHASE 3 — GDDR7 Memory Bandwidth-Knee Sweep (+250 MHz increments)
            # Sweeps at uncapped stock Core (apples-to-apples with Phase 0) and
            # confirms any dip/plateau across up to 3 spaced re-probes (900 ms apart).
            # =====================================================================
            self._update_progress(3, "Phase3_Gddr7BandwidthKnee", 68.0, "Phase 3/4: Sweeping GDDR7 memory (+250 MHz steps) for peak bandwidth knee...")
            mem_rng = caps.get("memOffsetRangeMhz")
            hw_max_mem = int(mem_rng[1]) if (isinstance(mem_rng, (list, tuple)) and len(mem_rng) == 2 and mem_rng[1] is not None) else 6000
            max_mem_limit = min(self.max_mem_sweep_offset_mhz, max(0, hw_max_mem))
            if crashed_mem_ceiling is not None:
                max_mem_limit = min(max_mem_limit, crashed_mem_ceiling)

            best_mem_offset = 0
            peak_vram_gbs = float(baseline.get("vramBandwidthGbs") or 0.0)
            plateau_streak = 0

            for mem_cand in range(250, max_mem_limit + 1, 250):
                if self._is_stopped():
                    return self._handle_user_stop()

                p3_pct = 68.0 + min(16.0, (float(mem_cand) / max(1.0, float(max_mem_limit))) * 16.0)
                self._update_progress(
                    3,
                    "Phase3_Gddr7BandwidthKnee",
                    p3_pct,
                    f"Phase 3/4: Testing GDDR7 +{mem_cand} MHz (peak so far {peak_vram_gbs:.1f} GB/s)...",
                )
                mem_settings = {
                    "coreClockOffsetMhz": 0,
                    "maxLockedClockMhz": None,
                    "memClockOffsetMhz": mem_cand,
                    "powerLimitWatts": caps.get("powerLimitDefaultWatts"),
                    "powerLimitPct": 100.0,
                }
                ok_ap, err_ap = self._commit_with_guard("phase3_gddr7_knee", caps, mem_settings)
                if not ok_ap:
                    self._record_step(3, "Phase3_Gddr7BandwidthKnee", mem_settings, "FAIL", f"Mem offset rejected: {err_ap}", None)
                    if not self._recover_from_failure("Phase3_Gddr7BandwidthKnee", err_ap):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"Driver failed to recover during Phase 3 apply ({err_ap}).", "Phase3_Gddr7BandwidthKnee")
                    break

                mem_res = self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], False, self._is_stopped)
                if self._is_stopped():
                    return self._handle_user_stop()
                if not mem_res["passed"]:
                    self._record_step(
                        3,
                        "Phase3_Gddr7BandwidthKnee",
                        mem_settings,
                        "FAIL",
                        f"GDDR7 +{mem_cand} MHz error ({mem_res['failureReason']}) — locking prior clean +{best_mem_offset} MHz.",
                        mem_res.get("metrics"),
                    )
                    if not self._recover_from_failure("Phase3_Gddr7BandwidthKnee", mem_res["failureReason"]):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"Driver failed to recover during Phase 3 GDDR7 sweep ({mem_res['failureReason']}).", "Phase3_Gddr7BandwidthKnee")
                    break

                cur_gbs = float(mem_res["metrics"].get("vramBandwidthGbs") or 0.0)
                gain_pct = (((cur_gbs - peak_vram_gbs) / peak_vram_gbs) * 100.0) if peak_vram_gbs > 0.1 else 0.0

                # Confirm >= 1.5% dip across up to 3 spaced re-probes (900 ms apart)
                if peak_vram_gbs > 0.1 and cur_gbs < peak_vram_gbs * 0.985:
                    confirmed_gbs = cur_gbs
                    last_m = mem_res["metrics"]
                    dip_recovered = False
                    dip_hard_failed = False
                    for _retry in range(3):
                        if not getattr(self.hw, "is_simulated", False):
                            time.sleep(0.9)
                        if self._is_stopped():
                            return self._handle_user_stop()
                        c_res = self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], False, self._is_stopped)
                        if self._is_stopped():
                            return self._handle_user_stop()
                        if not c_res["passed"]:
                            self._record_step(
                                3,
                                "Phase3_Gddr7BandwidthKnee",
                                mem_settings,
                                "FAIL",
                                f"GDDR7 +{mem_cand} MHz confirm error ({c_res['failureReason']}) — locking prior clean +{best_mem_offset} MHz.",
                                c_res.get("metrics"),
                            )
                            if not self._recover_from_failure("Phase3_Gddr7BandwidthKnee", c_res["failureReason"]):
                                if self._is_stopped():
                                    return self._handle_user_stop()
                                return self._abort(f"Driver failed to recover during Phase 3 confirm ({c_res['failureReason']}).", "Phase3_Gddr7BandwidthKnee")
                            dip_hard_failed = True
                            break
                        last_m = c_res["metrics"]
                        c_gbs = float(last_m.get("vramBandwidthGbs") or 0.0)
                        if c_gbs > confirmed_gbs:
                            confirmed_gbs = c_gbs
                        if c_gbs >= peak_vram_gbs * 0.985:
                            mem_res = c_res
                            cur_gbs = c_gbs
                            gain_pct = ((cur_gbs - peak_vram_gbs) / peak_vram_gbs) * 100.0
                            dip_recovered = True
                            break
                    if dip_hard_failed:
                        break
                    if not dip_recovered:
                        self._record_step(
                            3,
                            "Phase3_Gddr7BandwidthKnee",
                            mem_settings,
                            "KNEE_DETECTED",
                            (
                                f"GDDR7 ECC-retry bandwidth dip confirmed at +{mem_cand} MHz "
                                f"({confirmed_gbs:.1f} GB/s vs peak {peak_vram_gbs:.1f} GB/s · "
                                f"Core {last_m.get('coreClockMhz', 0)} / Mem {last_m.get('memClockMhz', 0)} MHz) — "
                                f"stopping at +{best_mem_offset} MHz knee."
                            ),
                            last_m,
                        )
                        break

                if cur_gbs > peak_vram_gbs * 1.0035:
                    peak_vram_gbs = cur_gbs
                    best_mem_offset = mem_cand
                    plateau_streak = 0
                    self._record_step(
                        3,
                        "Phase3_Gddr7BandwidthKnee",
                        mem_settings,
                        "PASS",
                        (
                            f"GDDR7 +{mem_cand} MHz PASS: {cur_gbs:.1f} GB/s ({gain_pct:+.1f}% vs prior peak · "
                            f"Core {mem_res['metrics'].get('coreClockMhz', 0)} / Mem {mem_res['metrics'].get('memClockMhz', 0)} MHz)"
                        ),
                        mem_res["metrics"],
                    )
                else:
                    plateau_streak += 1
                    if mem_cand >= 750 and plateau_streak >= 2:
                        plat_recovered = False
                        plat_hard_failed = False
                        for _retry in range(3):
                            if not getattr(self.hw, "is_simulated", False):
                                time.sleep(0.9)
                            if self._is_stopped():
                                return self._handle_user_stop()
                            cp_res = self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], False, self._is_stopped)
                            if self._is_stopped():
                                return self._handle_user_stop()
                            if not cp_res["passed"]:
                                self._record_step(
                                    3,
                                    "Phase3_Gddr7BandwidthKnee",
                                    mem_settings,
                                    "FAIL",
                                    f"GDDR7 +{mem_cand} MHz plateau confirm error ({cp_res['failureReason']}) — locking prior clean +{best_mem_offset} MHz.",
                                    cp_res.get("metrics"),
                                )
                                if not self._recover_from_failure("Phase3_Gddr7BandwidthKnee", cp_res["failureReason"]):
                                    if self._is_stopped():
                                        return self._handle_user_stop()
                                    return self._abort(f"Driver failed to recover during Phase 3 plateau confirm.", "Phase3_Gddr7BandwidthKnee")
                                plat_hard_failed = True
                                break
                            cp_gbs = float(cp_res["metrics"].get("vramBandwidthGbs") or 0.0)
                            if cp_gbs > cur_gbs:
                                cur_gbs = cp_gbs
                            if cp_gbs > peak_vram_gbs * 1.0035:
                                plat_gain = ((cp_gbs - peak_vram_gbs) / peak_vram_gbs) * 100.0 if peak_vram_gbs > 0.1 else 0.0
                                peak_vram_gbs = cp_gbs
                                best_mem_offset = mem_cand
                                plateau_streak = 0
                                self._record_step(
                                    3,
                                    "Phase3_Gddr7BandwidthKnee",
                                    mem_settings,
                                    "PASS",
                                    f"GDDR7 +{mem_cand} MHz PASS (settled re-probe): {peak_vram_gbs:.1f} GB/s ({plat_gain:+.1f}%)",
                                    cp_res["metrics"],
                                )
                                plat_recovered = True
                                break
                        if plat_hard_failed:
                            break
                        if plat_recovered:
                            continue
                    self._record_step(
                        3,
                        "Phase3_Gddr7BandwidthKnee",
                        mem_settings,
                        "PLATEAU",
                        f"GDDR7 +{mem_cand} MHz plateau: {cur_gbs:.1f} GB/s (peak {peak_vram_gbs:.1f} GB/s at +{best_mem_offset} MHz, streak {plateau_streak}/2)",
                        mem_res["metrics"],
                    )
                    if mem_cand >= 750 and plateau_streak >= 2:
                        break

            self._state["discovered"] = {
                "coreClockOffsetMhz": best_core_offset,
                "maxLockedClockMhz": target_cap_mhz,
                "memClockOffsetMhz": best_mem_offset,
                "powerLimitWatts": target_pwr_w,
                "powerLimitPct": target_pwr_pct,
                "targetVoltageMv": int(round(float(best_core_metrics["voltageMv"]))) if float(best_core_metrics.get("voltageMv") or 0.0) > 0 else None,
            }

            # =====================================================================
            # PHASE 4 — Safety Margin (-15 Core / -250 Mem), Combined Soak & A/B
            # =====================================================================
            final_core = max(0, best_core_offset + self.safety_margin_core_mhz)
            final_mem = max(0, best_mem_offset + self.safety_margin_mem_mhz)

            self._update_progress(
                4,
                "Phase4_CombinedSoakAndAB",
                86.0,
                f"Phase 4/4: Applying safety margin (Core +{final_core} MHz, Mem +{final_mem} MHz) & running combined 3D + Compute + RT + Transient soak...",
            )

            final_settings: Optional[Dict[str, Any]] = None
            final_tuned_metrics: Optional[Dict[str, Any]] = None
            soak_passed = False
            last_soak_failure = ""
            core_only_backoffs = 0

            for _soak_attempt in range(5):
                if self._is_stopped():
                    return self._handle_user_stop()

                final_settings = {
                    "coreClockOffsetMhz": final_core,
                    "maxLockedClockMhz": target_cap_mhz,
                    "memClockOffsetMhz": final_mem,
                    "powerLimitWatts": target_pwr_w,
                    "powerLimitPct": target_pwr_pct,
                    "targetVoltageMv": None,
                }

                # Release active GPU contexts cleanly before locking combined clocks in NVML
                self.stress.release_gpu_contexts()
                if not getattr(self.hw, "is_simulated", False):
                    time.sleep(0.05)

                ok_ap, err_ap = self._commit_with_guard("phase4_combined_soak", caps, final_settings)
                if not ok_ap:
                    last_soak_failure = f"Driver apply failed: {err_ap}"
                    if not self._recover_from_failure("Phase4_CombinedSoakAndAB", err_ap):
                        if self._is_stopped():
                            return self._handle_user_stop()
                        return self._abort(f"Driver failed to recover during Phase 4 apply ({err_ap}).", "Phase4_CombinedSoakAndAB")
                    if final_core == 0 and final_mem == 0:
                        break
                    final_core = max(0, final_core - 15)
                    final_mem = max(0, final_mem - 250)
                    continue

                # Spawn a clean post-apply stress worker context so CUDA/Vulkan init against final target state
                if not getattr(self.hw, "is_simulated", False):
                    self.stress.reset_contexts_after_fault()
                    ok_p4_init, err_p4_init = self.stress.initialize()
                    if not ok_p4_init:
                        last_soak_failure = f"Phase 4 worker context refresh failed: {err_p4_init}"
                        if not self._recover_from_failure("Phase4_CombinedSoakAndAB", last_soak_failure):
                            if self._is_stopped():
                                return self._handle_user_stop()
                            return self._abort(f"Driver failed to recover during Phase 4 worker refresh ({err_p4_init}).", "Phase4_CombinedSoakAndAB")
                        if final_core == 0 and final_mem == 0:
                            break
                        final_core = max(0, final_core - 15)
                        final_mem = max(0, final_mem - 250)
                        continue

                def _p4_progress(elap_ms: int, tot_ms: int, cur_m: Dict[str, Any]) -> None:
                    frac = min(1.0, float(elap_ms) / max(1.0, float(tot_ms)))
                    pct_now = 86.0 + frac * 8.0
                    self._update_progress(
                        4,
                        "Phase4_CombinedSoakAndAB",
                        pct_now,
                        (
                            f"Phase 4/4: Combined soak {elap_ms // 1000}s/{tot_ms // 1000}s "
                            f"(Core +{final_core} / Mem +{final_mem} MHz · {cur_m.get('powerWatts', 0):.0f} W · {cur_m.get('tempC', 0):.0f}°C)..."
                        ),
                    )

                soak_steady = self.stress.run_combined_stress(
                    self.hw, dur["phase4SoakMs"], base_tp_per_mhz, False, self._is_stopped, progress_cb=_p4_progress
                )
                if self._is_stopped():
                    return self._handle_user_stop()

                soak_trans = (
                    self.stress.run_transient_cliff_gate(self.hw, dur["phase4Pulses"], base_tp_per_mhz, self._is_stopped)
                    if soak_steady["passed"]
                    else soak_steady
                )
                if self._is_stopped():
                    return self._handle_user_stop()

                soak_vram = (
                    self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], False, self._is_stopped)
                    if (soak_steady["passed"] and soak_trans["passed"])
                    else soak_trans
                )
                if self._is_stopped():
                    return self._handle_user_stop()

                # Re-verify final GDDR7 measurement if a transient dip occurred (both checksum passes must succeed)
                if (
                    soak_steady["passed"]
                    and soak_trans["passed"]
                    and soak_vram["passed"]
                    and not getattr(self.hw, "is_simulated", False)
                    and final_mem > 0
                    and best_mem_offset > 0
                    and peak_vram_gbs > float(baseline.get("vramBandwidthGbs") or 0.0) + 5.0
                ):
                    base_bw = float(baseline.get("vramBandwidthGbs") or 0.0)
                    expected_floor = base_bw + ((peak_vram_gbs - base_bw) * (float(final_mem) / float(best_mem_offset)) * 0.65)
                    if float(soak_vram["metrics"].get("vramBandwidthGbs") or 0.0) < expected_floor:
                        time.sleep(1.0)
                        if self._is_stopped():
                            return self._handle_user_stop()
                        sv2 = self.stress.run_vram_bandwidth_check(self.hw, dur["phase3VramPasses"], False, self._is_stopped)
                        if self._is_stopped():
                            return self._handle_user_stop()
                        if not sv2["passed"]:
                            soak_vram = sv2
                        elif float(sv2["metrics"].get("vramBandwidthGbs") or 0.0) > float(soak_vram["metrics"].get("vramBandwidthGbs") or 0.0):
                            soak_vram = sv2

                ab_run: Optional[Dict[str, Any]] = None
                if soak_steady["passed"] and soak_trans["passed"] and soak_vram["passed"]:
                    self._update_progress(4, "Phase4_CombinedSoakAndAB", 95.0, "Phase 4/4: Running final Stock-vs-Tuned A/B validation...")
                    ab_run = self.stress.run_combined_stress(self.hw, dur["abVerifyMs"], base_tp_per_mhz, False, self._is_stopped)
                    if self._is_stopped():
                        return self._handle_user_stop()

                if soak_steady["passed"] and soak_trans["passed"] and soak_vram["passed"] and ab_run and ab_run["passed"]:
                    soak_passed = True
                    final_tuned_metrics = dict(ab_run["metrics"])
                    final_tuned_metrics["vramBandwidthGbs"] = float(soak_vram["metrics"].get("vramBandwidthGbs") or 0.0)
                    if float(final_tuned_metrics.get("voltageMv") or 0.0) > 0.0:
                        final_settings["targetVoltageMv"] = int(round(float(final_tuned_metrics["voltageMv"])))

                    self._record_step(
                        4,
                        "Phase4_CombinedSoakAndAB",
                        final_settings,
                        "PASS",
                        (
                            f"Combined Soak & A/B PASS: {final_tuned_metrics.get('coreClockMhz', 0)} MHz @ "
                            f"{final_tuned_metrics.get('voltageMv', 0):.0f} mV · {final_tuned_metrics.get('powerWatts', 0):.0f} W · "
                            f"{final_tuned_metrics.get('tempC', 0):.0f}°C · {final_tuned_metrics.get('vramBandwidthGbs', 0):.1f} GB/s"
                        ),
                        final_tuned_metrics,
                    )
                    break

                # Targeted Phase 4 backoff (commit 9542def parity: Core-only on pure non-TDR CUDA math/stretch!)
                failing = (
                    soak_steady if not soak_steady["passed"]
                    else (soak_trans if not soak_trans["passed"]
                          else (soak_vram if not soak_vram["passed"] else (ab_run or _empty_stress_result())))
                )
                fail_msg = str(failing.get("failureReason") or "Phase 4 validation failed")
                last_soak_failure = fail_msg

                vram_only_fail = soak_steady["passed"] and soak_trans["passed"] and not soak_vram["passed"]
                pure_core_math = (
                    (not vram_only_fail)
                    and (not failing.get("tdrDetected"))
                    and (not failing.get("xidDetected"))
                    and (failing.get("mathMismatchDetected") or failing.get("clockStretchDetected"))
                    and ("gddr7" not in fail_msg.lower())
                    and final_core > 0
                    and core_only_backoffs < 2
                )

                if vram_only_fail and final_mem > 0:
                    back_core, back_mem = False, True
                elif pure_core_math:
                    back_core, back_mem = True, False
                    core_only_backoffs += 1
                else:
                    back_core = final_core > 0
                    back_mem = final_mem > 0

                desc = (
                    "-15 MHz Core / -250 MHz Mem" if (back_core and back_mem)
                    else ("-15 MHz Core" if back_core else "-250 MHz Mem")
                )
                self._record_step(
                    4,
                    "Phase4_CombinedSoakAndAB",
                    final_settings,
                    "BACKOFF",
                    f"Phase 4 soak failure ({fail_msg}) — backing off {desc}.",
                    failing.get("metrics"),
                )
                if not self._recover_from_failure("Phase4_CombinedSoakAndAB", fail_msg):
                    if self._is_stopped():
                        return self._handle_user_stop()
                    return self._abort("Driver failed to recover during Phase 4 soak.", "Phase4_CombinedSoakAndAB")
                if final_core == 0 and final_mem == 0:
                    break
                if back_core:
                    final_core = max(0, final_core - 15)
                if back_mem:
                    final_mem = max(0, final_mem - 250)

            if not soak_passed or final_settings is None or final_tuned_metrics is None:
                return self._abort(
                    f"Phase 4 combined soak failed after safety backoffs: {last_soak_failure}",
                    "Phase4_CombinedSoakAndAB",
                )

            self._state["recommended"] = final_settings
            self._state["tuned"] = final_tuned_metrics
            self._state["delta"] = compute_gpu_delta_summary(baseline, final_tuned_metrics)
            delta = self._state["delta"]

            profile_label = f"{_shorten_gpu_name(caps.get('gpuName', ''))} {get_gpu_goal_display_name(self.goal_preset)} ({final_settings['coreClockOffsetMhz']:+d}MHz)"
            notes = (
                f"Automated 5-phase USB {get_gpu_goal_display_name(self.goal_preset)} ({self.tune_profile}) tune. "
                f"Delta: {delta['voltageDeltaMv']:+.1f} mV, {delta['powerDeltaWatts']:+.1f} W, "
                f"{delta['tempDeltaC']:+.1f}°C, {delta['perfDeltaPct']:+.2f}% perf, "
                f"{final_tuned_metrics.get('vramBandwidthGbs', 0):.1f} GB/s. Recoveries: {self._state['tdrRecoveryCount']}."
            )
            exp = export_uvgpu_profile(
                self.data_root,
                gpu_info=caps,
                name=profile_label,
                core_clock_offset_mhz=final_settings["coreClockOffsetMhz"],
                max_locked_clock_mhz=final_settings["maxLockedClockMhz"],
                target_voltage_mv=final_settings["targetVoltageMv"],
                mem_clock_offset_mhz=final_settings["memClockOffsetMhz"],
                power_limit_watts=final_settings["powerLimitWatts"],
                power_limit_pct=final_settings["powerLimitPct"],
                method=str(caps.get("method") or "nvml_clock_offset_v1_locked_cap"),
                notes=notes,
                goal_preset=self.goal_preset,
                safety_margin_core_mhz=self.safety_margin_core_mhz,
                safety_margin_mem_mhz=self.safety_margin_mem_mhz,
                baseline_metrics=baseline,
                tuned_metrics=final_tuned_metrics,
            )
            self._state["activeProfileId"] = exp["profile"]["id"]
            self._state["activeProfileName"] = exp["profile"]["name"]
            self._state["activeProfileFilename"] = exp["filename"]
            self._state["activeProfilePath"] = exp["path"]

            clear_gpu_precommit_guard(self.data_root, "Phase 4 combined soak & A/B verified stable.")
            self._state["status"] = "COMPLETED"
            self._state["completedUtc"] = utc_now_iso()
            self._state["reportPath"] = _write_gpu_markdown_report(self.data_root, self._state)
            done_lbl = (
                f"Complete — Core {final_settings['coreClockOffsetMhz']:+d} MHz · Cap {cap_disp} · "
                f"Mem {final_settings['memClockOffsetMhz']:+d} MHz · {delta['powerDeltaWatts']:+.1f} W · "
                f"{delta['perfDeltaPct']:+.1f}% Perf · {final_tuned_metrics.get('vramBandwidthGbs', 0):.1f} GB/s"
            )
            self._update_progress(4, "Phase4_CombinedSoakAndAB", 100.0, done_lbl)
            append_gpu_orchestrator_log(self.data_root, "COMPLETED", done_lbl)
            self._emit_live_heartbeat(
                active=False,
                op_name="completed",
                snap={
                    "currentCoreClockMhz": final_tuned_metrics.get("coreClockMhz"),
                    "currentMemClockMhz": final_tuned_metrics.get("memClockMhz"),
                    "powerDrawWatts": final_tuned_metrics.get("powerWatts"),
                    "powerLimitWatts": final_settings.get("powerLimitWatts"),
                    "tempC": final_tuned_metrics.get("tempC"),
                    "fanSpeedPct": final_tuned_metrics.get("fanPct"),
                    "pstate": final_tuned_metrics.get("pstate", 0),
                },
                last_result={
                    "ok": True,
                    "status": "COMPLETED",
                    "profileFilename": exp["filename"],
                    "recommended": final_settings,
                    "delta": delta,
                },
            )
            return self._state
        except Exception as exc:
            return self._abort(str(exc), self._state.get("currentPhase", "Unknown"))
        finally:
            if not self._live_finished:
                try:
                    self._emit_live_heartbeat(active=False, op_name="exited")
                except Exception:
                    pass
            try:
                self.stress.close()
            except Exception:
                pass


# ============================================================================
# Live Backend Auto-Resolver & Standalone Stress Operation Runner
# ============================================================================

def resolve_live_gpu_backend(device_index: int = 0, simulate: bool = False) -> Tuple[Any, str]:
    if simulate:
        return SimulatedGpuBackend(), "simulated"
    nv = NvmlGpuBackend(device_index=device_index)
    ok_nv, _err_nv = nv.load_and_init()
    if ok_nv:
        snap = nv.probe_device(device_index)
        if snap.get("ok") and snap.get("vfUndervoltSupported"):
            return nv, "nvidia_nvml"
        nv.shutdown()
    for g in enumerate_pci_gpus():
        if g.get("gpuVendor") == "AMD" and g.get("activeDriver") == "amdgpu":
            ab = AmdGpuBackend(g["sysfsPath"], gpu_meta=g)
            if ab.probe_capabilities().get("vfUndervoltSupported"):
                return ab, "amdgpu_sysfs"
    return nv, "probe_only"


def run_standalone_gpu_stress(
    op: str,
    gpustress_bin: str = DEFAULT_GPUSTRESS_BIN,
    device_index: int = 0,
    duration_ms: int = 5000,
    pulses: int = 8,
    passes: int = 12,
    simulate: bool = False,
    data_root: str = "",
    tmp_dir: str = "/tmp",
) -> Dict[str, Any]:
    """Run a single targeted GPU stress operation (combined / transient / vram / probe) and return JSON summary.
    When data_root is provided, streams 0.8s live telemetry snapshots to RAM /tmp so TUI & Phone Web UI tick live."""
    t_start = time.monotonic()
    op_clean = str(op or "combined").lower().strip()
    op_labels = {
        "combined": "Standalone 3D + CUDA/Tensor + RT Stress",
        "transient": "Standalone P8 <-> P0 Transient Cliff Gate",
        "vram": "Standalone GDDR7 Bandwidth & Checksum Check",
        "probe": "Probing GPU & CUDA/Vulkan Stress Engines",
    }
    stage_lbl = op_labels.get(op_clean, f"Running GPU stress ({op_clean})")
    step_target = (
        round(max(1, int(duration_ms)) / 1000.0, 1) if op_clean == "combined"
        else (round(max(4, int(pulses)) * 0.9, 1) if op_clean == "transient"
              else (round(max(4, int(passes)) * 0.35, 1) if op_clean == "vram" else 2.0))
    )

    if data_root:
        write_gpu_live_heartbeat(
            data_root,
            {
                "active": True,
                "mode": "standalone_stress",
                "op": op_clean,
                "phaseIndex": 0,
                "currentPhase": f"Standalone_{op_clean}",
                "percentComplete": 5.0,
                "stageLabel": f"Initializing {stage_lbl}...",
                "stepElapsedSec": 0.0,
                "stepTargetSec": step_target,
                "runElapsedSec": 0.0,
            },
            tmp_dir=tmp_dir,
        )

    hw, kind = resolve_live_gpu_backend(device_index=device_index, simulate=simulate)
    live_cb = (lambda p: write_gpu_live_heartbeat(data_root, p, tmp_dir=tmp_dir)) if data_root else None
    client = (
        SimulatedGpuStressClient(hw)
        if (simulate and not os.path.isfile(gpustress_bin))
        else OutOfProcessGpuStressClient(
            gpustress_bin=gpustress_bin,
            device_index=device_index,
            simulate=simulate,
            live_cb=live_cb,
        )
    )
    if live_cb is not None and hasattr(client, "set_live_callback"):
        client.set_live_callback(live_cb)
    if hasattr(client, "set_live_context"):
        client.set_live_context(
            mode="standalone_stress",
            op=op_clean,
            phaseIndex=0,
            currentPhase=f"Standalone_{op_clean}",
            percentComplete=10.0,
            stageLabel=stage_lbl,
            runStartMono=t_start,
            coreOffsetMhz=0,
            memOffsetMhz=0,
            maxLockedClockMhz=None,
        )

    final_out: Dict[str, Any] = {"ok": False, "op": op_clean, "backend": kind}
    try:
        if op_clean == "probe":
            caps = hw.probe_capabilities()
            ok_init, err_init = client.initialize()
            final_out = {
                "ok": ok_init,
                "backend": kind,
                "hardware": caps,
                "tensorActive": getattr(client, "tensor_active", simulate),
                "rtCoresActive": getattr(client, "rt_active", simulate),
                "vulkan3dActive": getattr(client, "vulkan3d_active", simulate),
                "error": err_init,
            }
            return final_out

        caps_pre = hw.probe_capabilities() if hasattr(hw, "probe_capabilities") else {}
        if data_root and isinstance(caps_pre, dict) and caps_pre.get("detected"):
            write_gpu_live_heartbeat(
                data_root,
                {
                    "active": True,
                    "mode": "standalone_stress",
                    "op": op_clean,
                    "phaseIndex": 0,
                    "currentPhase": f"Standalone_{op_clean}",
                    "percentComplete": 10.0,
                    "stageLabel": f"Warming CUDA/Vulkan context for {stage_lbl}...",
                    "stepElapsedSec": 0.0,
                    "stepTargetSec": step_target,
                    "runElapsedSec": round(max(0.0, time.monotonic() - t_start), 1),
                    "coreClockMhz": caps_pre.get("currentCoreClockMhz"),
                    "memClockMhz": caps_pre.get("currentMemClockMhz"),
                    "powerWatts": caps_pre.get("powerDrawWatts"),
                    "powerLimitWatts": caps_pre.get("powerLimitWatts") or caps_pre.get("powerLimitDefaultWatts"),
                    "tempC": caps_pre.get("tempC"),
                    "fanPct": caps_pre.get("fanSpeedPct"),
                    "pstate": caps_pre.get("pstate"),
                    "gpuUtilPct": caps_pre.get("gpuUtilizationPct"),
                    "memUtilPct": caps_pre.get("memUtilizationPct"),
                    "coreOffsetMhz": int(caps_pre.get("coreClockOffsetMhz") or 0),
                    "memOffsetMhz": int(caps_pre.get("memClockOffsetMhz") or 0),
                    "maxLockedClockMhz": None,
                },
                tmp_dir=tmp_dir,
            )

        ok_init, err_init = client.initialize()
        if not ok_init:
            final_out = {"ok": False, "op": op_clean, "backend": kind, "error": err_init}
            return final_out
        if op_clean == "combined":
            res = client.run_combined_stress(hw, duration_ms, 0.0, True)
        elif op_clean == "transient":
            res = client.run_transient_cliff_gate(hw, pulses, 0.0)
        elif op_clean == "vram":
            res = client.run_vram_bandwidth_check(hw, passes, True)
        else:
            final_out = {"ok": False, "op": op_clean, "error": f"Unknown GPU stress op: {op_clean}"}
            return final_out
        final_out = {"ok": bool(res.get("passed")), "op": op_clean, "backend": kind, "result": res}
        return final_out
    finally:
        if data_root:
            r_obj = final_out.get("result") if isinstance(final_out.get("result"), dict) else {}
            r_met = r_obj.get("metrics") if isinstance(r_obj.get("metrics"), dict) else {}
            write_gpu_live_heartbeat(
                data_root,
                {
                    "active": False,
                    "mode": "standalone_stress",
                    "op": op_clean,
                    "phaseIndex": 0,
                    "currentPhase": f"Standalone_{op_clean}",
                    "percentComplete": 100.0 if final_out.get("ok") else 0.0,
                    "stageLabel": f"{stage_lbl}: {'PASS' if final_out.get('ok') else 'FAILED'}",
                    "stepElapsedSec": round(max(0.0, time.monotonic() - t_start), 1),
                    "stepTargetSec": step_target,
                    "runElapsedSec": round(max(0.0, time.monotonic() - t_start), 1),
                    "coreClockMhz": r_met.get("coreClockMhz"),
                    "memClockMhz": r_met.get("memClockMhz"),
                    "powerWatts": r_met.get("powerWatts"),
                    "tempC": r_met.get("tempC"),
                    "fanPct": r_met.get("fanPct"),
                    "pstate": r_met.get("pstate"),
                    "lastResult": {
                        "ok": bool(final_out.get("ok")),
                        "op": op_clean,
                        "metrics": r_met,
                        "rtMraysPerSec": r_obj.get("rtMraysPerSec", 0.0),
                        "failureReason": r_obj.get("failureReason") or final_out.get("error") or "",
                    },
                },
                tmp_dir=tmp_dir,
            )
        client.close()
        if hasattr(hw, "shutdown"):
            try:
                hw.shutdown()
            except Exception:
                pass


def main() -> int:
    parser = argparse.ArgumentParser(description="Undervolty USB — Automated 5-Phase GPU Undervolt Finder")
    parser.add_argument("--data-root", default="/mnt/usb/undervolty")
    parser.add_argument("--gpustress", default=DEFAULT_GPUSTRESS_BIN)
    parser.add_argument("--device-index", type=int, default=0)
    parser.add_argument("--preset", default="SweetSpot", help="SweetSpot | Quiet | MaxFps")
    parser.add_argument("--profile", default="Standard", help="Quick | Standard | Overnight | SelfTest")
    parser.add_argument("--safety-core-mhz", type=int, default=-15)
    parser.add_argument("--safety-mem-mhz", type=int, default=-250)
    parser.add_argument("--max-core-offset", type=int, default=660)
    parser.add_argument("--max-mem-offset", type=int, default=6000)
    parser.add_argument("--stress-op", default="", help="Standalone stress op: combined | transient | vram | probe")
    parser.add_argument("--duration-ms", type=int, default=5000)
    parser.add_argument("--pulses", type=int, default=8)
    parser.add_argument("--passes", type=int, default=12)
    parser.add_argument("--reset-stock", action="store_true")
    parser.add_argument("--simulate", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    pin_to_housekeeping_cpu()

    if args.reset_stock:
        hw, _kind = resolve_live_gpu_backend(device_index=args.device_index, simulate=args.simulate)
        ok_r, err_r = hw.reset_to_stock()
        clear_gpu_precommit_guard(args.data_root, "Manual GPU reset to stock.")
        if hasattr(hw, "shutdown"):
            hw.shutdown()
        out = {"ok": ok_r, "error": err_r}
        if args.json:
            print(json.dumps(out))
        return 0 if ok_r else 1

    if args.stress_op:
        res = run_standalone_gpu_stress(
            op=args.stress_op.lower().strip(),
            gpustress_bin=args.gpustress,
            device_index=args.device_index,
            duration_ms=args.duration_ms,
            pulses=args.pulses,
            passes=args.passes,
            simulate=args.simulate,
            data_root=args.data_root,
        )
        print(json.dumps(res))
        return 0 if res.get("ok") else 1

    if is_orchestrator_running(args.data_root):
        msg = "CPU tuning run is currently active; pause or complete CPU tuning before launching GPU Finder."
        if args.json:
            print(json.dumps({"ok": False, "error": "CPU_RUN_ACTIVE", "message": msg}))
        else:
            print(f"[undervolty-gpu] {msg}", file=sys.stderr)
        return 2

    lock = GpuOrchestratorLock(args.data_root)
    if not lock.acquire():
        msg = "GPU Undervolt Finder is already running."
        if args.json:
            print(json.dumps({"ok": False, "error": "GPU_RUN_ACTIVE", "message": msg}))
        else:
            print(f"[undervolty-gpu] {msg}", file=sys.stderr)
        return 2

    # Immediately persist initial RUNNING state + RAM live heartbeat BEFORE NVML / CUDA / Vulkan init
    init_state = write_initial_starting_gpu_state(
        args.data_root,
        goal_preset=args.preset,
        tune_profile=args.profile,
        safety_margin_core_mhz=args.safety_core_mhz,
        safety_margin_mem_mhz=args.safety_mem_mhz,
        is_simulated=args.simulate,
    )

    hw = None
    try:
        hw, _kind = resolve_live_gpu_backend(device_index=args.device_index, simulate=args.simulate)
        stress = (
            SimulatedGpuStressClient(hw)
            if args.simulate
            else OutOfProcessGpuStressClient(
                gpustress_bin=args.gpustress,
                device_index=args.device_index,
                stop_flag_path=get_gpu_stop_flag_path(args.data_root),
                simulate=False,
            )
        )
        orch = GpuUndervoltOrchestrator(
            data_root=args.data_root,
            hw_backend=hw,
            stress_client=stress,
            goal_preset=args.preset,
            tune_profile=args.profile,
            safety_margin_core_mhz=args.safety_core_mhz,
            safety_margin_mem_mhz=args.safety_mem_mhz,
            max_core_sweep_offset_mhz=args.max_core_offset,
            max_mem_sweep_offset_mhz=args.max_mem_offset,
        )
        final_state = orch.run()
        if args.json:
            print(json.dumps(final_state))
        return 0 if final_state.get("status") == "COMPLETED" else 1
    except Exception as exc:
        err_msg = f"Unexpected GPU orchestrator crash during startup: {exc}"
        init_state["status"] = "ABORTED"
        init_state["abortReason"] = err_msg
        init_state["stageLabel"] = err_msg
        save_gpu_state(args.data_root, init_state)
        write_gpu_live_heartbeat(
            args.data_root,
            {
                "active": False,
                "mode": "finder",
                "op": "aborted",
                "phaseIndex": 0,
                "currentPhase": "PreFlight",
                "percentComplete": 0.0,
                "stageLabel": err_msg,
                "lastResult": {"ok": False, "status": "ABORTED", "failureReason": err_msg},
            },
        )
        append_gpu_orchestrator_log(args.data_root, "ABORTED", err_msg)
        if args.json:
            print(json.dumps(init_state))
        else:
            print(f"[undervolty-gpu] {err_msg}", file=sys.stderr)
        return 1
    finally:
        if hw is not None and hasattr(hw, "shutdown"):
            try:
                hw.shutdown()
            except Exception:
                pass
        lock.release()


if __name__ == "__main__":
    sys.exit(main())

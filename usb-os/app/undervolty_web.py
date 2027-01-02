#!/usr/bin/env python3
"""Undervolty USB — Live Mobile LAN/Wi-Fi Control Center & SSR BIOS Pocket Guide.

Runs pinned to housekeeping CPU (0) so phone polling introduces ZERO OS jitter
on isolated test cores. Serves port 8484 with CSP, X-Frame-Options: DENY,
CSRF token validation, live telemetry/matrix, 1-click profile downloads,
UV1 offline transfer code, opt-in Cloud Transfer Code upload, and Reboot-to-UEFI-BIOS.
"""

from __future__ import annotations

import argparse
import html
import http.server
import json
import os
import re
import secrets
import shutil
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
from typing import Any, Dict, Optional

from undervolty_gpu import (
    DEFAULT_GPUSTRESS_BIN,
    export_uvgpu_profile,
    list_saved_uvgpu_profiles,
    normalize_gpu_goal_preset,
    probe_usb_gpu_status,
)
from undervolty_gpu_orchestrator import (
    clear_gpu_precommit_guard,
    clear_gpu_stop,
    is_gpu_orchestrator_running,
    load_gpu_precommit_guard,
    load_gpu_state,
    read_gpu_live_heartbeat,
    reconcile_gpu_state,
    request_gpu_stop,
    resolve_live_gpu_backend,
    run_standalone_gpu_stress,
)
from undervolty_net import get_primary_lan_ip, list_ipv4_addresses
from undervolty_platform import (
    HardwareBackend,
    check_uefi_bios_reboot_supported,
    clear_control_commands,
    get_kernel_lockdown_mode,
    is_orchestrator_running,
    pin_to_housekeeping_cpu,
    read_auto_resume_status,
    read_bench_ab_status,
    read_hwmon_telemetry,
    reboot_system,
    reboot_to_uefi_bios,
    write_control_command,
)
from undervolty_orchestrator import (
    format_estimate_badge,
    get_all_usb_profile_estimates,
)
from undervolty_qr import build_bios_cheat_url, encode_qr, render_svg
from undervolty_transfer import (
    DEFAULT_TELEMETRY_ENDPOINT,
    build_preflight_advisor,
    build_uvprofile_object,
    can_run_ab_benchmark,
    compute_ab_summary,
    compute_silicon_lottery_estimate,
    export_all_usb_artifacts,
    format_elapsed_human,
    get_telemetry_consent,
    get_vendor_bios_guide,
    load_state_resilient,
    resolve_state_elapsed_seconds,
    save_state_dual_fsync,
    scan_matching_usb_profiles,
    set_telemetry_consent,
    should_show_preflight_wizard,
    submit_anonymous_telemetry,
    summarize_crash_counts,
    upload_cloud_transfer_code,
    utc_now_iso,
)


class ControlCenterContext:
    def __init__(self, data_root: str, hwctl_bin: str = "/usr/local/bin/uv-hwctl",
                 orchestrator_script: str = "/opt/undervolty/app/undervolty_orchestrator.py",
                 simulate: bool = False,
                 telemetry_endpoint_url: str = "",
                 pci_root: str = "/sys/bus/pci/devices",
                 gpu_orchestrator_script: str = "",
                 gpustress_bin: str = DEFAULT_GPUSTRESS_BIN) -> None:
        self.data_root = os.path.abspath(data_root)
        self.hwctl_bin = hwctl_bin
        self.orchestrator_script = orchestrator_script
        self.gpu_orchestrator_script = gpu_orchestrator_script or os.path.join(
            os.path.dirname(os.path.abspath(__file__)), "undervolty_gpu_orchestrator.py"
        )
        self.gpustress_bin = gpustress_bin
        self.simulate = simulate
        self.telemetry_endpoint_url = str(telemetry_endpoint_url or "").strip()
        self.pci_root = pci_root
        self.csrf_token = secrets.token_hex(24)
        self.lock = threading.Lock()
        self.runner_proc: Optional[subprocess.Popen] = None
        self.gpu_runner_proc: Optional[subprocess.Popen] = None
        self.backend = HardwareBackend(hwctl_bin=hwctl_bin) if (not simulate and os.path.exists(hwctl_bin)) else None
        self._hw_cache: Optional[Dict[str, Any]] = None
        self._gpu_cache: Optional[Dict[str, Any]] = None
        self._gpu_stress_probed: bool = False
        self._gpu_stress_inflight: bool = False
        self._tel_cache: Dict[str, Any] = {}
        self._tel_cache_ts: float = 0.0
        self._auto_sync_last_key: str = ""
        self._auto_sync_last_ts: float = 0.0
        self._auto_sync_inflight: bool = False

    def is_gpu_finder_alive(self) -> bool:
        return (
            (self.gpu_runner_proc is not None and self.gpu_runner_proc.poll() is None)
            or is_gpu_orchestrator_running(self.data_root)
        )

    def is_gpu_runner_alive(self) -> bool:
        return self._gpu_stress_inflight or self.is_gpu_finder_alive()

    def _wait_for_gpu_runner_stop(self, timeout_sec: float = 2.0) -> None:
        deadline = time.monotonic() + max(0.2, float(timeout_sec))
        while time.monotonic() < deadline:
            if not self.is_gpu_finder_alive():
                return
            time.sleep(0.1)

    def get_gpu_status(self, force_refresh: bool = False) -> Dict[str, Any]:
        stress_inflight = bool(self._gpu_stress_inflight)
        gpu_finder_alive = self.is_gpu_finder_alive()
        gpu_alive = stress_inflight or gpu_finder_alive
        need_post_skip_refresh = bool(
            not gpu_alive
            and isinstance(self._gpu_cache, dict)
            and self._gpu_cache.get("nvmlSkipped")
        )
        if (force_refresh and not gpu_alive) or need_post_skip_refresh or self._gpu_cache is None:
            want_stress_probe = bool((force_refresh or need_post_skip_refresh) and not gpu_alive)
            self._gpu_cache = probe_usb_gpu_status(
                data_root=self.data_root,
                pci_root=self.pci_root,
                gpustress_bin=self.gpustress_bin,
                probe_stress=want_stress_probe,
                skip_nvml=gpu_alive,
                simulate=self.simulate,
            )
            if want_stress_probe:
                self._gpu_stress_probed = True
        out = dict(self._gpu_cache)
        out["savedGpuProfiles"] = list_saved_uvgpu_profiles(self.data_root)
        out["gpuRunnerAlive"] = gpu_alive
        out["gpuFinderAlive"] = gpu_finder_alive
        out["gpuStressInFlight"] = stress_inflight
        raw_gst = load_gpu_state(self.data_root)
        out["gpuDiscoveryState"] = reconcile_gpu_state(self.data_root, raw_gst, gpu_finder_alive)
        out["gpuPreCommitGuard"] = load_gpu_precommit_guard(self.data_root)

        gpu_live = read_gpu_live_heartbeat(self.data_root)
        out["gpuLive"] = gpu_live
        if isinstance(gpu_live, dict) and isinstance(out.get("primaryGpu"), dict):
            has_live_metrics = bool(
                gpu_live.get("active")
                or gpu_live.get("coreClockMhz") is not None
                or gpu_live.get("powerWatts") is not None
                or gpu_live.get("tempC") is not None
            )
            if has_live_metrics:
                pg_copy = dict(out["primaryGpu"])
                lt_copy = dict(pg_copy.get("liveTelemetry") or {})
                live_map = (
                    ("coreClockMhz", "coreClockMhz"),
                    ("memClockMhz", "memClockMhz"),
                    ("powerWatts", "powerDrawWatts"),
                    ("powerLimitWatts", "powerLimitWatts"),
                    ("tempC", "tempC"),
                    ("fanPct", "fanSpeedPct"),
                    ("pstate", "pstate"),
                    ("gpuUtilPct", "gpuUtilizationPct"),
                    ("memUtilPct", "memUtilizationPct"),
                    ("coreOffsetMhz", "coreClockOffsetMhz"),
                    ("memOffsetMhz", "memClockOffsetMhz"),
                    ("maxLockedClockMhz", "maxLockedClockMhz"),
                )
                for src_k, dst_k in live_map:
                    if gpu_live.get(src_k) is not None:
                        lt_copy[dst_k] = gpu_live[src_k]
                pg_copy["liveTelemetry"] = lt_copy
                out["primaryGpu"] = pg_copy
        return out

    def _maybe_trigger_wifi_auto_sync(self, st: Optional[Dict[str, Any]], lan_ip: str, consent: Dict[str, Any]) -> None:
        if not st or str(st.get("status") or "") != "COMPLETED":
            return
        if bool(st.get("simulated", False)) or not consent.get("optedIn"):
            return
        if not lan_ip and not self.telemetry_endpoint_url:
            return
        lot = st.get("siliconLottery") if isinstance(st.get("siliconLottery"), dict) else {}
        if str(lot.get("source") or "") == "live-d1-cohort" and lot.get("telemetrySyncedUtc"):
            return
        run_key = f"{st.get('completedUtc') or ''}|{st.get('profileName') or ''}"
        now_m = time.monotonic()
        with self.lock:
            if self._auto_sync_inflight:
                return
            if self._auto_sync_last_key == run_key and (now_m - self._auto_sync_last_ts) < 60.0:
                return
            self._auto_sync_inflight = True
            self._auto_sync_last_key = run_key
            self._auto_sync_last_ts = now_m

        def _bg_sync() -> None:
            try:
                cur = self.read_state()
                if cur and str(cur.get("status") or "") == "COMPLETED" and not cur.get("simulated"):
                    submit_anonymous_telemetry(
                        cur,
                        self.data_root,
                        endpoint_url=(self.telemetry_endpoint_url or DEFAULT_TELEMETRY_ENDPOINT),
                        persist_exports=True,
                    )
            except Exception:
                pass
            finally:
                with self.lock:
                    self._auto_sync_inflight = False

        threading.Thread(target=_bg_sync, daemon=True).start()

    def read_state(self) -> Optional[Dict[str, Any]]:
        return load_state_resilient(self.data_root, repair=False)

    def get_status_payload(self) -> Dict[str, Any]:
        st = self.read_state()
        hw = self._hw_cache
        if hw is None and self.backend is not None:
            try:
                hw = self.backend.info()
                if hw.get("ok"):
                    self._hw_cache = hw
            except Exception:
                hw = None

        runner_alive = (
            (self.runner_proc is not None and self.runner_proc.poll() is None)
            or is_orchestrator_running(self.data_root)
        )

        tel: Dict[str, Any] = {}
        now_mono = time.monotonic()
        if runner_alive:
            hwm_tel = read_hwmon_telemetry(fallback_smca_events=int(self._tel_cache.get("smcaEvents") or 0))
            if hwm_tel is not None:
                tel = hwm_tel
                self._tel_cache = tel
                self._tel_cache_ts = now_mono
            elif self.backend is not None:
                if (now_mono - self._tel_cache_ts) < 2.0 and self._tel_cache:
                    tel = self._tel_cache
                else:
                    try:
                        tel = self.backend.telemetry()
                        self._tel_cache = tel
                        self._tel_cache_ts = now_mono
                    except Exception:
                        tel = self._tel_cache
            else:
                tel = self._tel_cache
        elif self.backend is not None:
            if (now_mono - self._tel_cache_ts) < 1.0 and self._tel_cache:
                tel = self._tel_cache
            else:
                try:
                    tel = self.backend.telemetry()
                    self._tel_cache = tel
                    self._tel_cache_ts = now_mono
                except Exception:
                    tel = self._tel_cache

        addrs = list_ipv4_addresses()
        lan_ip = ""
        for _iface, _ip in addrs:
            if not _ip.startswith("169.254."):
                lan_ip = _ip
                break
        if not lan_ip and addrs:
            lan_ip = addrs[0][1]

        auto_resume = read_auto_resume_status(self.data_root)
        bench_ab = read_bench_ab_status(self.data_root)
        can_ab, ab_block_reason = can_run_ab_benchmark(st)
        ab_summary = (
            compute_ab_summary(st)
            if (st and not str(st.get("status", "")).startswith("ABORTED"))
            else None
        )
        usb_writable = bool(os.path.isdir(self.data_root) and os.access(self.data_root, os.W_OK))
        exports = (st or {}).get("exports") or {}
        hw_obj = (st or {}).get("hardware") or (hw or {}).get("cpu") or {}
        bios_guide = get_vendor_bios_guide(
            str(hw_obj.get("mbVendor") or ""),
            str(hw_obj.get("mbName") or ""),
        )
        phys_cores = int(
            hw_obj.get("physicalCores")
            or ((hw or {}).get("topology") or {}).get("physicalCores")
            or len((st or {}).get("cores") or {})
            or 8
        )
        cs_sup = bool(
            ((hw_obj.get("curveShaper") or (hw or {}).get("curveShaper") or {}).get("supported", True))
        )
        prof_estimates = get_all_usb_profile_estimates(phys_cores, curve_shaper_supported=cs_sup)
        crash_summary = summarize_crash_counts(st)
        is_running_state = bool(runner_alive or (st and st.get("status") == "RUNNING"))
        elapsed_s = resolve_state_elapsed_seconds(st, live_running=is_running_state)
        prog_obj = (st or {}).get("progress") or {}
        rem_min = prog_obj.get("estimatedRemainingMin")
        eta_txt = str(prog_obj.get("etaText") or "")
        if st and st.get("status") == "COMPLETED":
            rem_min = 0.0
            eta_txt = "Completed"
        elif st and str(st.get("status", "")).startswith("ABORTED"):
            rem_min = 0.0
            eta_txt = "Aborted"
        elif not eta_txt and rem_min is not None and float(rem_min) > 0.0:
            eta_txt = format_estimate_badge(float(rem_min))
        live_plat = (hw or {}).get("platform")
        state_plat = ((st or {}).get("hardware") or {}).get("platform")
        plat_merged = dict(live_plat) if isinstance(live_plat, dict) else {}
        if isinstance(state_plat, dict):
            st_status_p = str((st or {}).get("status") or "")
            boot_immutable = {"nohzFullCpus", "isolatedCpus", "scalingDriver"}
            for k, v in state_plat.items():
                if k in boot_immutable:
                    if (not isinstance(live_plat, dict)) or (k not in live_plat):
                        if v is not None:
                            plat_merged[k] = v
                    continue
                if v is None or v == "":
                    continue
                if k == "cppcBoostUnlocked":
                    if bool(v) and st_status_p in ("RUNNING", "PAUSED", "COMPLETED"):
                        plat_merged[k] = True
                elif st_status_p in ("RUNNING", "PAUSED") or not plat_merged.get(k):
                    plat_merged[k] = v
        lockdown_mode = get_kernel_lockdown_mode()
        smu_present = bool(os.path.exists("/dev/undervolty_smu") or self.simulate)
        telemetry_consent = get_telemetry_consent(self.data_root)
        live_bclk = float((st or {}).get("bclkMhz") or hw_obj.get("bclkMhz") or 100.0)
        matching_profiles = scan_matching_usb_profiles(
            self.data_root,
            hw_info=(hw or hw_obj),
            live_bclk_mhz=live_bclk,
        )
        preflight = build_preflight_advisor(
            hw or hw_obj,
            data_root=self.data_root,
            saved_profiles=matching_profiles,
            telemetry_consent=telemetry_consent,
        )
        show_preflight = should_show_preflight_wizard(
            st,
            auto_resume=auto_resume,
            data_root=self.data_root,
            kernel_lockdown=lockdown_mode,
            smu_present=smu_present,
            usb_writable=usb_writable,
        ) and (not runner_alive)
        self._maybe_trigger_wifi_auto_sync(st, lan_ip, telemetry_consent)
        gpu_status = self.get_gpu_status(force_refresh=False)
        silicon_lottery = (st or {}).get("siliconLottery") if isinstance((st or {}).get("siliconLottery"), dict) else None
        if st and st.get("status") == "COMPLETED" and (not silicon_lottery or not silicon_lottery.get("tier")):
            silicon_lottery = compute_silicon_lottery_estimate(st)
        return {
            "ok": True,
            "timestampUtc": utc_now_iso(),
            "appliance": "Undervolty-USB",
            "csrfToken": self.csrf_token,
            "lanIp": lan_ip,
            "interfaces": [{"iface": i, "ip": ip} for i, ip in addrs],
            "runnerAlive": runner_alive,
            "autoResume": auto_resume,
            "benchAb": bench_ab,
            "canRunBenchAb": bool(can_ab and not runner_alive),
            "benchAbBlockedReason": ("A tuning run or benchmark is currently active." if runner_alive else ab_block_reason),
            "abSummary": ab_summary,
            "usbWritable": usb_writable,
            "uefiBiosRebootSupported": check_uefi_bios_reboot_supported(),
            "nvmeMountedCount": self._count_mounted_nvme(),
            "kernelLockdown": lockdown_mode,
            "smuDevicePresent": smu_present,
            "telemetry": tel,
            "telemetryConsent": telemetry_consent,
            "siliconLottery": silicon_lottery,
            "preflight": preflight,
            "showPreflightWizard": show_preflight,
            "matchingProfiles": matching_profiles,
            "gpuStatus": gpu_status,
            "hardware": hw_obj,
            "platform": plat_merged,
            "physicalCores": phys_cores,
            "profileEstimates": prof_estimates,
            "crashSummary": crash_summary,
            "runTiming": {
                "elapsedSeconds": elapsed_s,
                "elapsedText": format_elapsed_human(elapsed_s) if elapsed_s > 0.0 else "",
                "estimatedRemainingMin": rem_min,
                "etaText": eta_txt,
            },
            "biosGuide": bios_guide,
            "state": st,
            "exports": exports,
        }

    def _count_mounted_nvme(self) -> int:
        cnt = 0
        try:
            with open("/proc/mounts", "r", encoding="utf-8") as f:
                for line in f:
                    if line.startswith("/dev/nvme"):
                        cnt += 1
        except OSError:
            pass
        return cnt

    def get_bios_qr_svg(self) -> Optional[bytes]:
        svg_path = os.path.join(self.data_root, "exports", "bios_qr.svg")
        if os.path.isfile(svg_path):
            try:
                with open(svg_path, "rb") as f:
                    raw = f.read()
                if b"<svg" in raw:
                    return raw
            except OSError:
                pass
        st = self.read_state()
        if not st or str(st.get("status", "")).startswith("ABORTED"):
            return None
        hw = st.get("hardware") or {}
        cores = st.get("cores") or {}
        offsets = []
        for k in sorted(cores.keys(), key=int):
            fin = (cores[k] or {}).get("finalRecommendedCo")
            if fin is not None:
                offsets.append(int(fin))
        if not offsets:
            return None
        pbo = st.get("pboEnvelope") or {}
        cs = st.get("curveShaper") or {}
        ex = st.get("exports") or {}
        bios_url = ex.get("biosQrUrl") or build_bios_cheat_url(
            offsets,
            mb_vendor=hw.get("mbVendor", ""),
            thermal_cap_c=int(round(float(hw.get("effectiveMaxTempC", 90)))),
            pbo_ppt=pbo.get("ppt"),
            bclk_mhz=st.get("bclkMhz", 100.0),
            cpu_name=hw.get("cpuName", ""),
            curve_shaper_spec=cs.get("spec", ""),
            share_code=ex.get("cloudShareCode", ""),
        )
        try:
            return render_svg(encode_qr(bios_url), quiet=2, cell_px=5).encode("utf-8")
        except ValueError:
            return None

    def handle_action(self, body: Dict[str, Any]) -> Dict[str, Any]:
        action = str(body.get("action", "")).lower().strip()

        if action == "gpu_stress":
            op = str(body.get("op") or "combined").lower().strip()
            if op not in ("combined", "transient", "vram", "probe"):
                return {"ok": False, "error": "INVALID_STRESS_OP", "message": f"Unknown GPU stress op: {op}"}
            try:
                dur_ms = max(500, min(30000, int(body.get("durationMs") if body.get("durationMs") is not None else 4000)))
                pulses = max(4, min(20, int(body.get("pulses") if body.get("pulses") is not None else 6)))
                passes = max(4, min(32, int(body.get("passes") if body.get("passes") is not None else 12)))
            except (TypeError, ValueError):
                return {"ok": False, "error": "INVALID_PARAMETER", "message": "Invalid numeric parameter for GPU stress op."}
            use_sim = bool(body.get("simulate", self.simulate))
            with self.lock:
                if (self.runner_proc is not None and self.runner_proc.poll() is None) or is_orchestrator_running(self.data_root):
                    return {"ok": False, "error": "CPU_RUN_ACTIVE", "message": "Wait for or pause CPU tuning before running standalone GPU stress."}
                if self.is_gpu_runner_alive():
                    return {"ok": False, "error": "GPU_RUN_ACTIVE", "message": "Stop active GPU Finder or wait for current GPU stress op to finish."}
                self._gpu_stress_inflight = True
            try:
                return run_standalone_gpu_stress(
                    op=op,
                    gpustress_bin=self.gpustress_bin,
                    duration_ms=dur_ms,
                    pulses=pulses,
                    passes=passes,
                    simulate=use_sim,
                    data_root=self.data_root,
                )
            finally:
                with self.lock:
                    self._gpu_stress_inflight = False

        with self.lock:
            if action in ("pause", "abort"):
                written = write_control_command(self.data_root, action)
                return {"ok": True, "action": action, "message": f"Queued '{action}' command.", "path": written}

            if action == "reset_co":
                if self.backend:
                    res = self.backend.reset_co()
                    try:
                        self.backend.reset_cs()
                    except Exception:
                        pass
                    return {"ok": bool(res.get("ok")), "action": "reset_co", "result": res}
                return {"ok": True, "action": "reset_co", "simulated": True}

            if action in ("start", "resume", "ram_gate", "bench_ab"):
                if (self.runner_proc is not None and self.runner_proc.poll() is None) or is_orchestrator_running(self.data_root):
                    return {"ok": False, "error": "ALREADY_RUNNING", "message": "A tuning run is already active."}
                if self.is_gpu_runner_alive():
                    return {"ok": False, "error": "GPU_RUN_ACTIVE", "message": "Stop the active GPU Undervolt Finder before starting CPU tuning."}
                # Clear any stale pause/abort command before launching a new/resumed run
                clear_control_commands(self.data_root)
                st_cur = self.read_state()
                if action == "bench_ab":
                    ok_ab, ab_why = can_run_ab_benchmark(st_cur)
                    if not ok_ab:
                        return {"ok": False, "error": "NO_TUNED_OFFSETS", "message": ab_why}
                profile = str(body.get("profile") or "Standard")
                if action in ("resume", "bench_ab") and st_cur and st_cur.get("profileName") in ("Express", "Standard", "Overnight", "FullWeek", "SelfTest"):
                    profile = str(st_cur["profileName"])
                if profile not in ("Express", "Standard", "Overnight", "FullWeek", "SelfTest"):
                    profile = "Standard"
                cmd = [sys.executable, self.orchestrator_script, "--data-root", self.data_root, "--profile", profile]
                if self.simulate:
                    cmd.append("--simulate")
                else:
                    cmd += ["--hwctl", self.hwctl_bin]
                if action == "start":
                    if bool(body.get("fresh", True)):
                        cmd.append("--fresh")
                    seed_id = str(body.get("seedProfileId") or "").strip()
                    seed_mode = str(body.get("seedMode") or "").strip().lower()
                    if seed_id and seed_mode != "none":
                        cmd += ["--seed-profile-id", seed_id]
                        if seed_mode in ("auto", "deepen", "bclk_shift"):
                            cmd += ["--seed-mode", seed_mode]
                elif action == "ram_gate":
                    cmd.append("--ram-gate-only")
                elif action == "bench_ab":
                    cmd.append("--benchmark-ab-only")
                self.runner_proc = subprocess.Popen(cmd)
                msg = "Running Stock (CO=0) vs. Tuned A/B Benchmark..." if action == "bench_ab" else f"Started {action}"
                return {"ok": True, "action": action, "pid": self.runner_proc.pid, "profile": profile, "message": msg}

            if action == "telemetry_consent":
                opted = bool(body.get("optedIn", False))
                consent = set_telemetry_consent(self.data_root, opted, source="USB_Appliance")
                sync_res = None
                if opted and bool(body.get("syncNow", False)):
                    st_t = self.read_state()
                    if st_t and st_t.get("status") == "COMPLETED":
                        sync_res = submit_anonymous_telemetry(
                            st_t,
                            self.data_root,
                            endpoint_url=(self.telemetry_endpoint_url or DEFAULT_TELEMETRY_ENDPOINT),
                            dry_run=bool(body.get("dryRun", False)),
                            persist_exports=True,
                        )
                return {"ok": True, "consent": consent, "sync": sync_res}

            if action == "telemetry_sync":
                st_t = self.read_state()
                if not st_t or str(st_t.get("status") or "").startswith("ABORTED"):
                    return {"ok": False, "error": "NO_COMPLETED_STATE", "message": "Complete a valid tuning run before syncing global rank."}
                res_t = submit_anonymous_telemetry(
                    st_t,
                    self.data_root,
                    endpoint_url=(self.telemetry_endpoint_url or DEFAULT_TELEMETRY_ENDPOINT),
                    dry_run=bool(body.get("dryRun", False)),
                    force_consent=bool(body.get("forceConsent", False)),
                    persist_exports=True,
                )
                return res_t

            if action == "gpu_export":
                gstat = self.get_gpu_status(force_refresh=True)
                primary = gstat.get("primaryGpu")
                exp_res = export_uvgpu_profile(
                    self.data_root,
                    gpu_info=primary,
                    name=str(body.get("name") or ""),
                    core_clock_offset_mhz=body.get("coreClockOffsetMhz", 150),
                    max_locked_clock_mhz=body.get("maxLockedClockMhz", 2800),
                    target_voltage_mv=body.get("targetVoltageMv"),
                    mem_clock_offset_mhz=body.get("memClockOffsetMhz", 0),
                    power_limit_watts=body.get("powerLimitWatts"),
                    power_limit_pct=body.get("powerLimitPct"),
                    method=str(body.get("method") or ""),
                    notes=str(body.get("notes") or ""),
                )
                self._gpu_cache = None
                exp_res["savedGpuProfiles"] = list_saved_uvgpu_profiles(self.data_root)
                return exp_res

            if action == "gpu_start":
                if (self.runner_proc is not None and self.runner_proc.poll() is None) or is_orchestrator_running(self.data_root):
                    return {"ok": False, "error": "CPU_RUN_ACTIVE", "message": "Wait for or pause CPU tuning before starting GPU Undervolt Finder."}
                if self.is_gpu_runner_alive():
                    return {"ok": False, "error": "GPU_ALREADY_RUNNING", "message": "GPU Undervolt Finder is already running."}
                preset = normalize_gpu_goal_preset(body.get("goalPreset") or body.get("preset") or "SweetSpot")
                profile = str(body.get("tuneProfile") or body.get("profile") or "Standard")
                if profile not in ("Quick", "Standard", "Overnight", "SelfTest"):
                    profile = "Standard"
                use_sim = bool(body.get("simulate", self.simulate))
                cmd = [
                    sys.executable,
                    self.gpu_orchestrator_script,
                    "--data-root", self.data_root,
                    "--gpustress", self.gpustress_bin,
                    "--preset", preset,
                    "--profile", profile,
                ]
                try:
                    if body.get("safetyMarginCoreMhz") is not None:
                        cmd += ["--safety-core-mhz", str(int(body["safetyMarginCoreMhz"]))]
                    if body.get("safetyMarginMemMhz") is not None:
                        cmd += ["--safety-mem-mhz", str(int(body["safetyMarginMemMhz"]))]
                    if body.get("maxCoreSweepOffsetMhz") is not None:
                        cmd += ["--max-core-offset", str(int(body["maxCoreSweepOffsetMhz"]))]
                    if body.get("maxMemSweepOffsetMhz") is not None:
                        cmd += ["--max-mem-offset", str(int(body["maxMemSweepOffsetMhz"]))]
                except (TypeError, ValueError):
                    return {"ok": False, "error": "INVALID_PARAMETER", "message": "Invalid numeric parameter for GPU Finder."}
                if use_sim:
                    cmd.append("--simulate")
                clear_gpu_stop(self.data_root)
                log_fd = -1
                try:
                    log_fd = os.open(
                        "/tmp/undervolty-gpu-orch.log",
                        os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_CLOEXEC", 0),
                        0o644,
                    )
                    self.gpu_runner_proc = subprocess.Popen(cmd, stdout=log_fd, stderr=subprocess.STDOUT)
                except OSError:
                    self.gpu_runner_proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                finally:
                    if log_fd >= 0:
                        try:
                            os.close(log_fd)
                        except OSError:
                            pass
                return {
                    "ok": True,
                    "action": "gpu_start",
                    "pid": self.gpu_runner_proc.pid,
                    "goalPreset": preset,
                    "tuneProfile": profile,
                    "message": f"Started 5-phase GPU Undervolt Finder ({preset} / {profile}).",
                }

            if action == "gpu_stop":
                if self._gpu_stress_inflight and not self.is_gpu_finder_alive():
                    return {
                        "ok": False,
                        "error": "GPU_STRESS_ACTIVE",
                        "message": "Standalone GPU stress operation finishes automatically in a few seconds.",
                    }
                p = request_gpu_stop(self.data_root)
                return {"ok": True, "action": "gpu_stop", "path": p, "message": "Requested GPU Finder stop — resetting GPU to stock (0/0)."}

            if action == "gpu_reset":
                if self._gpu_stress_inflight:
                    return {
                        "ok": False,
                        "error": "GPU_STRESS_ACTIVE",
                        "message": "Wait for the active standalone GPU stress operation to finish before resetting GPU clocks.",
                    }
                if self.is_gpu_finder_alive():
                    request_gpu_stop(self.data_root)
                    self._wait_for_gpu_runner_stop(2.0)
                hw_g, kind_g = resolve_live_gpu_backend(simulate=self.simulate)
                try:
                    ok_r, err_r = hw_g.reset_to_stock()
                finally:
                    if hasattr(hw_g, "shutdown"):
                        try:
                            hw_g.shutdown()
                        except Exception:
                            pass
                clear_gpu_precommit_guard(self.data_root, "Manual GPU reset to stock from Phone Web UI.")
                if not self.is_gpu_runner_alive():
                    self._gpu_cache = None
                    self._gpu_stress_probed = False
                return {
                    "ok": ok_r,
                    "action": "gpu_reset",
                    "backend": kind_g,
                    "message": "GPU safely reset to stock (0 / 0, unlocked clocks)." if ok_r else f"GPU stock reset failed: {err_r}",
                    "error": err_r,
                }

            if action == "upload_cloud":
                st = self.read_state()
                if not st or st.get("status") != "COMPLETED":
                    return {"ok": False, "error": "NOT_COMPLETED", "message": "Complete a run before uploading a Cloud Transfer Code."}
                res = upload_cloud_transfer_code(st)
                if res.get("ok") and res.get("shareCode"):
                    exports = export_all_usb_artifacts(self.data_root, st, share_code=res["shareCode"])
                    st["exports"] = exports
                    st["exports"]["cloudShareCode"] = res["shareCode"]
                    save_state_dual_fsync(os.path.join(self.data_root, "state", "state.json"), json.dumps(st, indent=2).encode("utf-8"))
                return res

            if action == "reboot_bios":
                if self.is_gpu_finder_alive():
                    request_gpu_stop(self.data_root)
                    self._wait_for_gpu_runner_stop(1.5)
                if self.backend:
                    self.backend.reset_co()
                    try:
                        self.backend.reset_cs()
                    except Exception:
                        pass
                return reboot_to_uefi_bios(dry_run=bool(body.get("dryRun", self.simulate)))

            if action == "reboot_system":
                if self.is_gpu_finder_alive():
                    request_gpu_stop(self.data_root)
                    self._wait_for_gpu_runner_stop(1.5)
                if self.backend:
                    self.backend.reset_co()
                    try:
                        self.backend.reset_cs()
                    except Exception:
                        pass
                return reboot_system(dry_run=bool(body.get("dryRun", self.simulate)))

            return {"ok": False, "error": "UNKNOWN_ACTION", "action": action}


def render_spa_html(ctx: ControlCenterContext) -> str:
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'%3E%3Crect width='24' height='24' rx='6' fill='%230284c7'/%3E%3Cpath d='M13 3L5 14h6l-1 7 9-11h-6l0-7z' fill='%23fff'/%3E%3C/svg%3E">
<title>Undervolty USB — Layer-0 AM5 Control Center</title>
<style>
:root{{--bg:#090d1a;--card:#131b31;--line:#243259;--txt:#e8eefc;--mut:#94a3b8;--acc:#38bdf8;--ok:#4ade80;--warn:#fbbf24;--bad:#f87171;}}
*{{box-sizing:border-box;}}
body{{margin:0;background:var(--bg);color:var(--txt);font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;font-size:15px;}}
.wrap{{max-width:1080px;margin:0 auto;padding:14px;}}
header{{display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between;margin-bottom:14px;}}
.brand{{display:flex;flex-wrap:wrap;align-items:center;gap:10px;font-weight:700;font-size:18px;}}
.pill{{display:inline-block;padding:4px 10px;border-radius:999px;font-size:12px;font-weight:600;background:#1e293b;border:1px solid var(--line);white-space:nowrap;}}
.pill.ok{{color:var(--ok);border-color:#166534;}} .pill.warn{{color:var(--warn);border-color:#854d0e;}} .pill.bad{{color:var(--bad);border-color:#991b1b;}}
#syncPill{{min-width:156px;text-align:center;display:inline-flex;align-items:center;justify-content:center;}}
.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:10px;margin-bottom:12px;}}
.card{{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px;margin-bottom:12px;}}
.kpi-lbl{{color:var(--mut);font-size:12px;text-transform:uppercase;letter-spacing:.04em;}}
.kpi-val{{font-size:22px;font-weight:700;margin-top:4px;}}
.bar{{height:10px;background:#0a0f1f;border-radius:999px;overflow:hidden;border:1px solid var(--line);margin:8px 0;}}
.bar>div{{height:100%;background:linear-gradient(90deg,#0284c7,#38bdf8,#4ade80);transition:width .3s ease;}}
.btns{{display:flex;flex-wrap:wrap;gap:8px;}}
button,select,a.btn{{background:#1e293b;color:var(--txt);border:1px solid var(--line);border-radius:8px;padding:9px 13px;font-weight:600;font-size:14px;cursor:pointer;text-decoration:none;}}
button,a.btn{{white-space:nowrap;}}
button.primary{{background:#0284c7;border-color:#38bdf8;color:#fff;}}
button.danger{{background:#7f1d1d;border-color:#ef4444;color:#fff;}}
button.guarded{{opacity:.55;border-style:dashed;}}
button.mini{{padding:5px 9px;font-size:12px;}}
button:disabled{{opacity:.5;cursor:not-allowed;}}
table{{width:100%;border-collapse:collapse;font-size:13px;}}
th,td{{padding:7px 8px;border-bottom:1px solid var(--line);text-align:left;white-space:nowrap;}}
th{{color:var(--mut);font-weight:600;}}
.scroll{{overflow-x:auto;}}
code.box{{display:block;background:#070a14;border:1px solid var(--line);border-radius:8px;padding:10px;word-break:break-all;color:#86efac;font-size:12px;}}
.hero-complete{{border-color:#16a34a;background:linear-gradient(180deg,#0f2419 0%,#131b31 100%);}}
.co-grid{{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:8px;margin:12px 0;}}
@media(max-width:560px){{.co-grid{{grid-template-columns:repeat(2,minmax(0,1fr));}}}}
.co-tile{{background:#0b1224;border:1px solid var(--line);border-radius:9px;padding:9px 10px;display:flex;flex-direction:column;gap:2px;}}
.co-tile.neg{{border-color:#166534;}}
.co-tile.pos{{border-color:#854d0e;}}
.co-tile-top{{display:flex;justify-content:space-between;align-items:center;font-size:12px;color:var(--mut);}}
.co-tile-val{{font-size:18px;font-weight:700;}}
.co-tile.neg .co-tile-val{{color:var(--ok);}}
.co-tile.pos .co-tile-val{{color:var(--warn);}}
.co-tile-sub{{font-size:11px;color:var(--mut);}}
.two-col{{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:10px;margin-top:12px;}}
.opt-box{{background:#0b1224;border:1px solid var(--line);border-radius:10px;padding:12px;display:flex;flex-direction:column;gap:6px;min-width:0;}}
.opt-title{{font-weight:700;font-size:14px;color:#e2e8f0;overflow-wrap:break-word;}}
.opt-desc{{font-size:13px;color:var(--mut);line-height:1.4;overflow-wrap:break-word;}}
.bios-crumb{{font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:12px;color:#7dd3fc;background:#070b17;border:1px solid var(--line);border-radius:6px;padding:6px 8px;word-break:break-word;}}
.card-hdr{{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;margin-bottom:10px;}}
.ab-grid{{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:8px;margin:8px 0 4px 0;}}
@media(max-width:640px){{.ab-grid{{grid-template-columns:repeat(2,minmax(0,1fr));}}}}
.ab-tile{{background:#0b1224;border:1px solid var(--line);border-radius:9px;padding:9px 10px;display:flex;flex-direction:column;gap:2px;min-width:0;}}
.ab-tile.pos{{border-color:#166534;}}
.ab-tile.warn{{border-color:#854d0e;}}
.ab-lbl{{font-size:11px;color:var(--mut);text-transform:uppercase;letter-spacing:.03em;}}
.ab-val{{font-size:18px;font-weight:700;line-height:1.2;}}
.ab-tile.pos .ab-val{{color:var(--ok);}}
.ab-tile.warn .ab-val{{color:var(--warn);}}
.ab-sub{{font-size:11px;color:var(--mut);line-height:1.3;overflow-wrap:anywhere;}}
.ab-hdr{{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:6px;margin-top:6px;}}
select,input[type=text],input[type=number]{{max-width:100%;min-width:0;}}
.pf-list{{display:flex;flex-direction:column;gap:8px;}}
.pf-item{{background:#0b1224;border:1px solid var(--line);border-radius:9px;padding:10px;display:flex;flex-direction:column;gap:4px;min-width:0;}}
.pf-item.warn{{border-color:#b45309;background:#1f160a;}}
.pf-row{{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:6px;min-width:0;}}
.pf-title{{font-weight:700;font-size:13px;color:#e2e8f0;overflow-wrap:break-word;min-width:0;}}
.pf-desc{{font-size:12px;color:var(--mut);line-height:1.4;overflow-wrap:anywhere;}}
.pf-toggle{{display:flex;align-items:center;gap:8px;font-size:13px;color:#e2e8f0;cursor:pointer;margin-top:4px;min-width:0;}}
.pf-toggle input{{width:16px;height:16px;accent-color:#38bdf8;flex:0 0 auto;}}
.lot-strip{{background:#0b1224;border:1px solid #1e3a5f;border-radius:10px;padding:10px 12px;margin:8px 0;display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;min-width:0;}}
.lot-main{{display:flex;flex-direction:column;gap:2px;min-width:0;}}
.lot-tier{{font-weight:700;font-size:14px;color:#7dd3fc;overflow-wrap:break-word;}}
.lot-sub{{font-size:12px;color:var(--mut);overflow-wrap:anywhere;}}
.gpu-grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(130px,1fr));gap:8px;margin:8px 0;}}
.gpu-field{{display:flex;flex-direction:column;gap:4px;min-width:0;}}
.gpu-field label{{font-size:11px;color:var(--mut);text-transform:uppercase;letter-spacing:.03em;}}
.gpu-field input{{background:#0b1224;color:var(--txt);border:1px solid var(--line);border-radius:7px;padding:7px 9px;font-size:13px;width:100%;}}
.gpu-note{{background:#0b1224;border:1px solid var(--line);border-radius:8px;padding:9px 10px;font-size:12px;color:#cbd5e1;line-height:1.4;overflow-wrap:anywhere;margin-bottom:8px;}}
.view-nav{{display:flex;gap:6px;margin-bottom:12px;background:var(--card);border:1px solid var(--line);border-radius:10px;padding:5px;}}
.view-tab{{flex:1 1 0;text-align:center;background:transparent;color:var(--mut);border:1px solid transparent;border-radius:7px;padding:8px 8px;font-weight:700;font-size:13px;cursor:pointer;text-decoration:none;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-width:0;}}
.view-tab.active{{background:#0284c7;border-color:#38bdf8;color:#fff;}}
.view-tab.gpu-live:not(.active){{color:#4ade80;border-color:#166534;background:#0f2419;}}
.wrap.view-gpu .cpu-panel{{display:none !important;}}
.wrap.view-gpu #gpuLabCard{{display:block !important;}}
.phase-strip{{display:flex;flex-wrap:wrap;gap:6px;margin:0 0 8px 0;}}
.phase-chip{{display:inline-block;padding:3px 8px;border-radius:999px;font-size:11px;font-weight:600;background:#090f20;color:var(--mut);border:1px solid var(--line);white-space:nowrap;}}
.phase-chip.done{{color:var(--ok);border-color:#166534;background:#0f2419;}}
.phase-chip.active{{color:#7dd3fc;border-color:#38bdf8;background:#0c2640;}}
.phase-chip.bad{{color:var(--bad);border-color:#991b1b;background:#2a1215;}}
.gpu-diag-warn{{display:none;background:#2a1215;border:1px solid #ef4444;border-radius:8px;padding:9px 10px;color:#fecaca;font-size:12px;line-height:1.45;overflow-wrap:anywhere;margin-bottom:8px;}}
.gpu-diag-warn.amber{{background:#2a1f0d;border-color:#f59e0b;color:#fde68a;}}
</style>
</head>
<body>
<div class="wrap" id="appWrap">
  <header>
    <div class="brand">
      <svg width="26" height="26" viewBox="0 0 24 24" fill="none"><rect width="24" height="24" rx="6" fill="#0284c7"/><path d="M13 3L5 14h6l-1 7 9-11h-6l0-7z" fill="#fff"/></svg>
      <span>Undervolty USB</span>
      <span class="pill ok" id="nvmePill">0 NVMe Mounted</span>
    </div>
    <div class="btns">
      <a class="btn" href="/?view=bios">BIOS Pocket Guide</a>
      <span class="pill" id="syncPill">Live</span>
    </div>
  </header>

  <nav class="view-nav" id="viewNav" aria-label="Control Center View">
    <button type="button" class="view-tab active" id="tabCpuView" onclick="setActiveView('cpu')">CPU Tuning</button>
    <button type="button" class="view-tab" id="tabGpuView" onclick="setActiveView('gpu')">GPU Tuning</button>
    <a class="view-tab" id="tabBiosView" href="/?view=bios">BIOS Guide</a>
  </nav>

  <div class="card" id="lockdownBanner" style="display:none;border-color:#ef4444;background:#2a1215;">
    <div style="font-weight:700;color:#fca5a5;margin-bottom:4px;">Secure Boot Kernel Lockdown Active (<span id="lockdownMode">integrity</span>) — Ring-0 SMU Blocked</div>
    <div style="font-size:13px;color:#fecaca;line-height:1.45;">
      UEFI Secure Boot blocked unsigned <code>undervolty_smu.ko</code>. Tap <b>Reboot to BIOS</b> below, set
      <b>ASUS AM5:</b> <code>Boot &rarr; Secure Boot &rarr; OS Type = Other OS</code> (no keys deleted) or
      <b>MSI/Gigabyte/ASRock:</b> <code>Secure Boot = Disabled</code>, press <code>F10</code>, and boot the USB again.
    </div>
  </div>

  <div class="card cpu-panel" id="autoResumeBanner" style="display:none;border-color:#38bdf8;background:#0f2338;">
    <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;">
      <div>
        <div id="autoResumeTitle" style="font-weight:700;color:#7dd3fc;">Auto-resuming interrupted run...</div>
        <div style="font-size:13px;color:#cbd5e1;margin-top:2px;">Tap Cancel Auto-Resume to hold safe CO=0 and stay paused.</div>
      </div>
      <button class="primary" onclick="act('pause')">Cancel Auto-Resume</button>
    </div>
  </div>

  <div class="card" id="roWarnBanner" style="display:none;border-color:#f59e0b;background:#2a1f0d;">
    <div style="font-weight:700;color:#fcd34d;margin-bottom:4px;">USB Persistence Partition Is Read-Only</div>
    <div style="font-size:13px;color:#fde68a;">The USB filesystem mounted read-only after an unclean shutdown. Reboot once so automatic <code>fsck.fat</code> repairs it, or inspect the drive on Windows.</div>
  </div>

  <div class="card cpu-panel" id="abortBanner" style="display:none;border-color:#ef4444;background:#2a1215;">
    <div id="abortBannerTitle" style="font-weight:700;color:#fca5a5;margin-bottom:4px;">Run Aborted — SMU Reset to Safe CO=0</div>
    <div id="abortBannerReason" style="font-size:13px;color:#fecaca;line-height:1.45;overflow-wrap:anywhere;word-break:break-word;"></div>
  </div>

  <div class="card cpu-panel" id="cpuStatusCard">
    <div style="display:flex;flex-wrap:wrap;justify-content:space-between;gap:8px;align-items:center;">
      <div>
        <div id="cpuTitle" style="font-weight:700;font-size:17px;">Detecting AMD AM5 Hardware...</div>
        <div id="platLine" style="color:var(--mut);font-size:13px;margin-top:2px;">amd_pstate=active • RAM-boot Layer-0</div>
      </div>
      <span class="pill" id="statusPill">IDLE</span>
    </div>
    <div class="bar"><div id="progBar" style="width:0%"></div></div>
    <div id="stageLabel" style="color:var(--mut);font-size:13px;">Ready to tune.</div>
    <div id="runTimeLine" style="color:var(--acc);font-size:13px;font-weight:600;margin-top:4px;"></div>
  </div>

  <div class="grid cpu-panel" id="cpuKpiGrid">
    <div class="card"><div class="kpi-lbl">Tctl / CCD0 / CCD1</div><div class="kpi-val" id="kpiTemp">--</div></div>
    <div class="card"><div class="kpi-lbl">Progress</div><div class="kpi-val" id="kpiPct">0%</div><div id="kpiPctSub" style="color:var(--mut);font-size:12px;margin-top:3px;"></div></div>
    <div class="card"><div class="kpi-lbl">Hard Crashes</div><div class="kpi-val" id="kpiCrash">0</div><div id="kpiCrashSub" style="color:var(--mut);font-size:12px;margin-top:3px;"></div></div>
    <div class="card"><div class="kpi-lbl">SMCA Errors</div><div class="kpi-val" id="kpiSmca">0</div></div>
  </div>

  <div class="card cpu-panel" id="preflightCard" style="display:none;border-color:#0284c7;">
    <div class="card-hdr">
      <div>
        <div style="font-weight:700;font-size:16px;color:#7dd3fc;">Pre-Flight BIOS &amp; Rig Readiness</div>
        <div id="preflightSub" style="font-size:12px;color:var(--mut);margin-top:2px;">Verify BIOS setup before starting your AM5 tuning run.</div>
      </div>
      <span class="pill ok" id="preflightStatusPill">Ready</span>
    </div>
    <div class="pf-list" id="preflightList"></div>
  </div>

  <div class="card cpu-panel" id="cpuActionCard">
    <div class="btns">
      <select id="profSel" onchange="userPickedProf=true;updateIdleEstimateLine()">
        <option value="Express">Express</option>
        <option value="Standard" selected>Standard</option>
        <option value="Overnight">Overnight</option>
        <option value="FullWeek">FullWeek</option>
      </select>
      <select id="seedSel" style="display:none;" aria-label="Optional Seed Profile">
        <option value="">Fresh Start (Phases 0-7)</option>
      </select>
      <button id="btnResume" class="primary" style="display:none;" onclick="act('resume')">Resume Run</button>
      <button id="btnStartFresh" class="primary" onclick="startFreshGuarded()">Start Tuning Run</button>
      <button id="btnPause" style="display:none;" onclick="act('pause')">Pause Run</button>
      <button id="btnRamGate" onclick="act('ram_gate')">RAM/EXPO Gate</button>
      <button id="btnBenchAb" onclick="runBenchAbGuarded()">A/B Bench</button>
      <button id="btnResetCo" onclick="act('reset_co')">Reset CO=0</button>
      <button id="btnRebootPc" onclick="if(confirm('Cleanly flush USB & reboot back to Windows/PC?'))act('reboot_system')">Reboot PC</button>
      <button class="danger" onclick="if(confirm('Reboot directly into UEFI BIOS?'))act('reboot_bios')">Reboot to BIOS</button>
    </div>
    <div id="msgLine" style="margin-top:8px;color:var(--acc);font-size:13px;"></div>
  </div>

  <div class="card cpu-panel" id="benchAbLiveCard" style="display:none;border-color:#0284c7;background:#0c1e33;">
    <div class="card-hdr" style="margin-bottom:6px;">
      <div id="benchAbLiveTitle" style="font-weight:700;color:#7dd3fc;">Running A/B Benchmark...</div>
      <span class="pill" id="benchAbPill">CO=0 vs Tuned</span>
    </div>
    <div class="bar"><div id="benchAbBar" style="width:10%"></div></div>
    <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;margin-top:6px;">
      <div id="benchAbLiveStage" style="font-size:13px;color:#cbd5e1;overflow-wrap:anywhere;">Preparing Stock (CO=0) vs. Tuned comparison...</div>
      <button class="mini" onclick="act('pause')">Cancel A/B</button>
    </div>
  </div>

  <div class="card hero-complete cpu-panel" id="completeHeroCard" style="display:none;">
    <div class="card-hdr">
      <div>
        <div style="font-weight:700;font-size:18px;color:#4ade80;">&#10003; Tune Complete — Apply Your Values</div>
        <div id="completeSummaryLine" style="color:#cbd5e1;font-size:13px;margin-top:2px;">Final per-core Curve Optimizer offsets verified and saved to USB.</div>
      </div>
      <span class="pill ok" id="completeAvgPill">Avg CO --</span>
    </div>
    <div class="lot-strip" id="lotteryBanner" style="display:none;">
      <div class="lot-main">
        <div class="lot-tier" id="lotteryTierLine">Silicon Lottery Rank</div>
        <div class="lot-sub" id="lotteryCohortSub">Comparing against AM5 cohort...</div>
      </div>
      <div class="btns" style="align-items:center;">
        <span class="pill" id="lotterySourcePill">Offline AM5 Prior</span>
        <button class="mini" id="btnSyncLottery" style="display:none;" onclick="syncLotteryNow()">Sync Global Rank</button>
      </div>
    </div>
    <div id="heroAbWrap" style="display:none;margin:4px 0 10px 0;">
      <div class="ab-hdr">
        <div id="heroAbTitle" style="font-weight:700;font-size:13px;color:#7dd3fc;">Stock (CO=0) vs. Tuned A/B Benchmark</div>
        <button class="mini" id="btnHeroBenchAb" onclick="runBenchAbGuarded()">Re-run A/B</button>
      </div>
      <div class="ab-grid" id="heroAbGrid"></div>
    </div>
    <div class="co-grid" id="finalCoGrid"></div>
    <div id="completeCsWrap" style="display:none;margin-top:8px;">
      <div style="font-size:12px;color:var(--mut);margin-bottom:4px;">Zen 5 Curve Shaper (optional BIOS bonus):</div>
      <div class="bios-crumb" id="completeCsSpec"></div>
      <div style="font-size:12px;color:var(--mut);margin-top:4px;" id="csPathLine"></div>
    </div>
    <div class="two-col">
      <div class="opt-box">
        <div class="opt-title" id="biosVendorTitle">Option 1 — Permanent UEFI BIOS (No Windows App Needed — Works on Any OS)</div>
        <div class="opt-desc" id="biosEntryLine">Works on Linux, SteamOS, or BIOS-only Windows. Scan the Phone BIOS QR / open Phone BIOS Guide (or copy the values above), tap Reboot to BIOS, and enter them once in UEFI firmware:</div>
        <div class="bios-crumb" id="biosPathLine">Precision Boost Overdrive -&gt; Curve Optimizer</div>
        <div class="btns" style="margin-top:4px;">
          <a class="btn" id="heroBiosGuideBtn" href="/?view=bios" target="_blank">Phone BIOS Guide</a>
          <button class="primary" onclick="if(confirm('Reboot directly into UEFI BIOS?'))act('reboot_bios')">Reboot to BIOS</button>
        </div>
      </div>
      <div class="opt-box">
        <div class="opt-title">Option 2 — Windows Undervolty App (1-Click Software Apply &amp; Cloud Lottery)</div>
        <div class="opt-desc">Leave this USB plugged in and boot into Windows for 1-click auto-import, or transfer via .uvprofile.json / UV1: / 8-char Cloud Code below.</div>
        <div class="btns" style="margin-top:4px;">
          <a class="btn" href="/api/export/profile.uvprofile.json" download="undervolty-usb.uvprofile.json">Download .uvprofile.json</a>
        </div>
      </div>
    </div>
  </div>

  <div class="card cpu-panel" id="standaloneAbCard" style="display:none;border-color:#0284c7;">
    <div class="card-hdr" style="margin-bottom:4px;">
      <div id="standaloneAbTitle" style="font-weight:700;font-size:15px;color:#7dd3fc;">Stock (CO=0) vs. Tuned A/B Benchmark</div>
      <button class="mini" id="btnStandaloneBenchAb" onclick="runBenchAbGuarded()">Re-run A/B</button>
    </div>
    <div class="ab-grid" id="standaloneAbGrid"></div>
  </div>

  <div class="card cpu-panel" id="engMatrixCard">
    <div class="card-hdr">
      <h3 style="margin:0;">Per-Core Curve Optimizer &amp; Ring-0 Micro-Stretch Matrix</h3>
      <button id="btnToggleMatrix" style="display:none;" onclick="toggleMatrixDetails()">Show Engineering Details</button>
    </div>
    <div class="scroll" id="engMatrixWrap">
      <table>
        <thead><tr><th>Core</th><th>CCD</th><th>CPPC</th><th>Eff MHz</th><th>Stretch</th><th>Rough</th><th>Knee</th><th>Deep</th><th>Final CO</th><th>Crashes</th></tr></thead>
        <tbody id="coreRows"><tr><td colspan="10" style="color:var(--mut)">Waiting for telemetry...</td></tr></tbody>
      </table>
    </div>
  </div>

  <div class="card cpu-panel" id="exportCard" style="display:none;">
    <h3 style="margin:0 0 10px 0;">Exports &amp; Windows / BIOS Transfer</h3>
    <div class="btns" style="margin-bottom:10px;">
      <a class="btn" href="/api/export/profile.uvprofile.json" download="undervolty-usb.uvprofile.json">Download .uvprofile.json</a>
      <button class="primary" onclick="act('upload_cloud')">Generate 8-Char Cloud Code</button>
      <a class="btn" id="biosUrlBtn" href="/?view=bios" target="_blank">Open Phone BIOS Guide</a>
    </div>
    <div id="cloudBox" style="margin-bottom:8px;font-weight:700;color:var(--ok);"></div>
    <div id="qrWrap" style="margin:10px 0;text-align:center;display:none;">
      <img id="biosQrImg" alt="Phone BIOS Cheat-Sheet QR" style="max-width:220px;width:100%;height:auto;border-radius:8px;background:#fff;padding:6px;">
      <div style="color:var(--mut);font-size:12px;margin-top:4px;">Scan on phone to open BIOS Cheat-Sheet before rebooting to UEFI</div>
    </div>
    <div style="color:var(--mut);font-size:12px;margin-bottom:4px;">Offline Transfer Code (paste into Windows Undervolty):</div>
    <code class="box" id="uv1Box"></code>
  </div>

  <div class="card" id="gpuLabCard" style="display:none;border-color:#334155;">
    <div class="card-hdr" style="margin-bottom:0;">
      <div style="min-width:0;">
        <div style="font-weight:700;font-size:15px;color:#cbd5e1;">GPU Undervolt Finder &amp; Stress Lab (.uvgpu.json)</div>
        <div id="gpuLabSummary" style="font-size:12px;color:var(--mut);margin-top:2px;overflow-wrap:anywhere;">Detecting PCI GPU...</div>
      </div>
      <div class="btns" style="align-items:center;">
        <span class="pill" id="gpuModePill" style="display:none;">Probe Only</span>
        <button class="mini" id="btnRefreshGpuTel" onclick="refreshGpuTelemetry()">Refresh</button>
        <button class="mini" id="btnToggleGpuLab" onclick="toggleGpuLab()">Open Lab</button>
      </div>
    </div>
    <div id="gpuLabBody" style="display:none;margin-top:10px;">
      <div class="gpu-diag-warn" id="gpuBootDiagBanner"></div>
      <div class="gpu-note" id="gpuLabExplain">Automated 5-phase GPU Undervolt Finder (CUDA+Tensor, Vulkan 3D, Vulkan RT, GDDR7 bandwidth knee, P8&lt;-&gt;P0 cliff pulses) &amp; .uvgpu.json exporter.</div>
      <div id="gpuEngineBadges" class="btns" style="margin-bottom:8px;"></div>
      <div class="ab-grid" id="gpuLiveKpis" style="margin-bottom:10px;"></div>

      <div style="background:#0b1224;border:1px solid var(--line);border-radius:10px;padding:10px;margin-bottom:10px;">
        <div class="card-hdr" style="margin-bottom:8px;">
          <div style="font-weight:700;font-size:13px;color:#7dd3fc;">Automated 5-Phase GPU Undervolt Finder</div>
          <span class="pill" id="gpuRunStatusPill">IDLE</span>
        </div>
        <div class="phase-strip" id="gpuPhaseChips"></div>
        <div class="btns" style="margin-bottom:8px;">
          <select id="gpuPresetSel" aria-label="GPU Goal Preset">
            <option value="SweetSpot" selected>Sweet-Spot Undervolt</option>
            <option value="Quiet">Quiet / Max Efficiency</option>
            <option value="MaxFps">Max FPS Overclock</option>
          </select>
          <select id="gpuProfileSel" aria-label="GPU Tune Profile">
            <option value="Quick">Quick (~4 min)</option>
            <option value="Standard" selected>Standard (~12 min)</option>
            <option value="Overnight">Overnight (~45 min)</option>
          </select>
          <button class="primary" id="btnStartGpuFinder" onclick="startGpuFinder()">Start GPU Finder</button>
          <button class="danger" id="btnStopGpuFinder" style="display:none;" onclick="stopGpuFinder()">Stop GPU Finder</button>
          <button id="btnResetGpuStock" onclick="resetGpuStock()">Reset GPU Stock</button>
        </div>
        <div id="gpuRunBox" style="display:none;">
          <div class="bar"><div id="gpuProgBar" style="width:0%"></div></div>
          <div id="gpuRunMeta" style="font-size:12px;color:#7dd3fc;font-weight:600;margin-bottom:3px;"></div>
          <div id="gpuStageLabel" style="font-size:12px;color:#cbd5e1;overflow-wrap:anywhere;margin-bottom:6px;"></div>
          <div id="gpuAbortBox" style="display:none;background:#2a1215;border:1px solid #ef4444;border-radius:8px;padding:8px;color:#fecaca;font-size:12px;overflow-wrap:anywhere;margin-bottom:6px;"></div>
          <div class="ab-grid" id="gpuAbGrid" style="display:none;"></div>
          <div class="scroll" id="gpuStepWrap" style="display:none;margin-top:8px;">
            <table>
              <thead><tr><th>Phase</th><th>Core</th><th>Mem</th><th>Outcome</th><th>Clock</th><th>Power</th><th>Temp</th><th>GDDR7</th></tr></thead>
              <tbody id="gpuStepRows"></tbody>
            </table>
          </div>
        </div>
        <div style="margin-top:8px;padding-top:8px;border-top:1px solid var(--line);">
          <div style="font-size:11px;color:var(--mut);text-transform:uppercase;letter-spacing:.03em;margin-bottom:6px;">Targeted GPU Stress Operations</div>
          <div class="btns">
            <button class="mini" id="btnGpuStressComb" onclick="runGpuStressOp('combined')">3D + CUDA + RT</button>
            <button class="mini" id="btnGpuStressTrans" onclick="runGpuStressOp('transient')">Transient P8&lt;-&gt;P0</button>
            <button class="mini" id="btnGpuStressVram" onclick="runGpuStressOp('vram')">GDDR7 VRAM Knee</button>
          </div>
          <div id="gpuStressMsg" style="margin-top:6px;font-size:12px;color:var(--acc);overflow-wrap:anywhere;"></div>
        </div>
      </div>

      <div style="font-weight:700;font-size:13px;color:#cbd5e1;margin-bottom:6px;">Manual .uvgpu.json Profile Builder</div>
      <div class="gpu-grid">
        <div class="gpu-field"><label for="gpuCoreOff">Core Offset (MHz)</label><input id="gpuCoreOff" type="number" value="150" min="-1000" max="1000"></div>
        <div class="gpu-field"><label for="gpuMaxLock">Max Locked Clock (MHz)</label><input id="gpuMaxLock" type="number" value="2800" min="500" max="4500"></div>
        <div class="gpu-field"><label for="gpuMemOff">Mem Offset (MHz)</label><input id="gpuMemOff" type="number" value="500" min="-2000" max="6000"></div>
        <div class="gpu-field"><label for="gpuPowerW">Power Cap (W, opt)</label><input id="gpuPowerW" type="number" placeholder="e.g. 320" min="50" max="800"></div>
      </div>
      <div class="gpu-field" style="margin-bottom:8px;">
        <label for="gpuNotes">Profile Notes</label>
        <input id="gpuNotes" type="text" placeholder="e.g. RTX 5080 quiet V/F undervolt">
      </div>
      <div class="btns">
        <button class="primary" id="btnSaveGpuProfile" onclick="saveGpuLabProfile()">Save .uvgpu.json to USB</button>
      </div>
      <div id="gpuLabMsg" style="margin-top:8px;font-size:12px;color:var(--acc);overflow-wrap:anywhere;"></div>
      <div id="gpuSavedList" style="margin-top:8px;font-size:12px;color:var(--mut);overflow-wrap:anywhere;"></div>
    </div>
  </div>
</div>
<script>
let CSRF = {json.dumps(ctx.csrf_token)};
let pollFailures = 0;
let lastState = null;
let lastProfileEstimates = null;
let lastPhysCores = 0;
let userPickedProf = false;
let matrixExpandedOverride = null;
let lastCompletedBannerState = false;
let lastCanRunBenchAb = false;
let lastBenchAbBlockedReason = 'Complete a tuning run first before running A/B Benchmark.';
let lastBenchAbActive = false;
let wasBenchAbActive = false;
let lastRunnerAlive = false;
let autoFastPollBusy = false;
let gpuLabExpanded = false;
let gpuLabUserToggled = false;
let gpuLabProbedOnce = false;
let gpuStressOpInFlight = false;
let lastGpuFinderAlive = false;
let activeView = (new URLSearchParams(window.location.search).get('view') || '').toLowerCase() === 'gpu' ? 'gpu' : 'cpu';
let lastPreflightHash = '';
let lastSeedListHash = '';
function fmtSecsCompact(sec) {{
  const s = Math.max(0, Math.round(Number(sec || 0)));
  if (s < 60) return s + 's';
  const m = Math.floor(s / 60);
  const rem = s % 60;
  if (m < 60) return m + 'm ' + (rem < 10 ? '0' : '') + rem + 's';
  const h = Math.floor(m / 60);
  const rm = m % 60;
  return h + 'h ' + (rm < 10 ? '0' : '') + rm + 'm';
}}
function setActiveView(viewName, pushUrl=true) {{
  const v = (String(viewName || 'cpu').toLowerCase() === 'gpu') ? 'gpu' : 'cpu';
  activeView = v;
  const wrap = document.getElementById('appWrap');
  const tabCpu = document.getElementById('tabCpuView');
  const tabGpu = document.getElementById('tabGpuView');
  if (wrap) wrap.classList.toggle('view-gpu', v === 'gpu');
  if (tabCpu) tabCpu.classList.toggle('active', v === 'cpu');
  if (tabGpu) tabGpu.classList.toggle('active', v === 'gpu');
  if (v === 'gpu') {{
    gpuLabExpanded = true;
    const card = document.getElementById('gpuLabCard');
    const body = document.getElementById('gpuLabBody');
    const btn = document.getElementById('btnToggleGpuLab');
    if (card) card.style.display = 'block';
    if (body) body.style.display = 'block';
    if (btn) btn.textContent = 'Hide Lab';
    if (!gpuLabProbedOnce && !lastGpuFinderAlive && !gpuStressOpInFlight) {{
      gpuLabProbedOnce = true;
      fetch('/api/gpu/status?refresh=1', {{cache:'no-store'}}).then(() => poll()).catch(() => {{}});
    }}
  }}
  if (pushUrl && window.history && typeof window.history.replaceState === 'function') {{
    const nextUrl = v === 'gpu' ? '/?view=gpu' : '/';
    try {{ window.history.replaceState(null, '', nextUrl); }} catch (_e) {{}}
  }}
  window.scrollTo(0, 0);
}}
async function refreshGpuTelemetry() {{
  const btn = document.getElementById('btnRefreshGpuTel');
  const msgEl = document.getElementById('gpuLabMsg');
  if (lastGpuFinderAlive || gpuStressOpInFlight) return;
  if (btn) btn.disabled = true;
  if (msgEl) {{
    msgEl.style.color = 'var(--acc)';
    msgEl.textContent = 'Refreshing live GPU NVML telemetry & stress engines...';
  }}
  try {{
    const r = await fetch('/api/gpu/status?refresh=1', {{cache:'no-store'}});
    if (r.ok) {{
      gpuLabProbedOnce = true;
      if (msgEl) {{
        msgEl.style.color = 'var(--ok)';
        msgEl.textContent = 'GPU telemetry refreshed.';
      }}
    }}
    await poll();
  }} catch (e) {{
    if (msgEl) {{
      msgEl.style.color = 'var(--bad)';
      msgEl.textContent = 'GPU refresh failed: ' + e;
    }}
  }} finally {{
    if (btn) btn.disabled = lastGpuFinderAlive || gpuStressOpInFlight;
  }}
}}
function renderGpuBootDiagBanner(primary, gs) {{
  const el = document.getElementById('gpuBootDiagBanner');
  if (!el) return;
  const bd = (gs && gs.bootDiag && typeof gs.bootDiag === 'object') ? gs.bootDiag : null;
  const liveReady = Boolean(primary && primary.liveTuningAvailable);
  if (!primary || liveReady) {{
    el.style.display = 'none';
    el.textContent = '';
    return;
  }}
  const ld = String((bd && bd.kernelLockdown) || 'none').toLowerCase();
  const kmodErr = String((bd && bd.kmodError) || '').trim();
  const mountErr = String((bd && bd.mountError) || '').trim();
  const mods = Array.isArray(bd && bd.loadedNvidiaMods) ? bd.loadedNvidiaMods : [];
  if (ld === 'integrity' || ld === 'confidentiality') {{
    el.className = 'gpu-diag-warn';
    el.style.display = 'block';
    el.textContent = 'Secure Boot Kernel Lockdown (' + ld + ') blocked unsigned nvidia.ko. Reboot to BIOS (ASUS: Boot -> Secure Boot -> OS Type = Other OS) to unlock live GPU tuning.';
  }} else if (kmodErr && mods.length === 0) {{
    el.className = 'gpu-diag-warn';
    el.style.display = 'block';
    el.textContent = 'Boot diagnostic: nvidia-open module failed to load (' + kmodErr + '). Inspect UVDATA/undervolty/logs/gpu_boot_diag.json.';
  }} else if (mountErr && !gs.gpuRuntimeMounted) {{
    el.className = 'gpu-diag-warn amber';
    el.style.display = 'block';
    el.textContent = 'Boot diagnostic: gpu-runtime.sqfs mount failed (' + mountErr + ').';
  }} else if (primary.gpuVendor === 'NVIDIA' && !gs.gpuRuntimeMounted) {{
    el.className = 'gpu-diag-warn amber';
    el.style.display = 'block';
    el.textContent = 'Live NVIDIA tuning needs gpu-runtime.sqfs on UVDATA/undervolty/ (sync via New-UndervoltyUsb.ps1 -UpdateBootOnly -SyncGpuRuntime).';
  }} else {{
    el.style.display = 'none';
    el.textContent = '';
  }}
}}
function renderGpuLiveKpis(primary, glive, finderAlive, stressActive) {{
  const grid = document.getElementById('gpuLiveKpis');
  if (!grid) return;
  const lt = (primary && primary.liveTelemetry) ? primary.liveTelemetry : {{}};
  const liveActive = Boolean((glive && glive.active) || finderAlive || stressActive);
  const pick = (kLive, kLt) => {{
    if (glive && glive[kLive] != null) return glive[kLive];
    if (lt && lt[kLt] != null) return lt[kLt];
    return null;
  }};
  const cMhz = pick('coreClockMhz', 'coreClockMhz');
  const mMhz = pick('memClockMhz', 'memClockMhz');
  const pwrW = pick('powerWatts', 'powerDrawWatts');
  const pwrLim = pick('powerLimitWatts', 'powerLimitWatts');
  const tempC = pick('tempC', 'tempC');
  const fanP = pick('fanPct', 'fanSpeedPct');
  const pstate = pick('pstate', 'pstate');
  const gUtil = pick('gpuUtilPct', 'gpuUtilizationPct');
  const cOff = pick('coreOffsetMhz', 'coreClockOffsetMhz');
  const mOff = pick('memOffsetMhz', 'memClockOffsetMhz');
  const maxCap = pick('maxLockedClockMhz', 'maxLockedClockMhz');

  const mk = (lbl, val, sub, tone) => {{
    const t = document.createElement('div');
    t.className = 'ab-tile' + (tone ? (' ' + tone) : '');
    const l = document.createElement('div'); l.className = 'ab-lbl'; l.textContent = lbl;
    const v = document.createElement('div'); v.className = 'ab-val'; v.textContent = val;
    const s = document.createElement('div'); s.className = 'ab-sub'; s.textContent = sub;
    t.appendChild(l); t.appendChild(v); t.appendChild(s);
    return t;
  }};
  const frag = document.createDocumentFragment();
  const cVal = cMhz != null ? (Math.round(Number(cMhz)).toLocaleString() + ' MHz') : '-- MHz';
  const cOffN = Number(cOff || 0);
  const cSub = (cOffN !== 0 ? ((cOffN > 0 ? '+' : '') + cOffN + ' MHz') : 'Offset 0') +
    (maxCap ? (' • Cap ' + maxCap) : ' • Unlocked');
  frag.appendChild(mk('Core Clock', cVal, cSub, liveActive ? 'pos' : ''));

  const pVal = (pwrW != null ? (Number(pwrW).toFixed(0) + ' W') : '-- W') +
    (tempC != null ? (' • ' + Math.round(Number(tempC)) + '°C') : '');
  const pSub = (pwrLim ? ('Limit ' + Math.round(Number(pwrLim)) + 'W') : 'Limit --') +
    (fanP != null ? (' • Fan ' + Math.round(Number(fanP)) + '%') : '');
  frag.appendChild(mk('Power & Temp', pVal, pSub, (tempC != null && Number(tempC) >= 82) ? 'warn' : (liveActive ? 'pos' : '')));

  const mVal = mMhz != null ? (Math.round(Number(mMhz)).toLocaleString() + ' MHz') : '-- MHz';
  const mOffN = Number(mOff || 0);
  const mSub = mOffN !== 0 ? ('Offset ' + (mOffN > 0 ? '+' : '') + mOffN + ' MHz') : 'GDDR7 Stock (+0)';
  frag.appendChild(mk('GDDR7 Memory', mVal, mSub, mOffN > 0 ? 'pos' : ''));

  const psTxt = pstate != null ? ('P' + pstate) : (liveActive ? 'ACTIVE' : 'IDLE');
  const uTxt = gUtil != null ? (Math.round(Number(gUtil)) + '% GPU') : (liveActive ? 'Under Load' : 'Standby');
  const stVal = (liveActive ? '● ' : '○ ') + psTxt + ' • ' + uTxt;
  let stSub = liveActive ? 'Streaming 1s live telemetry' : 'Tap Refresh or Start Finder';
  if (glive && glive.active && Number(glive.stepTargetSec || 0) > 0) {{
    stSub = 'Step ' + Number(glive.stepElapsedSec || 0).toFixed(0) + 's / ' + Number(glive.stepTargetSec || 0).toFixed(0) + 's';
  }} else if (glive && glive.active && Number(glive.runElapsedSec || 0) > 0) {{
    stSub = 'Elapsed ' + fmtSecsCompact(glive.runElapsedSec);
  }}
  frag.appendChild(mk('Status / Load', stVal, stSub, liveActive ? 'pos' : ''));
  grid.replaceChildren(frag);
}}
function renderGpuPhaseChips(phaseIdx, gStatus) {{
  const wrap = document.getElementById('gpuPhaseChips');
  if (!wrap) return;
  const labels = ['P0 Stock', 'P1 V/F', 'P2 Transients', 'P3 GDDR7', 'P4 Soak'];
  const frag = document.createDocumentFragment();
  labels.forEach((lbl, idx) => {{
    const sp = document.createElement('span');
    let cls = 'phase-chip';
    if (gStatus === 'COMPLETED' || (gStatus === 'RUNNING' && idx < phaseIdx)) {{
      cls += ' done';
    }} else if (gStatus === 'RUNNING' && idx === phaseIdx) {{
      cls += ' active';
    }} else if (gStatus === 'ABORTED' && idx === phaseIdx) {{
      cls += ' bad';
    }}
    sp.className = cls;
    sp.textContent = lbl;
    frag.appendChild(sp);
  }});
  wrap.replaceChildren(frag);
}}
function renderPreflightWizard(d) {{
  const card = document.getElementById('preflightCard');
  const listEl = document.getElementById('preflightList');
  if (!card || !listEl) return;
  const st = d.state || null;
  const ar = d.autoResume || null;
  const ld = String(d.kernelLockdown || 'none').toLowerCase();
  const ldBlocked = (ld === 'integrity' || ld === 'confidentiality') && !d.smuDevicePresent;
  const isCleanIdle = (!st || !st.status || st.status === 'IDLE') && !(ar && ar.active) && !d.runnerAlive && !ldBlocked && d.usbWritable !== false;
  const show = Boolean(d.showPreflightWizard) && isCleanIdle;
  if (!show || !d.preflight || !Array.isArray(d.preflight.items)) {{
    card.style.display = 'none';
    return;
  }}
  card.style.display = 'block';
  const pf = d.preflight;
  const pill = document.getElementById('preflightStatusPill');
  if (pf.hasWarnings) {{
    pill.textContent = 'Check BIOS';
    pill.className = 'pill warn';
  }} else {{
    pill.textContent = 'All Ready';
    pill.className = 'pill ok';
  }}
  const sub = document.getElementById('preflightSub');
  sub.textContent = (pf.vendor || 'AM5') + ' BIOS (' + (pf.entryKey || 'Del / F2') + ') • Auto-skips on crash-recovery reboots.';
  const hash = JSON.stringify(pf.items);
  if (hash === lastPreflightHash && listEl.children.length > 0) return;
  lastPreflightHash = hash;
  const frag = document.createDocumentFragment();
  for (const it of pf.items) {{
    const row = document.createElement('div');
    row.className = 'pf-item' + (it.status === 'warn' ? ' warn' : '');
    const top = document.createElement('div');
    top.className = 'pf-row';
    const title = document.createElement('div');
    title.className = 'pf-title';
    title.textContent = String(it.title || '');
    const badge = document.createElement('span');
    badge.className = 'pill' + (it.status === 'ok' ? ' ok' : (it.status === 'warn' ? ' warn' : ''));
    badge.textContent = String(it.badge || '');
    top.appendChild(title);
    top.appendChild(badge);
    row.appendChild(top);
    const desc = document.createElement('div');
    desc.className = 'pf-desc';
    desc.textContent = String(it.detail || '');
    row.appendChild(desc);
    if (it.biosPath) {{
      const crumb = document.createElement('div');
      crumb.className = 'bios-crumb';
      crumb.textContent = String(it.biosPath);
      row.appendChild(crumb);
    }}
    if (it.interactive && it.id === 'telemetry_leaderboard') {{
      const lbl = document.createElement('label');
      lbl.className = 'pf-toggle';
      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.id = 'preflightTelemetryToggle';
      cb.checked = Boolean(it.optedIn);
      cb.addEventListener('change', () => setTelemetryConsentUi(cb.checked));
      const sp = document.createElement('span');
      sp.textContent = 'Auto-rank my CPU globally when Wi-Fi is connected';
      lbl.appendChild(cb);
      lbl.appendChild(sp);
      row.appendChild(lbl);
    }}
    frag.appendChild(row);
  }}
  listEl.replaceChildren(frag);
}}
async function setTelemetryConsentUi(optedIn) {{
  const msgEl = document.getElementById('msgLine');
  try {{
    const r = await fetch('/api/telemetry/consent', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{optedIn: Boolean(optedIn)}})
    }});
    const j = await r.json();
    if (j.ok) {{
      msgEl.style.color = 'var(--ok)';
      msgEl.textContent = optedIn
        ? 'Anonymous Silicon Lottery global ranking enabled (auto-syncs when Wi-Fi connects).'
        : 'Anonymous Silicon Lottery global ranking disabled (stays 100% offline).';
      lastPreflightHash = '';
      poll();
    }} else {{
      msgEl.style.color = 'var(--warn)';
      msgEl.textContent = 'Could not update telemetry consent: ' + (j.message || j.error || 'error');
    }}
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'Telemetry consent request failed: ' + e;
  }}
}}
async function syncLotteryNow() {{
  const msgEl = document.getElementById('msgLine');
  msgEl.style.color = 'var(--acc)';
  msgEl.textContent = 'Syncing anonymous Silicon Lottery rank with global D1 leaderboard...';
  try {{
    const r = await fetch('/api/telemetry/sync', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{forceConsent: false}})
    }});
    const j = await r.json();
    if (j.ok && j.siliconLottery) {{
      msgEl.style.color = 'var(--ok)';
      msgEl.textContent = 'Live global rank updated: ' + j.siliconLottery.tier + ' (Top ' + j.siliconLottery.topPercent + '%).';
      poll();
    }} else {{
      msgEl.style.color = 'var(--warn)';
      msgEl.textContent = 'Leaderboard sync deferred (' + (j.reason || j.error || 'offline') + ').';
    }}
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'Leaderboard sync failed: ' + e;
  }}
}}
function renderLotteryBanner(d, st) {{
  const wrap = document.getElementById('lotteryBanner');
  if (!wrap) return;
  const lot = d.siliconLottery || (st && st.siliconLottery) || null;
  if (!lot || !lot.tier || lot.percentile == null) {{
    wrap.style.display = 'none';
    return;
  }}
  wrap.style.display = 'flex';
  const pct = Number(lot.percentile);
  const topPct = Number(lot.topPercent != null ? lot.topPercent : Math.max(1, 100 - pct));
  document.getElementById('lotteryTierLine').textContent =
    String(lot.tier) + ' • Top ' + topPct + '% (' + pct + 'th pct)';
  const isLive = String(lot.source || '') === 'live-d1-cohort';
  const sampleN = Number(lot.sampleSize != null ? lot.sampleSize : (lot.liveSampleCount || 0));
  const pill = document.getElementById('lotterySourcePill');
  const sub = document.getElementById('lotteryCohortSub');
  const syncBtn = document.getElementById('btnSyncLottery');
  const optedIn = Boolean(d.telemetryConsent && d.telemetryConsent.optedIn);
  if (isLive) {{
    pill.textContent = sampleN > 0 ? ('Live Global Cohort (' + sampleN + ' chips)') : 'Live Global Cohort';
    pill.className = 'pill ok';
    sub.textContent = String(lot.cohortLabel || lot.cohort || 'Global AM5 D1 Cohort') + ' • Synced';
    syncBtn.style.display = 'none';
  }} else {{
    pill.textContent = 'Offline AM5 Prior';
    pill.className = 'pill';
    sub.textContent = optedIn
      ? 'Auto-syncs to Live Global Cohort once Wi-Fi/LAN is connected.'
      : (String(lot.cohortLabel || lot.cohort || 'AM5 Reference Cohort') + ' • Opt in to rank globally');
    syncBtn.style.display = optedIn ? '' : 'none';
  }}
}}
function renderSeedSelector(d) {{
  const sel = document.getElementById('seedSel');
  if (!sel) return;
  const st = d.state || null;
  const isIdle = (!st || !st.status || st.status === 'IDLE') && !d.runnerAlive && !(d.autoResume && d.autoResume.active);
  const matches = Array.isArray(d.matchingProfiles) ? d.matchingProfiles : [];
  if (!isIdle || matches.length === 0) {{
    sel.style.display = 'none';
    return;
  }}
  sel.style.display = '';
  const listHash = JSON.stringify(matches.map(m => [m.id, m.tuningProfile, m.recommendedSeedMode, m.vfShiftCo]));
  if (listHash === lastSeedListHash) return;
  lastSeedListHash = listHash;
  const prevVal = sel.value;
  const frag = document.createDocumentFragment();
  const defOpt = document.createElement('option');
  defOpt.value = '';
  defOpt.textContent = 'Fresh Start (Phases 0-7)';
  frag.appendChild(defOpt);
  for (const m of matches) {{
    const opt = document.createElement('option');
    opt.value = String(m.id || '');
    opt.dataset.mode = String(m.recommendedSeedMode || 'deepen');
    if (m.recommendedSeedMode === 'bclk_shift') {{
      const sh = Number(m.vfShiftCo || 0);
      opt.textContent = 'BCLK Shift: ' + m.tuningProfile + ' (' + (sh >= 0 ? '+' : '') + sh + ' CO)';
    }} else {{
      opt.textContent = 'Deepen ' + m.tuningProfile + ' (Skip Ph 0-3)';
    }}
    frag.appendChild(opt);
  }}
  sel.replaceChildren(frag);
  if (prevVal) sel.value = prevVal;
}}
function toggleGpuLab() {{
  gpuLabUserToggled = true;
  gpuLabExpanded = !gpuLabExpanded;
  const body = document.getElementById('gpuLabBody');
  const btn = document.getElementById('btnToggleGpuLab');
  if (body) body.style.display = gpuLabExpanded ? 'block' : 'none';
  if (btn) btn.textContent = gpuLabExpanded ? 'Hide Lab' : 'Open Lab';
  if (gpuLabExpanded && !gpuLabProbedOnce) {{
    gpuLabProbedOnce = true;
    fetch('/api/gpu/status', {{cache:'no-store'}}).then(() => poll()).catch(() => {{}});
  }}
}}
function renderGpuLab(d) {{
  const card = document.getElementById('gpuLabCard');
  if (!card) return;
  const st = d.state || null;
  const stStr = String((st && st.status) || 'IDLE');
  const ar = d.autoResume || null;
  const bab = d.benchAb || null;
  const gs = d.gpuStatus || {{}};
  const gst = gs.gpuDiscoveryState || null;
  const glive = gs.gpuLive || null;
  const gpuAlive = Boolean(gs.gpuRunnerAlive);
  const finderAlive = (gs.gpuFinderAlive !== undefined) ? Boolean(gs.gpuFinderAlive) : gpuAlive;
  const stressActive = Boolean(gs.gpuStressInFlight) || gpuStressOpInFlight;
  const effRunning = finderAlive || Boolean(glive && glive.active && glive.mode === 'finder');
  const gpuAborted = Boolean(gst && gst.status === 'ABORTED' && !effRunning);
  const ld = String(d.kernelLockdown || 'none').toLowerCase();
  const ldBlocked = (ld === 'integrity' || ld === 'confidentiality') && !d.smuDevicePresent;
  const allowedState = (activeView === 'gpu') || ((gpuAlive || stStr === 'IDLE' || stStr === 'COMPLETED') && !d.runnerAlive && !(ar && ar.active) && !(bab && bab.active) && !ldBlocked && d.usbWritable !== false);

  const tabGpu = document.getElementById('tabGpuView');
  if (tabGpu) {{
    if (effRunning) {{
      const tabPct = Math.max(1, Math.round(Number((gst && gst.percentComplete) || (glive && glive.percentComplete) || 1)));
      const tabW = (glive && glive.powerWatts != null) ? (Math.round(Number(glive.powerWatts)) + 'W') : (tabPct + '%');
      tabGpu.textContent = 'GPU ⚡ ' + (tabPct > 3 ? (tabPct + '%') : tabW);
      tabGpu.classList.add('gpu-live');
    }} else if (stressActive) {{
      const tabW = (glive && glive.powerWatts != null) ? (Math.round(Number(glive.powerWatts)) + 'W') : 'Stress';
      tabGpu.textContent = 'GPU ⚡ ' + tabW;
      tabGpu.classList.add('gpu-live');
    }} else {{
      tabGpu.textContent = 'GPU Tuning';
      tabGpu.classList.remove('gpu-live');
    }}
  }}

  if (!allowedState) {{
    card.style.display = 'none';
    return;
  }}
  card.style.display = 'block';
  if ((activeView === 'gpu' || gpuAlive || gpuAborted) && !gpuLabExpanded && (!gpuLabUserToggled || activeView === 'gpu')) {{
    gpuLabExpanded = true;
    const body = document.getElementById('gpuLabBody');
    const btn = document.getElementById('btnToggleGpuLab');
    if (body) body.style.display = 'block';
    if (btn) btn.textContent = 'Hide Lab';
  }}

  const primary = gs.primaryGpu || null;
  const sumEl = document.getElementById('gpuLabSummary');
  const expEl = document.getElementById('gpuLabExplain');
  const modePill = document.getElementById('gpuModePill');
  const liveReady = Boolean(primary && primary.liveTuningAvailable);
  if (primary) {{
    sumEl.textContent = primary.gpuName + ' (' + primary.pciDeviceId + ' • ' + (primary.activeDriver || 'unbound') + ')';
    expEl.textContent = String(primary.explanation || 'Craft and save a .uvgpu.json profile to USB for Windows Undervolty import.');
    if (modePill) {{
      modePill.style.display = '';
      modePill.textContent = liveReady ? 'Live Tuning Ready' : 'Probe Only';
      modePill.className = 'pill ' + (liveReady ? 'ok' : '');
    }}
  }} else {{
    sumEl.textContent = 'No discrete PCI GPU detected • Offline .uvgpu.json profile builder ready';
    expEl.textContent = 'Craft an experimental .uvgpu.json profile here and save it to USB for Windows Undervolty nvml.dll / amdgpu import.';
    if (modePill) modePill.style.display = 'none';
  }}

  renderGpuBootDiagBanner(primary, gs);
  renderGpuLiveKpis(primary, glive, effRunning, stressActive);

  const badgesEl = document.getElementById('gpuEngineBadges');
  if (badgesEl) {{
    const sc = gs.stressCapabilities || {{}};
    const bFrag = document.createDocumentFragment();
    const addBadge = (txt, okFlag) => {{
      const sp = document.createElement('span');
      sp.className = 'pill' + (okFlag ? ' ok' : '');
      sp.textContent = txt;
      bFrag.appendChild(sp);
    }};
    addBadge(gs.gpuRuntimeMounted ? 'GPU Runtime: RAM' : 'GPU Runtime: Absent', Boolean(gs.gpuRuntimeMounted));
    if (primary && primary.nvmlAvailable) addBadge('NVML v1', true);
    if (sc.cudaAvailable) addBadge(sc.tensorCoresSupported ? 'CUDA + Tensor' : 'CUDA PTX', true);
    if (sc.vulkanComputeFallback && !sc.cudaAvailable) addBadge('Vulkan Compute', true);
    if (sc.vulkan3dSupported) addBadge('Vulkan 3D', true);
    if (sc.rtCoresSupported) addBadge('Vulkan RT', true);
    badgesEl.replaceChildren(bFrag);
  }}

  const btnStart = document.getElementById('btnStartGpuFinder');
  const btnStop = document.getElementById('btnStopGpuFinder');
  const btnReset = document.getElementById('btnResetGpuStock');
  const btnRefresh = document.getElementById('btnRefreshGpuTel');
  const btnComb = document.getElementById('btnGpuStressComb');
  const btnTrans = document.getElementById('btnGpuStressTrans');
  const btnVram = document.getElementById('btnGpuStressVram');
  const runPill = document.getElementById('gpuRunStatusPill');
  const runBox = document.getElementById('gpuRunBox');
  const progBar = document.getElementById('gpuProgBar');
  const runMetaEl = document.getElementById('gpuRunMeta');
  const stageEl = document.getElementById('gpuStageLabel');
  const abortBox = document.getElementById('gpuAbortBox');
  const abGrid = document.getElementById('gpuAbGrid');
  const stepWrap = document.getElementById('gpuStepWrap');
  const stepRows = document.getElementById('gpuStepRows');

  const stressBusy = finderAlive || stressActive;
  lastGpuFinderAlive = finderAlive;
  if (btnStart) {{
    btnStart.style.display = finderAlive ? 'none' : '';
    btnStart.disabled = stressBusy;
  }}
  if (btnStop) btnStop.style.display = finderAlive ? '' : 'none';
  if (btnReset) btnReset.disabled = stressActive;
  if (btnRefresh) btnRefresh.disabled = stressBusy;
  if (btnComb) btnComb.disabled = stressBusy;
  if (btnTrans) btnTrans.disabled = stressBusy;
  if (btnVram) btnVram.disabled = stressBusy;

  if (stressActive && glive && glive.active && glive.mode === 'standalone_stress') {{
    const sMsgEl = document.getElementById('gpuStressMsg');
    if (sMsgEl) {{
      const bits = [];
      if (Number(glive.stepTargetSec || 0) > 0) {{
        bits.push(Number(glive.stepElapsedSec || 0).toFixed(1) + 's/' + Number(glive.stepTargetSec || 0).toFixed(1) + 's');
      }}
      if (glive.powerWatts != null) bits.push(Number(glive.powerWatts).toFixed(0) + ' W');
      if (glive.coreClockMhz != null) bits.push(Math.round(Number(glive.coreClockMhz)) + ' MHz');
      if (glive.tempC != null) bits.push(Math.round(Number(glive.tempC)) + '°C');
      sMsgEl.style.color = 'var(--acc)';
      sMsgEl.textContent = (glive.stageLabel || ('Running ' + String(glive.op || 'stress'))) + (bits.length ? (' • ' + bits.join(' • ')) : '');
    }}
  }}

  if ((gst && gst.status) || effRunning) {{
    const gStatus = effRunning ? 'RUNNING' : String(gst.status);
    const phaseIdx = Number((effRunning && glive && glive.mode === 'finder' && glive.phaseIndex != null) ? glive.phaseIndex : ((gst && gst.phaseIndex) || 0));
    renderGpuPhaseChips(phaseIdx, gStatus);
    if (runPill) {{
      runPill.textContent = gStatus;
      runPill.className = 'pill ' + (gStatus === 'COMPLETED' || gStatus === 'RUNNING' ? 'ok' : (gStatus === 'ABORTED' ? 'bad' : 'warn'));
    }}
    if (runBox) runBox.style.display = 'block';
    const rawPct = Number((gst && gst.percentComplete != null) ? gst.percentComplete : ((glive && glive.percentComplete) || 2));
    const dispPct = effRunning ? Math.max(2, Math.min(100, rawPct)) : Math.max(0, Math.min(100, rawPct));
    if (progBar) progBar.style.width = dispPct + '%';
    if (runMetaEl) {{
      if (effRunning) {{
        const mParts = [dispPct.toFixed(0) + '%'];
        if (glive && Number(glive.runElapsedSec || 0) > 0) mParts.push('Elapsed ' + fmtSecsCompact(glive.runElapsedSec));
        if (glive && glive.active && Number(glive.stepTargetSec || 0) > 0) {{
          mParts.push('Step ' + Number(glive.stepElapsedSec || 0).toFixed(0) + 's/' + Number(glive.stepTargetSec || 0).toFixed(0) + 's');
        }}
        if (glive && glive.powerWatts != null) mParts.push(Number(glive.powerWatts).toFixed(0) + ' W');
        if (glive && glive.coreClockMhz != null) mParts.push(Math.round(Number(glive.coreClockMhz)) + ' MHz');
        runMetaEl.textContent = mParts.join(' • ');
        runMetaEl.style.display = 'block';
      }} else {{
        runMetaEl.textContent = '';
        runMetaEl.style.display = 'none';
      }}
    }}
    const stageTxt = String(
      (effRunning && glive && glive.mode === 'finder' && glive.stageLabel)
        ? glive.stageLabel
        : ((gst && (gst.stageLabel || gst.currentPhase)) || 'Phase 0/4: Starting GPU Undervolt Finder & initializing CUDA/Vulkan engines...')
    );
    if (stageEl) stageEl.textContent = stageTxt;
    if (abortBox) {{
      if (gStatus === 'ABORTED' && gst && gst.abortReason) {{
        abortBox.style.display = 'block';
        abortBox.textContent = 'GPU Finder Aborted: ' + String(gst.abortReason);
      }} else {{
        abortBox.style.display = 'none';
      }}
    }}
    if (abGrid) {{
      if (gStatus === 'COMPLETED' && gst && gst.recommended && gst.delta) {{
        abGrid.style.display = 'grid';
        const rec = gst.recommended;
        const del = gst.delta;
        const tun = gst.tuned || {{}};
        const frag = document.createDocumentFragment();
        const mk = (l, v, s, tone) => {{
          const t = document.createElement('div');
          t.className = 'ab-tile' + (tone ? (' ' + tone) : '');
          const le = document.createElement('div'); le.className = 'ab-lbl'; le.textContent = l;
          const ve = document.createElement('div'); ve.className = 'ab-val'; ve.textContent = v;
          const se = document.createElement('div'); se.className = 'ab-sub'; se.textContent = s;
          t.appendChild(le); t.appendChild(ve); t.appendChild(se);
          return t;
        }};
        const co = Number(rec.coreClockOffsetMhz || 0);
        const capStr = rec.maxLockedClockMhz ? ('Cap ' + rec.maxLockedClockMhz + ' MHz') : 'Unlocked';
        frag.appendChild(mk('Core V/F', (co >= 0 ? '+' : '') + co + ' MHz', capStr + ' • Mem +' + Number(rec.memClockOffsetMhz || 0) + ' MHz', 'pos'));
        const pwD = Number(del.powerDeltaWatts || 0);
        const tmpD = Number(del.tempDeltaC || 0);
        frag.appendChild(mk('Power / Temp', (pwD > 0 ? '+' : '') + pwD.toFixed(1) + ' W', (tmpD > 0 ? '+' : '') + tmpD.toFixed(1) + '°C • ' + Number(tun.powerWatts || 0).toFixed(0) + 'W load', pwD <= 1 ? 'pos' : ''));
        const pfD = Number(del.perfDeltaPct || 0);
        frag.appendChild(mk('Compute / 3D', (pfD >= 0 ? '+' : '') + pfD.toFixed(2) + '%', Number(tun.computeGflops || 0).toFixed(0) + ' GFLOPS', pfD >= -1 ? 'pos' : 'warn'));
        const bwD = Number(del.vramBandwidthDeltaPct || 0);
        frag.appendChild(mk('GDDR7 BW', Number(tun.vramBandwidthGbs || 0).toFixed(1) + ' GB/s', (bwD >= 0 ? '+' : '') + bwD.toFixed(1) + '% vs stock', bwD >= 0 ? 'pos' : 'warn'));
        abGrid.replaceChildren(frag);
      }} else {{
        abGrid.style.display = 'none';
      }}
    }}
    if (stepWrap && stepRows) {{
      const steps = (gst && Array.isArray(gst.steps)) ? gst.steps.slice(-8) : [];
      if (steps.length > 0) {{
        stepWrap.style.display = 'block';
        const sFrag = document.createDocumentFragment();
        for (const sp of steps) {{
          const tr = document.createElement('tr');
          const vals = [
            'P' + String(sp.phaseIndex ?? 0),
            (Number(sp.coreOffsetMhz || 0) >= 0 ? '+' : '') + String(sp.coreOffsetMhz || 0),
            (Number(sp.memOffsetMhz || 0) >= 0 ? '+' : '') + String(sp.memOffsetMhz || 0),
            String(sp.outcome || ''),
            sp.coreClockMhz ? (sp.coreClockMhz + ' MHz') : '--',
            sp.powerWatts ? (Number(sp.powerWatts).toFixed(0) + ' W') : '--',
            sp.tempC ? (Number(sp.tempC).toFixed(0) + '°C') : '--',
            sp.vramBandwidthGbs ? (Number(sp.vramBandwidthGbs).toFixed(1) + ' GB/s') : '--',
          ];
          for (const v of vals) {{
            const td = document.createElement('td');
            td.textContent = v;
            tr.appendChild(td);
          }}
          sFrag.appendChild(tr);
        }}
        stepRows.replaceChildren(sFrag);
      }} else {{
        stepWrap.style.display = 'none';
      }}
    }}
  }} else {{
    renderGpuPhaseChips(0, 'IDLE');
    if (runPill) {{ runPill.textContent = 'IDLE'; runPill.className = 'pill'; }}
    if (runBox) runBox.style.display = 'none';
    if (runMetaEl) {{ runMetaEl.textContent = ''; runMetaEl.style.display = 'none'; }}
  }}

  const saved = Array.isArray(gs.savedGpuProfiles) ? gs.savedGpuProfiles : [];
  const savedEl = document.getElementById('gpuSavedList');
  if (savedEl) {{
    if (saved.length > 0) {{
      const sf = document.createDocumentFragment();
      const lbl = document.createElement('span');
      lbl.textContent = 'Saved on USB (' + saved.length + '): ';
      sf.appendChild(lbl);
      saved.slice(0, 4).forEach((p, idx) => {{
        if (idx > 0) sf.appendChild(document.createTextNode(' • '));
        const a = document.createElement('a');
        a.href = '/api/gpu/export/' + encodeURIComponent(String(p.filename || ''));
        a.style.color = '#7dd3fc';
        a.textContent = String(p.filename || '');
        sf.appendChild(a);
      }});
      savedEl.replaceChildren(sf);
    }} else {{
      savedEl.textContent = 'No .uvgpu.json profiles saved on USB yet.';
    }}
  }}
}}
async function startGpuFinder() {{
  const msgEl = document.getElementById('gpuLabMsg');
  msgEl.style.color = 'var(--acc)';
  msgEl.textContent = 'Starting 5-phase GPU Undervolt Finder...';
  try {{
    const r = await fetch('/api/gpu/start', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{
        goalPreset: document.getElementById('gpuPresetSel')?.value || 'SweetSpot',
        tuneProfile: document.getElementById('gpuProfileSel')?.value || 'Standard',
      }})
    }});
    const j = await r.json();
    msgEl.style.color = j.ok ? 'var(--ok)' : 'var(--warn)';
    msgEl.textContent = j.ok ? (j.message || 'GPU Finder started.') : ('Error: ' + (j.message || j.error));
    if (j.ok) {{
      const runPill = document.getElementById('gpuRunStatusPill');
      const runBox = document.getElementById('gpuRunBox');
      const progBar = document.getElementById('gpuProgBar');
      const stageEl = document.getElementById('gpuStageLabel');
      if (runPill) {{ runPill.textContent = 'RUNNING'; runPill.className = 'pill ok'; }}
      if (runBox) runBox.style.display = 'block';
      if (progBar) progBar.style.width = '2%';
      if (stageEl) stageEl.textContent = 'Phase 0/4: Probing GPU driver & initializing CUDA/Vulkan engines...';
    }}
    poll();
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'GPU start failed: ' + e;
  }}
}}
async function stopGpuFinder() {{
  const msgEl = document.getElementById('gpuLabMsg');
  msgEl.style.color = 'var(--warn)';
  msgEl.textContent = 'Stopping GPU Finder & resetting GPU to stock...';
  try {{
    const r = await fetch('/api/gpu/stop', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{}})
    }});
    const j = await r.json();
    msgEl.textContent = j.message || 'Stop requested.';
    poll();
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'GPU stop failed: ' + e;
  }}
}}
async function resetGpuStock() {{
  const msgEl = document.getElementById('gpuLabMsg');
  msgEl.style.color = 'var(--acc)';
  msgEl.textContent = 'Resetting GPU clocks & power limit to stock (0/0)...';
  try {{
    const r = await fetch('/api/gpu/reset', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{}})
    }});
    const j = await r.json();
    msgEl.style.color = j.ok ? 'var(--ok)' : 'var(--warn)';
    msgEl.textContent = j.message || (j.ok ? 'GPU reset to stock.' : ('Error: ' + j.error));
    poll();
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'GPU reset failed: ' + e;
  }}
}}
async function runGpuStressOp(op) {{
  if (gpuStressOpInFlight) return;
  const stressBtns = [
    document.getElementById('btnGpuStressComb'),
    document.getElementById('btnGpuStressTrans'),
    document.getElementById('btnGpuStressVram'),
  ];
  const btnStart = document.getElementById('btnStartGpuFinder');
  const btnReset = document.getElementById('btnResetGpuStock');
  gpuStressOpInFlight = true;
  for (const b of stressBtns) {{ if (b) b.disabled = true; }}
  if (btnStart) btnStart.disabled = true;
  if (btnReset) btnReset.disabled = true;
  const msgEl = document.getElementById('gpuStressMsg');
  msgEl.style.color = 'var(--acc)';
  msgEl.textContent = 'Running GPU stress op (' + op + ')...';
  try {{
    const r = await fetch('/api/gpu/stress', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{op, durationMs: 4000, pulses: 6, passes: 12}})
    }});
    const j = await r.json();
    const res = j.result || {{}};
    const m = res.metrics || {{}};
    if (j.ok) {{
      msgEl.style.color = 'var(--ok)';
      if (op === 'vram') {{
        msgEl.textContent = 'GDDR7 PASS: ' + Number(m.vramBandwidthGbs || 0).toFixed(1) + ' GB/s • Checksum clean';
      }} else {{
        msgEl.textContent = op.toUpperCase() + ' PASS: ' + Number(m.computeGflops || 0).toFixed(0) + ' GFLOPS' +
          (m.renderScoreFps ? (' • ' + Number(m.renderScoreFps).toFixed(0) + ' 3D FPS') : '') +
          (res.rtMraysPerSec ? (' • ' + Number(res.rtMraysPerSec).toFixed(0) + ' MRays/s') : '');
      }}
    }} else {{
      msgEl.style.color = 'var(--bad)';
      msgEl.textContent = 'GPU stress ' + op + ' failed: ' + (res.failureReason || j.message || j.error || 'error');
    }}
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'GPU stress request failed: ' + e;
  }} finally {{
    gpuStressOpInFlight = false;
    await poll();
    if (pollFailures > 0 && !gpuStressOpInFlight) {{
      for (const b of stressBtns) {{ if (b) b.disabled = lastGpuFinderAlive; }}
      if (btnStart) btnStart.disabled = lastGpuFinderAlive;
      if (btnReset) btnReset.disabled = false;
    }}
  }}
}}
async function saveGpuLabProfile() {{
  const msgEl = document.getElementById('gpuLabMsg');
  msgEl.style.color = 'var(--acc)';
  msgEl.textContent = 'Saving experimental .uvgpu.json profile to USB...';
  const numOrNull = (id) => {{
    const raw = (document.getElementById(id)?.value || '').trim();
    if (!raw) return null;
    const n = Number(raw);
    return Number.isFinite(n) ? n : null;
  }};
  try {{
    const r = await fetch('/api/gpu/export', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{
        coreClockOffsetMhz: numOrNull('gpuCoreOff') ?? 0,
        maxLockedClockMhz: numOrNull('gpuMaxLock'),
        memClockOffsetMhz: numOrNull('gpuMemOff') ?? 0,
        powerLimitWatts: numOrNull('gpuPowerW'),
        notes: (document.getElementById('gpuNotes')?.value || '').trim(),
      }})
    }});
    const j = await r.json();
    if (j.ok) {{
      msgEl.style.color = 'var(--ok)';
      msgEl.textContent = 'Saved ' + j.filename + ' to USB profiles/ (auto-imports in Windows Undervolty).';
      poll();
    }} else {{
      msgEl.style.color = 'var(--warn)';
      msgEl.textContent = 'Save failed: ' + (j.message || j.error || 'error');
    }}
  }} catch (e) {{
    msgEl.style.color = 'var(--bad)';
    msgEl.textContent = 'GPU export request failed: ' + e;
  }}
}}
function fmtOpsCompact(ops) {{
  const v = Number(ops || 0);
  if (v >= 1e6) return (v / 1e6).toFixed(2) + 'M';
  if (v >= 1e3) return Math.round(v / 1e3) + 'k';
  return String(Math.round(v));
}}
function renderAbGrid(gridEl, titleEl, ab) {{
  if (!gridEl || !ab) return;
  if (titleEl) {{
    const csNote = ab.curveShaperSpec ? (' • CS ' + ab.curveShaperSpec) : '';
    titleEl.textContent = 'Stock (CO=0) vs. Tuned A/B' + csNote;
  }}
  const frag = document.createDocumentFragment();
  const makeTile = (lbl, val, sub, tone) => {{
    const tile = document.createElement('div');
    tile.className = 'ab-tile' + (tone ? (' ' + tone) : '');
    const l = document.createElement('div');
    l.className = 'ab-lbl';
    l.textContent = lbl;
    const v = document.createElement('div');
    v.className = 'ab-val';
    v.textContent = val;
    const s = document.createElement('div');
    s.className = 'ab-sub';
    s.textContent = sub;
    tile.appendChild(l);
    tile.appendChild(v);
    tile.appendChild(s);
    return tile;
  }};
  const acPct = Number(ab.allCoreDeltaPct || 0);
  frag.appendChild(makeTile(
    'All-Core Gain',
    (acPct >= 0 ? '+' : '') + acPct.toFixed(2) + '%',
    fmtOpsCompact(ab.baseAllCoreOps) + ' -> ' + fmtOpsCompact(ab.finalAllCoreOps) + ' ops/s',
    acPct >= 0 ? 'pos' : 'warn'
  ));
  const mhzD = Number(ab.effMhzDelta || 0);
  const bMhz = Number(ab.baseEffMhz || 0);
  const fMhz = Number(ab.finalEffMhz || 0);
  frag.appendChild(makeTile(
    'Sustained Clock',
    (bMhz > 0 && fMhz > 0) ? ((mhzD >= 0 ? '+' : '') + Math.round(mhzD) + ' MHz') : '--',
    (bMhz > 0 && fMhz > 0) ? (Math.round(bMhz).toLocaleString() + ' -> ' + Math.round(fMhz).toLocaleString() + ' MHz') : 'Clock telemetry N/A',
    (bMhz > 0 && fMhz > 0) ? (mhzD >= 0 ? 'pos' : 'warn') : ''
  ));
  const tD = Number(ab.tempDeltaC || 0);
  const bT = Number(ab.baseTempC || 0);
  const fT = Number(ab.finalTempC || 0);
  const vidD = ab.loadVidDeltaMv;
  let tSub = (bT > 0 && fT > 0) ? (bT.toFixed(1) + '°C -> ' + fT.toFixed(1) + '°C') : 'Thermal telemetry N/A';
  if (vidD != null && Number.isFinite(Number(vidD))) {{
    tSub += ' • VID ' + (Number(vidD) > 0 ? '+' : '') + Math.round(Number(vidD)) + ' mV';
  }}
  frag.appendChild(makeTile(
    'Peak Temp',
    (bT > 0 && fT > 0) ? ((tD > 0 ? '+' : '') + tD.toFixed(1) + '°C') : '--',
    tSub,
    (bT > 0 && fT > 0) ? (tD <= 0.5 ? 'pos' : 'warn') : ''
  ));
  if (ab.hasSingleCore) {{
    const scIdx = ab.singleCoreIndex ?? 0;
    const scPct = Number(ab.singleCoreDeltaPct || 0);
    const bScM = Number(ab.baseSingleEffMhz || 0);
    const fScM = Number(ab.finalSingleEffMhz || 0);
    const scMd = Number(ab.singleEffMhzDelta || 0);
    const pkM = Number(ab.peakSingleCoreMhz || 0);
    const pkIdx = Number(ab.peakSingleCoreIndex ?? scIdx);
    let scSub = (bScM > 0 && fScM > 0)
      ? (Math.round(bScM).toLocaleString() + ' -> ' + Math.round(fScM).toLocaleString() + ' MHz (' + (scMd >= 0 ? '+' : '') + Math.round(scMd) + ')')
      : (fmtOpsCompact(ab.baseSingleCoreOps) + ' -> ' + fmtOpsCompact(ab.finalSingleCoreOps) + ' ops/s');
    if (pkM > 0) {{
      const pkCoreTag = (pkIdx !== scIdx) ? (' (C' + pkIdx + ')') : '';
      scSub += ' • Peak ' + Math.round(pkM).toLocaleString() + ' MHz' + pkCoreTag;
    }}
    frag.appendChild(makeTile(
      '1-Core (C' + scIdx + ')',
      (scPct >= 0 ? '+' : '') + scPct.toFixed(2) + '%',
      scSub,
      scPct >= 0 ? 'pos' : 'warn'
    ));
  }} else {{
    frag.appendChild(makeTile('1-Core Boost', '--', 'Tap A/B Bench to measure', ''));
  }}
  gridEl.replaceChildren(frag);
}}
function runBenchAbGuarded() {{
  const msgEl = document.getElementById('msgLine');
  if (lastBenchAbActive || lastRunnerAlive) {{
    msgEl.style.color = 'var(--warn)';
    msgEl.textContent = 'Wait for the active run or benchmark to finish first.';
    return;
  }}
  if (!lastCanRunBenchAb) {{
    msgEl.style.color = 'var(--warn)';
    msgEl.textContent = lastBenchAbBlockedReason || 'Complete a tuning run first before running A/B Benchmark.';
    return;
  }}
  const liveCard = document.getElementById('benchAbLiveCard');
  document.getElementById('benchAbLiveTitle').textContent = 'Running A/B Benchmark...';
  document.getElementById('benchAbBar').style.width = '10%';
  document.getElementById('benchAbLiveStage').textContent = 'Starting Stock (CO=0) vs. Tuned A/B Benchmark...';
  liveCard.style.display = 'block';
  wasBenchAbActive = true;
  lastBenchAbActive = true;
  msgEl.style.color = 'var(--acc)';
  act('bench_ab');
}}
function updateIdleEstimateLine() {{
  if (lastState && lastState.status && lastState.status !== 'IDLE') return;
  const rtEl = document.getElementById('runTimeLine');
  const sel = document.getElementById('profSel');
  if (!rtEl || !sel || !lastProfileEstimates) return;
  const est = lastProfileEstimates[sel.value];
  if (est && est.label) {{
    const cTag = lastPhysCores > 0 ? (' for ' + lastPhysCores + ' cores') : '';
    rtEl.textContent = 'Estimated ' + sel.value + ' run time' + cTag + ': ' + est.label;
  }}
}}
function updateProfileSelectorEstimates(estMap, physCores) {{
  if (!estMap) return;
  lastProfileEstimates = estMap;
  lastPhysCores = Number(physCores || 0);
  const sel = document.getElementById('profSel');
  if (!sel) return;
  const coreTag = lastPhysCores > 0 ? (' • ' + lastPhysCores + 'C') : '';
  for (let i = 0; i < sel.options.length; i++) {{
    const opt = sel.options[i];
    const info = estMap[opt.value];
    if (info && info.label) {{
      opt.textContent = opt.value + ' (' + info.label + coreTag + ')';
    }}
  }}
}}
function toggleMatrixDetails() {{
  const wrap = document.getElementById('engMatrixWrap');
  const btn = document.getElementById('btnToggleMatrix');
  const isHidden = wrap.style.display === 'none';
  matrixExpandedOverride = isHidden;
  wrap.style.display = isHidden ? '' : 'none';
  btn.textContent = isHidden ? 'Hide Engineering Details' : 'Show Engineering Details';
}}
function renderFinalCoGrid(cores) {{
  const grid = document.getElementById('finalCoGrid');
  const keys = Object.keys(cores || {{}}).sort((a,b) => Number(a)-Number(b));
  const frag = document.createDocumentFragment();
  let sum = 0;
  let cnt = 0;
  for (const k of keys) {{
    const c = cores[k] || {{}};
    const fin = c.finalRecommendedCo;
    if (fin == null) continue;
    const v = Number(fin);
    sum += v;
    cnt += 1;
    const tile = document.createElement('div');
    tile.className = 'co-tile ' + (v < 0 ? 'neg' : (v > 0 ? 'pos' : ''));
    const top = document.createElement('div');
    top.className = 'co-tile-top';
    const spCore = document.createElement('span');
    spCore.textContent = 'Core ' + k;
    const spCcd = document.createElement('span');
    spCcd.textContent = 'CCD' + (c.ccd ?? 0);
    top.appendChild(spCore);
    top.appendChild(spCcd);
    const valEl = document.createElement('div');
    valEl.className = 'co-tile-val';
    valEl.textContent = (v > 0 ? '+' : '') + String(v);
    const subEl = document.createElement('div');
    subEl.className = 'co-tile-sub';
    subEl.textContent = v < 0 ? ('Negative ' + Math.abs(v)) : (v > 0 ? ('Positive ' + v) : 'Stock (0)');
    tile.appendChild(top);
    tile.appendChild(valEl);
    tile.appendChild(subEl);
    frag.appendChild(tile);
  }}
  grid.replaceChildren(frag);
  return cnt > 0 ? (sum / cnt) : null;
}}
function startFreshGuarded() {{
  if (lastState && (lastState.status === 'PAUSED' || lastState.status === 'RUNNING')) {{
    const pct = Number((lastState.progress && lastState.progress.percentComplete) || 0).toFixed(0);
    const prof = lastState.profileName || 'existing';
    if (!confirm('Start over from 0% and overwrite your existing ' + pct + '% ' + prof + ' progress?')) return;
  }} else if (lastState && lastState.status === 'COMPLETED') {{
    if (!confirm('Start a new run and overwrite the completed tune on this USB drive?')) return;
  }}
  const seedSel = document.getElementById('seedSel');
  const seedId = (seedSel && seedSel.style.display !== 'none') ? String(seedSel.value || '') : '';
  const seedOpt = (seedSel && seedSel.selectedIndex >= 0) ? seedSel.options[seedSel.selectedIndex] : null;
  const seedMode = seedId ? String((seedOpt && seedOpt.dataset && seedOpt.dataset.mode) || 'auto') : '';
  act('start', true, seedId ? {{seedProfileId: seedId, seedMode}} : null);
}}
function updateActionButtons(d) {{
  const st = d.state || null;
  const ar = d.autoResume || null;
  const bab = d.benchAb || null;
  const benchActive = Boolean(bab && bab.active);
  const alive = Boolean(d.runnerAlive);
  lastRunnerAlive = alive;
  lastBenchAbActive = benchActive;
  lastCanRunBenchAb = Boolean(d.canRunBenchAb);
  lastBenchAbBlockedReason = String(d.benchAbBlockedReason || 'Complete a tuning run first before running A/B Benchmark.');

  const btnRes = document.getElementById('btnResume');
  const btnStart = document.getElementById('btnStartFresh');
  const btnPause = document.getElementById('btnPause');
  const btnRam = document.getElementById('btnRamGate');
  const btnAb = document.getElementById('btnBenchAb');
  const btnHeroAb = document.getElementById('btnHeroBenchAb');
  const btnStandAb = document.getElementById('btnStandaloneBenchAb');
  const profSel = document.getElementById('profSel');
  const arBanner = document.getElementById('autoResumeBanner');
  const arTitle = document.getElementById('autoResumeTitle');
  const roBanner = document.getElementById('roWarnBanner');
  const liveAbCard = document.getElementById('benchAbLiveCard');
  const msgEl = document.getElementById('msgLine');

  roBanner.style.display = (d.usbWritable === false) ? 'block' : 'none';

  if (benchActive) {{
    wasBenchAbActive = true;
    const step = Number(bab.step || 1);
    const totalSteps = Number(bab.totalSteps || 4);
    const pct = Math.max(5, Math.min(100, Number(bab.percent || 15)));
    document.getElementById('benchAbLiveTitle').textContent =
      'Running A/B Benchmark (Step ' + step + '/' + totalSteps + ')...';
    document.getElementById('benchAbBar').style.width = pct + '%';
    document.getElementById('benchAbLiveStage').textContent =
      String(bab.stageLabel || 'Benchmarking Stock (CO=0) vs. Tuned...');
    liveAbCard.style.display = 'block';
    arBanner.style.display = 'none';
    btnRes.style.display = 'none';
    btnStart.style.display = 'none';
    btnPause.style.display = '';
    btnPause.className = 'primary';
    btnPause.textContent = 'Cancel A/B Bench';
    profSel.disabled = true;
    if (btnRam) btnRam.disabled = true;
    if (btnAb) {{
      btnAb.disabled = true;
      btnAb.className = '';
      btnAb.removeAttribute('aria-disabled');
      btnAb.textContent = 'Benchmarking...';
    }}
    if (btnHeroAb) btnHeroAb.disabled = true;
    if (btnStandAb) btnStandAb.disabled = true;
    const sp = document.getElementById('statusPill');
    sp.textContent = 'A/B BENCH';
    sp.className = 'pill ok';
    return;
  }}

  liveAbCard.style.display = 'none';
  if (wasBenchAbActive && !alive) {{
    wasBenchAbActive = false;
    if (bab && bab.state === 'completed') {{
      msgEl.style.color = 'var(--ok)';
      msgEl.textContent = bab.message || 'A/B Benchmark complete — Stock (CO=0) vs. Tuned comparison updated.';
    }} else if (bab && (bab.state === 'cancelled' || bab.state === 'failed')) {{
      msgEl.style.color = 'var(--warn)';
      msgEl.textContent = bab.message || 'A/B Benchmark did not complete.';
    }}
  }}

  if (ar && ar.active) {{
    const sec = Math.max(1, Math.ceil(Number(ar.remainingSec || 0)));
    const pct = Number(ar.percentComplete || 0).toFixed(0);
    arTitle.textContent = 'Auto-resuming ' + (ar.profileName || 'tuning') + ' run (' + pct + '%) in ' + sec + 's...';
    arBanner.style.display = 'block';
    btnRes.style.display = 'none';
    btnStart.style.display = 'none';
    btnPause.style.display = '';
    btnPause.className = 'primary';
    btnPause.textContent = 'Cancel Auto-Resume';
    profSel.disabled = true;
    if (btnRam) btnRam.disabled = true;
    if (btnAb) {{ btnAb.disabled = true; btnAb.className = ''; btnAb.textContent = 'A/B Bench'; }}
    document.getElementById('statusPill').textContent = 'AUTO-RESUMING (' + sec + 's)';
    return;
  }}
  arBanner.style.display = 'none';

  if (btnRam) btnRam.disabled = alive;
  if (btnHeroAb) btnHeroAb.disabled = alive;
  if (btnStandAb) btnStandAb.disabled = alive;
  if (btnAb) {{
    btnAb.textContent = 'A/B Bench';
    if (alive) {{
      btnAb.disabled = true;
      btnAb.className = '';
      btnAb.removeAttribute('aria-disabled');
    }} else if (lastCanRunBenchAb) {{
      btnAb.disabled = false;
      btnAb.className = '';
      btnAb.removeAttribute('aria-disabled');
    }} else {{
      btnAb.disabled = false;
      btnAb.className = 'guarded';
      btnAb.setAttribute('aria-disabled', 'true');
    }}
  }}

  if (alive) {{
    btnRes.style.display = 'none';
    btnStart.style.display = 'none';
    btnPause.style.display = '';
    btnPause.className = 'primary';
    btnPause.textContent = 'Pause Run';
    profSel.disabled = true;
    return;
  }}

  profSel.disabled = false;
  if (st && (st.status === 'PAUSED' || st.status === 'RUNNING')) {{
    const pct = Number((st.progress && st.progress.percentComplete) || 0).toFixed(0);
    const prof = st.profileName || 'Standard';
    if (!userPickedProf && prof) profSel.value = prof;
    btnRes.style.display = '';
    btnRes.className = 'primary';
    btnRes.textContent = 'Resume ' + prof + ' (' + pct + '%)';
    btnStart.style.display = '';
    btnStart.className = '';
    btnStart.textContent = 'Start Over (0%)...';
    btnPause.style.display = 'none';
  }} else if (st && st.status === 'COMPLETED') {{
    btnRes.style.display = 'none';
    btnStart.style.display = '';
    btnStart.className = '';
    btnStart.textContent = 'Start New Run...';
    btnPause.style.display = 'none';
  }} else {{
    btnRes.style.display = 'none';
    btnStart.style.display = '';
    btnStart.className = 'primary';
    btnStart.textContent = 'Start Tuning Run';
    btnPause.style.display = 'none';
  }}
}}
async function act(action, fresh=false, extra=null) {{
  const el = document.getElementById('msgLine');
  el.style.color = 'var(--acc)';
  el.textContent = action === 'bench_ab' ? 'Running Stock (CO=0) vs. Tuned A/B Benchmark...' : ('Sending ' + action + '...');
  try {{
    const endpoint = (action === 'start' && extra && extra.seedProfileId) ? '/api/start' : '/api/action';
    const payload = Object.assign({{action, fresh, profile: document.getElementById('profSel').value}}, extra || {{}});
    const r = await fetch(endpoint, {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify(payload)
    }});
    const j = await r.json();
    el.style.color = j.ok ? 'var(--acc)' : 'var(--warn)';
    el.textContent = j.ok ? ('OK: ' + (j.shareCode ? 'Cloud Code ' + j.shareCode : (j.message || action))) : ('Error: ' + (j.message || j.error));
    if (!j.ok && action === 'bench_ab') {{
      wasBenchAbActive = false;
      lastBenchAbActive = false;
      document.getElementById('benchAbLiveCard').style.display = 'none';
    }}
    poll();
  }} catch (e) {{
    el.style.color = 'var(--bad)';
    el.textContent = 'Request failed: ' + e;
  }}
}}
function renderCoreRows(cores) {{
  const tbody = document.getElementById('coreRows');
  const keys = Object.keys(cores || {{}}).sort((a,b) => Number(a)-Number(b));
  const frag = document.createDocumentFragment();
  if (!keys.length) {{
    const tr = document.createElement('tr');
    const td = document.createElement('td');
    td.colSpan = 10;
    td.style.color = 'var(--mut)';
    td.textContent = 'Waiting for telemetry...';
    tr.appendChild(td);
    frag.appendChild(tr);
    tbody.replaceChildren(frag);
    return;
  }}
  for (const k of keys) {{
    const c = cores[k] || {{}};
    const tr = document.createElement('tr');
    const sp = c.lastStretchPpm != null ? ((c.lastStretchPpm/10000).toFixed(2)+'%') : '--';
    const cells = [
      'Core ' + k,
      'CCD ' + (c.ccd ?? 0),
      String(c.cppcPerfRank ?? 0),
      c.lastEffectiveMhz ? Number(c.lastEffectiveMhz).toFixed(0) : '--',
      sp,
      c.roughLimit != null ? String(c.roughLimit) : '—',
      c.perfKnee != null ? String(c.perfKnee) : '—',
      c.deepIsolatedLimit != null ? String(c.deepIsolatedLimit) : '—',
      c.finalRecommendedCo != null ? String(c.finalRecommendedCo) : '—',
      String(c.hardCrashes || 0),
    ];
    cells.forEach((val, idx) => {{
      const td = document.createElement('td');
      if (idx === 8) {{
        const b = document.createElement('b');
        b.textContent = val;
        td.appendChild(b);
      }} else {{
        td.textContent = val;
      }}
      tr.appendChild(td);
    }});
    frag.appendChild(tr);
  }}
  tbody.replaceChildren(frag);
}}
async function poll() {{
  try {{
    const r = await fetch('/api/status', {{cache:'no-store'}});
    if (!r.ok) throw new Error('HTTP ' + r.status);
    const d = await r.json();
    pollFailures = 0;
    if (d.csrfToken) CSRF = d.csrfToken;
    const syncEl = document.getElementById('syncPill');
    syncEl.textContent = 'Live • ' + (d.lanIp || 'local');
    syncEl.className = 'pill ok';
    const nv = d.nvmeMountedCount || 0;
    const np = document.getElementById('nvmePill');
    np.textContent = nv === 0 ? '0 NVMe Mounted (Safe)' : (nv + ' NVMe Mounted');
    np.className = 'pill ' + (nv === 0 ? 'ok' : 'warn');

    const ld = String(d.kernelLockdown || 'none').toLowerCase();
    const ldEl = document.getElementById('lockdownBanner');
    if ((ld === 'integrity' || ld === 'confidentiality') && !d.smuDevicePresent) {{
      document.getElementById('lockdownMode').textContent = ld;
      ldEl.style.display = 'block';
    }} else {{
      ldEl.style.display = 'none';
    }}

    const hw = d.hardware || {{}};
    const pl = d.platform || {{}};
    const cleanCpuList = (v) => {{
      const s = String(v || '').trim();
      return (s && s.toLowerCase() !== '(null)' && s.toLowerCase() !== 'none') ? s : '';
    }};
    const nohzStr = cleanCpuList(pl.nohzFullCpus);
    const isolStr = cleanCpuList(pl.isolatedCpus);
    document.getElementById('cpuTitle').textContent = hw.cpuName || hw.name || 'AMD Ryzen AM5';
    document.getElementById('platLine').textContent =
      (pl.scalingDriver || 'amd-pstate') + ' • EPP=' + (pl.epp || 'perf') +
      (pl.cppcBoostUnlocked ? ' • CPPC=0xFF' : '') +
      (pl.amd3dVcacheMode ? (' • V-Cache=' + pl.amd3dVcacheMode) : '') +
      (nohzStr ? (' • nohz_full=' + nohzStr) : (isolStr ? (' • isolcpus=' + isolStr) : ''));

    const t = d.telemetry || {{}};
    document.getElementById('kpiTemp').textContent = (t.tctlC != null ? t.tctlC.toFixed(1)+'°C' : '--') +
      (t.ccd0C != null ? (' / ' + t.ccd0C.toFixed(0)) : '') + (t.ccd1C != null ? (' / ' + t.ccd1C.toFixed(0)) : '');
    document.getElementById('kpiSmca').textContent = String(t.smcaEvents || 0);

    const st = d.state;
    lastState = st || null;
    updateProfileSelectorEstimates(d.profileEstimates, d.physicalCores || hw.physicalCores);
    const rt = d.runTiming || {{}};
    const csum = d.crashSummary || {{}};
    const rtEl = document.getElementById('runTimeLine');
    const pctSubEl = document.getElementById('kpiPctSub');
    const crashSubEl = document.getElementById('kpiCrashSub');
    const statusPillEl = document.getElementById('statusPill');
    const abortBannerEl = document.getElementById('abortBanner');
    const abortTitleEl = document.getElementById('abortBannerTitle');
    const abortReasonEl = document.getElementById('abortBannerReason');
    if (st) {{
      const stStr = String(st.status || 'IDLE');
      statusPillEl.textContent = stStr;
      if (stStr.startsWith('ABORTED')) {{
        statusPillEl.className = 'pill bad';
        const abCat = String(st.abortCategory || '').trim();
        abortTitleEl.textContent = 'Run Aborted' + (abCat ? (' (' + abCat + ')') : '') + ' — SMU Reset to Safe CO=0';
        abortReasonEl.textContent = String(st.abortReason || '').trim() || 'Run aborted cleanly and SMU offsets were reset to safe CO=0.';
        abortBannerEl.style.display = 'block';
      }} else {{
        abortBannerEl.style.display = 'none';
        if (stStr === 'COMPLETED' || stStr === 'RUNNING') {{
          statusPillEl.className = 'pill ok';
        }} else if (stStr === 'PAUSED') {{
          statusPillEl.className = 'pill warn';
        }} else {{
          statusPillEl.className = 'pill';
        }}
      }}
      const pct = (st.progress && st.progress.percentComplete) || 0;
      document.getElementById('progBar').style.width = pct + '%';
      document.getElementById('kpiPct').textContent = pct.toFixed(0) + '%';
      document.getElementById('stageLabel').textContent = (st.progress && st.progress.activeStageLabel) || '';

      const totalHard = Number(csum.totalHardCrashes ?? (st.crashHistory || []).filter(e => e.type === 'HARD_CRASH').length);
      const perCoreHard = Number(csum.perCoreHardCrashes || 0);
      const allCoreHard = Number(csum.allCoreHardCrashes || 0);
      document.getElementById('kpiCrash').textContent = String(totalHard);
      if (allCoreHard > 0) {{
        crashSubEl.textContent = perCoreHard > 0
          ? (perCoreHard + ' core • ' + allCoreHard + ' all-core')
          : (allCoreHard + ' all-core (Phase 5/6)');
      }} else {{
        crashSubEl.textContent = totalHard > 0 ? (totalHard + ' single-core') : '0 crashes';
      }}

      const elapTxt = rt.elapsedText || '';
      const etaTxt = rt.etaText || '';
      if (st.status === 'COMPLETED') {{
        rtEl.textContent = elapTxt ? ('Total Run Time: ' + elapTxt) : 'Run Complete';
        pctSubEl.textContent = elapTxt ? ('Done in ' + elapTxt) : 'Completed';
      }} else if (d.runnerAlive || st.status === 'RUNNING') {{
        const parts = [];
        if (elapTxt) parts.push('Elapsed: ' + elapTxt);
        if (etaTxt && etaTxt !== 'Completed') parts.push('Remaining: ' + etaTxt);
        rtEl.textContent = parts.join(' • ');
        pctSubEl.textContent = (elapTxt ? (elapTxt + ' elapsed') : '') + (etaTxt && etaTxt !== 'Completed' ? ((elapTxt ? ' • ' : '') + etaTxt + ' left') : '');
      }} else if (st.status === 'PAUSED') {{
        const parts = [];
        if (elapTxt) parts.push('Paused at ' + elapTxt);
        if (etaTxt && etaTxt !== 'Completed') parts.push('Remaining: ' + etaTxt);
        rtEl.textContent = parts.join(' • ');
        pctSubEl.textContent = etaTxt && etaTxt !== 'Completed' ? (etaTxt + ' remaining') : 'Paused';
      }} else {{
        rtEl.textContent = elapTxt ? ('Elapsed: ' + elapTxt) : '';
        pctSubEl.textContent = elapTxt ? (elapTxt + ' elapsed') : '';
      }}

      renderCoreRows(st.cores || {{}});

      const ex = st.exports || {{}};
      const ab = d.abSummary || st.abSummary || null;
      const isAborted = String(st.status || '').startsWith('ABORTED');
      const hasFinalCo = Object.values(st.cores || {{}}).some(c => c && c.finalRecommendedCo != null);
      const isCompleteHero = Boolean(st.status === 'COMPLETED' && hasFinalCo);
      const heroCard = document.getElementById('completeHeroCard');
      const heroAbWrap = document.getElementById('heroAbWrap');
      const standaloneAbCard = document.getElementById('standaloneAbCard');
      const matrixWrap = document.getElementById('engMatrixWrap');
      const matrixBtn = document.getElementById('btnToggleMatrix');
      if (isCompleteHero) {{
        heroCard.style.display = 'block';
        standaloneAbCard.style.display = 'none';
        if (ab) {{
          heroAbWrap.style.display = 'block';
          renderAbGrid(document.getElementById('heroAbGrid'), document.getElementById('heroAbTitle'), ab);
        }} else {{
          heroAbWrap.style.display = 'none';
        }}
        const avgCo = renderFinalCoGrid(st.cores || {{}});
        renderLotteryBanner(d, st);
        document.getElementById('completeAvgPill').textContent =
          avgCo != null ? ('Avg CO ' + (avgCo > 0 ? '+' : '') + avgCo.toFixed(1)) : 'Completed';
        const bufCo = st.safetyBufferCo != null ? (' • +' + st.safetyBufferCo + ' safety margin') : '';
        const durTag = elapTxt ? (' • Completed in ' + elapTxt) : '';
        document.getElementById('completeSummaryLine').textContent =
          (st.profileName || 'Standard') + ' tune verified' + bufCo + durTag + ' • Saved to USB';
        const bg = d.biosGuide || {{}};
        document.getElementById('biosVendorTitle').textContent =
          'Option 1 — Permanent ' + (bg.vendor || 'AM5') + ' UEFI BIOS (No Windows App Needed — Works on Any OS)';
        document.getElementById('biosEntryLine').textContent =
          'Works on Linux, SteamOS, or BIOS-only Windows. Scan the Phone BIOS QR / open Phone BIOS Guide (or copy the values above), tap Reboot to BIOS (' + (bg.entryKey || 'Del / F2') + '), enter Per-Core Curve Optimizer once in UEFI firmware, and save (' + (bg.saveKey || 'F10') + '):';
        document.getElementById('biosPathLine').textContent =
          bg.coPath || 'Precision Boost Overdrive -> Curve Optimizer';
        document.getElementById('heroBiosGuideBtn').href = ex.biosQrUrl || '/?view=bios';
        const csObj = st.curveShaper || {{}};
        const csWrap = document.getElementById('completeCsWrap');
        if (csObj.tuned && csObj.spec) {{
          csWrap.style.display = 'block';
          document.getElementById('completeCsSpec').textContent = csObj.spec;
          document.getElementById('csPathLine').textContent =
            'BIOS Path: ' + (bg.csPath || 'Precision Boost Overdrive -> Curve Shaper');
        }} else {{
          csWrap.style.display = 'none';
        }}
        if (!lastCompletedBannerState) {{
          matrixExpandedOverride = false;
          lastCompletedBannerState = true;
        }}
        const showMatrix = Boolean(matrixExpandedOverride);
        matrixWrap.style.display = showMatrix ? '' : 'none';
        matrixBtn.style.display = '';
        matrixBtn.textContent = showMatrix ? 'Hide Engineering Details' : 'Show Engineering Details';
      }} else {{
        heroCard.style.display = 'none';
        heroAbWrap.style.display = 'none';
        if (ab && !isAborted) {{
          standaloneAbCard.style.display = 'block';
          renderAbGrid(document.getElementById('standaloneAbGrid'), document.getElementById('standaloneAbTitle'), ab);
        }} else {{
          standaloneAbCard.style.display = 'none';
        }}
        lastCompletedBannerState = false;
        matrixExpandedOverride = null;
        matrixWrap.style.display = '';
        matrixBtn.style.display = 'none';
      }}

      const hasExportable = Boolean(ex.uv1Code || ex.profilePath || isCompleteHero);
      const exportCard = document.getElementById('exportCard');
      const qrWrap = document.getElementById('qrWrap');
      const qrImg = document.getElementById('biosQrImg');
      if (hasExportable) {{
        exportCard.style.display = 'block';
        document.getElementById('uv1Box').textContent = ex.uv1Code || '';
        document.getElementById('biosUrlBtn').href = ex.biosQrUrl || '/?view=bios';
        document.getElementById('cloudBox').textContent = ex.cloudShareCode ? ('Cloud Transfer Code: ' + ex.cloudShareCode) : '';
        if (hasFinalCo || ex.biosQrUrl || ex.biosQrSvgPath) {{
          const qrKey = ex.biosQrUrl || st.completedUtc || 'ready';
          if (qrImg.dataset.qrKey !== qrKey) {{
            qrImg.onload = () => {{ qrWrap.style.display = 'block'; }};
            qrImg.onerror = () => {{ qrWrap.style.display = 'none'; }};
            qrImg.dataset.qrKey = qrKey;
            qrImg.src = '/api/export/bios_qr.svg?v=' + encodeURIComponent(qrKey);
          }}
        }} else {{
          qrWrap.style.display = 'none';
        }}
      }} else {{
        exportCard.style.display = 'none';
        qrWrap.style.display = 'none';
        qrImg.dataset.qrKey = '';
      }}
    }} else {{
      statusPillEl.textContent = 'IDLE';
      statusPillEl.className = 'pill';
      abortBannerEl.style.display = 'none';
      document.getElementById('completeHeroCard').style.display = 'none';
      document.getElementById('heroAbWrap').style.display = 'none';
      document.getElementById('standaloneAbCard').style.display = 'none';
      document.getElementById('exportCard').style.display = 'none';
      pctSubEl.textContent = '';
      crashSubEl.textContent = '0 crashes';
      updateIdleEstimateLine();
    }}
    renderPreflightWizard(d);
    renderSeedSelector(d);
    renderGpuLab(d);
    updateActionButtons(d);
  }} catch (e) {{
    pollFailures += 1;
    if (pollFailures >= 2) {{
      const syncEl = document.getElementById('syncPill');
      syncEl.textContent = 'Reconnecting...';
      syncEl.className = 'pill warn';
    }}
  }}
}}
setActiveView(activeView, false);
poll();
setInterval(poll, 2500);
setInterval(async () => {{
  if ((lastBenchAbActive || lastGpuFinderAlive || gpuStressOpInFlight) && !autoFastPollBusy) {{
    autoFastPollBusy = true;
    try {{ await poll(); }} finally {{ autoFastPollBusy = false; }}
  }}
}}, 1000);
</script>
</body></html>"""


def render_ssr_bios_html(ctx: ControlCenterContext) -> str:
    st = ctx.read_state() or {}
    st_status = str(st.get("status") or "")
    is_aborted = st_status.startswith("ABORTED")
    ab_cat = str(st.get("abortCategory") or "").strip()
    ab_reason = str(st.get("abortReason") or "").strip()
    hw = st.get("hardware") or {}
    cores = st.get("cores") or {}
    guide = get_vendor_bios_guide(hw.get("mbVendor", ""), hw.get("mbName", ""))
    offsets = []
    rows = []
    for k in sorted(cores.keys(), key=int):
        c = cores[k]
        fin = c.get("finalRecommendedCo")
        if fin is not None:
            if not is_aborted:
                offsets.append(int(fin))
            bios_val = f"Negative {abs(int(fin))}" if int(fin) <= 0 else f"Positive {int(fin)}"
            if is_aborted:
                bios_val += " (Unverified)"
        else:
            bios_val = "Pending"
        rows.append(f"<tr><td>Core {k}</td><td>CCD {c.get('ccd',0)}</td><td><b>{html.escape(bios_val)}</b></td></tr>")

    abort_html = ""
    if is_aborted:
        title_txt = f"Run Aborted ({ab_cat}) — Do NOT Apply Unverified Values" if ab_cat else "Run Aborted — Do NOT Apply Unverified Values"
        reason_txt = ab_reason or "Run aborted cleanly and SMU offsets were reset to safe CO=0."
        abort_html = (
            "<div class='card' id='ssrAbortBanner' style='border-color:#ef4444;background:#2a1215;'>"
            f"<div style='font-weight:700;color:#fca5a5;margin-bottom:4px;'>{html.escape(title_txt)}</div>"
            f"<div style='font-size:13px;color:#fecaca;line-height:1.45;overflow-wrap:anywhere;word-break:break-word;'>{html.escape(reason_txt)}</div>"
            "</div>"
        )

    qr_svg = ""
    bios_url = ""
    if offsets and not is_aborted:
        pbo = st.get("pboEnvelope") or {}
        cs = st.get("curveShaper") or {}
        ex = st.get("exports") or {}
        bios_url = ex.get("biosQrUrl") or build_bios_cheat_url(
            offsets,
            mb_vendor=hw.get("mbVendor", ""),
            thermal_cap_c=int(round(float(hw.get("effectiveMaxTempC", 90)))),
            pbo_ppt=pbo.get("ppt"),
            bclk_mhz=st.get("bclkMhz", 100.0),
            cpu_name=hw.get("cpuName", ""),
            curve_shaper_spec=cs.get("spec", ""),
            share_code=ex.get("cloudShareCode", ""),
        )
        try:
            qr_svg = render_svg(encode_qr(bios_url), quiet=2, cell_px=5)
        except ValueError:
            qr_svg = ""

    cs_spec = str((st.get("curveShaper") or {}).get("spec") or "").strip() if not is_aborted else ""
    cs_line = (
        f"<p style='margin:4px 0;'><b>Curve Shaper:</b> <code>{html.escape(cs_spec)}</code> "
        f"({html.escape(guide['csPath'])})</p>"
    ) if cs_spec else ""

    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'%3E%3Crect width='24' height='24' rx='6' fill='%230284c7'/%3E%3Cpath d='M13 3L5 14h6l-1 7 9-11h-6l0-7z' fill='%23fff'/%3E%3C/svg%3E">
<title>Undervolty USB — BIOS Pocket Guide</title>
<style>
body{{margin:0;background:#090d1a;color:#e8eefc;font-family:system-ui,-apple-system,sans-serif;padding:14px;}}
.wrap{{max-width:640px;margin:0 auto;}} .card{{background:#131b31;border:1px solid #243259;border-radius:12px;padding:14px;margin-bottom:12px;}}
table{{width:100%;border-collapse:collapse;}} th,td{{padding:8px;border-bottom:1px solid #243259;text-align:left;}}
a{{color:#38bdf8;}}
</style></head><body><div class="wrap">
{abort_html}<div class="card"><a href="/">&larr; Back to Control Center</a>
<h1 style="margin:8px 0 4px 0;font-size:20px;">UEFI BIOS Pocket Guide ({html.escape(guide['vendor'])})</h1>
<p style="margin:4px 0;"><b>CPU:</b> {html.escape(str(hw.get('cpuName','AMD Ryzen AM5')))}</p>
<p style="margin:4px 0;"><b>Enter BIOS:</b> {html.escape(guide['entryKey'])}</p>
<p style="margin:4px 0;"><b>Curve Optimizer Path:</b> {html.escape(guide['coPath'])}</p>{cs_line}</div>
<div class="card"><table><thead><tr><th>Core</th><th>CCD</th><th>BIOS Entry</th></tr></thead>
<tbody>{"".join(rows) if rows else "<tr><td colspan='3'>No completed tune yet.</td></tr>"}</tbody></table></div>
{f"<div class='card' style='text-align:center;'><h3>Scan on Phone</h3>{qr_svg}<p style='word-break:break-all;font-size:12px;'>{html.escape(bios_url)}</p></div>" if qr_svg else ""}
</div></body></html>"""


def make_handler(ctx: ControlCenterContext):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            return

        def _send(self, status: int, content_type: str, body: bytes, extra: Optional[Dict[str, str]] = None) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'")
            if extra:
                for k, v in extra.items():
                    self.send_header(k, v)
            self.end_headers()
            if body:
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            qs = urllib.parse.parse_qs(parsed.query)

            if parsed.path == "/favicon.ico":
                self._send(204, "image/x-icon", b"")
                return

            if parsed.path == "/health":
                self._send(200, "application/json; charset=utf-8", b'{"ok":true,"service":"undervolty-usb-web"}')
                return

            if parsed.path == "/api/status":
                payload = json.dumps(ctx.get_status_payload()).encode("utf-8")
                self._send(200, "application/json; charset=utf-8", payload)
                return

            if parsed.path == "/api/gpu/status":
                want_refresh = (qs.get("refresh") or [""])[0].lower() in ("1", "true", "yes")
                do_refresh = (not ctx.is_gpu_runner_alive()) and (
                    ctx._gpu_cache is None or (not ctx._gpu_stress_probed) or want_refresh
                )
                payload = json.dumps(ctx.get_gpu_status(force_refresh=do_refresh)).encode("utf-8")
                self._send(200, "application/json; charset=utf-8", payload)
                return

            if parsed.path.startswith("/api/gpu/export/"):
                fname = urllib.parse.unquote(parsed.path[len("/api/gpu/export/"):]).strip()
                if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.uvgpu\.json", fname):
                    self._send(400, "application/json; charset=utf-8", b'{"ok":false,"error":"INVALID_FILENAME"}')
                    return
                fpath = os.path.join(ctx.data_root, "profiles", fname)
                if not os.path.isfile(fpath):
                    self._send(404, "application/json; charset=utf-8", b'{"ok":false,"error":"PROFILE_NOT_FOUND"}')
                    return
                with open(fpath, "rb") as gf:
                    raw = gf.read()
                self._send(200, "application/json; charset=utf-8", raw,
                           {"Content-Disposition": f'attachment; filename="{fname}"'})
                return

            if parsed.path == "/api/export/profile.uvprofile.json":
                st = ctx.read_state()
                if not st or st.get("status") != "COMPLETED":
                    self._send(404, "application/json; charset=utf-8", b'{"ok":false,"error":"NO_COMPLETED_PROFILE"}')
                    return
                prof = build_uvprofile_object(st)
                raw = json.dumps(prof, indent=2).encode("utf-8")
                self._send(200, "application/json; charset=utf-8", raw,
                           {"Content-Disposition": f'attachment; filename="{prof["id"]}.uvprofile.json"'})
                return

            if parsed.path == "/api/export/bios_qr.svg":
                svg_bytes = ctx.get_bios_qr_svg()
                if not svg_bytes:
                    self._send(404, "application/json; charset=utf-8", b'{"ok":false,"error":"NO_BIOS_QR"}')
                    return
                self._send(200, "image/svg+xml; charset=utf-8", svg_bytes)
                return

            if parsed.path in ("/", "/index.html"):
                if (qs.get("view") or [""])[0].lower() == "bios":
                    self._send(200, "text/html; charset=utf-8", render_ssr_bios_html(ctx).encode("utf-8"))
                else:
                    self._send(200, "text/html; charset=utf-8", render_spa_html(ctx).encode("utf-8"))
                return

            self._send(404, "application/json; charset=utf-8", b'{"ok":false,"error":"NOT_FOUND"}')

        def do_POST(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            post_routes = {
                "/api/action",
                "/api/start",
                "/api/reboot-system",
                "/api/telemetry/consent",
                "/api/telemetry/sync",
                "/api/gpu/export",
                "/api/gpu/start",
                "/api/gpu/stop",
                "/api/gpu/reset",
                "/api/gpu/stress",
            }
            if parsed.path not in post_routes:
                self._send(404, "application/json; charset=utf-8", b'{"ok":false,"error":"NOT_FOUND"}')
                return

            origin = (self.headers.get("Origin") or "").strip()
            if origin:
                host = (self.headers.get("Host") or "").strip().lower()
                parsed_origin = urllib.parse.urlparse(origin)
                orig_netloc = parsed_origin.netloc.lower()
                if parsed_origin.scheme == "http":
                    if orig_netloc.endswith(":80"):
                        orig_netloc = orig_netloc[:-3]
                    if host.endswith(":80"):
                        host = host[:-3]
                elif parsed_origin.scheme == "https":
                    if orig_netloc.endswith(":443"):
                        orig_netloc = orig_netloc[:-4]
                    if host.endswith(":443"):
                        host = host[:-4]
                if (
                    parsed_origin.scheme not in ("http", "https")
                    or not orig_netloc
                    or not host
                    or orig_netloc != host
                ):
                    self._send(403, "application/json; charset=utf-8", b'{"ok":false,"error":"ORIGIN_MISMATCH"}')
                    return

            token = self.headers.get("X-Undervolty-Csrf", "")
            if not secrets.compare_digest(token, ctx.csrf_token):
                self._send(403, "application/json; charset=utf-8", b'{"ok":false,"error":"CSRF_INVALID"}')
                return

            length = int(self.headers.get("Content-Length", "0") or "0")
            if length < 0 or length > 16384 or (parsed.path == "/api/action" and length <= 0):
                self._send(400, "application/json; charset=utf-8", b'{"ok":false,"error":"BAD_BODY_LENGTH"}')
                return
            if length > 0:
                try:
                    body = json.loads(self.rfile.read(length).decode("utf-8"))
                except Exception:
                    self._send(400, "application/json; charset=utf-8", b'{"ok":false,"error":"INVALID_JSON"}')
                    return
            else:
                body = {}
            if parsed.path == "/api/reboot-system":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "reboot_system"
            elif parsed.path == "/api/start":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "start"
            elif parsed.path == "/api/telemetry/consent":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "telemetry_consent"
            elif parsed.path == "/api/telemetry/sync":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "telemetry_sync"
            elif parsed.path == "/api/gpu/export":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "gpu_export"
            elif parsed.path == "/api/gpu/start":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "gpu_start"
            elif parsed.path == "/api/gpu/stop":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "gpu_stop"
            elif parsed.path == "/api/gpu/reset":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "gpu_reset"
            elif parsed.path == "/api/gpu/stress":
                body = dict(body) if isinstance(body, dict) else {}
                body["action"] = "gpu_stress"

            try:
                res = ctx.handle_action(body if isinstance(body, dict) else {})
                self._send(200 if res.get("ok") else 400, "application/json; charset=utf-8", json.dumps(res).encode("utf-8"))
            except Exception as exc:
                err_payload = {"ok": False, "error": "ACTION_ERROR", "message": str(exc)}
                self._send(500, "application/json; charset=utf-8", json.dumps(err_payload).encode("utf-8"))

    return Handler


class ReusableThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def handle_error(self, request: Any, client_address: Any) -> None:
        _, exc_val, _ = sys.exc_info()
        if isinstance(exc_val, (ConnectionResetError, BrokenPipeError, TimeoutError)):
            return
        super().handle_error(request, client_address)


def create_server(data_root: str, host: str = "0.0.0.0", port: int = 8484,
                  hwctl_bin: str = "/usr/local/bin/uv-hwctl",
                  orchestrator_script: str = "/opt/undervolty/app/undervolty_orchestrator.py",
                  simulate: bool = False,
                  telemetry_endpoint_url: str = "",
                  pci_root: str = "/sys/bus/pci/devices"):
    ctx = ControlCenterContext(
        data_root=data_root,
        hwctl_bin=hwctl_bin,
        orchestrator_script=orchestrator_script,
        simulate=simulate,
        telemetry_endpoint_url=telemetry_endpoint_url,
        pci_root=pci_root,
    )
    srv = ReusableThreadingHTTPServer((host, port), make_handler(ctx))
    return srv, ctx


def main() -> int:
    parser = argparse.ArgumentParser(description="Undervolty USB Mobile LAN/Wi-Fi Control Center")
    parser.add_argument("--data-root", default="/mnt/usb/undervolty")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8484)
    parser.add_argument("--hwctl", default="/usr/local/bin/uv-hwctl")
    parser.add_argument("--orchestrator", default="/opt/undervolty/app/undervolty_orchestrator.py")
    parser.add_argument("--simulate", action="store_true")
    args = parser.parse_args()

    pin_to_housekeeping_cpu()
    srv, _ctx = create_server(args.data_root, args.host, args.port, args.hwctl, args.orchestrator, args.simulate)
    print(f"[undervolty-web] listening on http://{args.host}:{args.port} (data={args.data_root})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())

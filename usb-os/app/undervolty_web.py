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
import secrets
import shutil
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
from typing import Any, Dict, Optional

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
    build_uvprofile_object,
    can_run_ab_benchmark,
    compute_ab_summary,
    export_all_usb_artifacts,
    format_elapsed_human,
    get_vendor_bios_guide,
    load_state_resilient,
    resolve_state_elapsed_seconds,
    save_state_dual_fsync,
    summarize_crash_counts,
    upload_cloud_transfer_code,
    utc_now_iso,
)


class ControlCenterContext:
    def __init__(self, data_root: str, hwctl_bin: str = "/usr/local/bin/uv-hwctl",
                 orchestrator_script: str = "/opt/undervolty/app/undervolty_orchestrator.py",
                 simulate: bool = False) -> None:
        self.data_root = os.path.abspath(data_root)
        self.hwctl_bin = hwctl_bin
        self.orchestrator_script = orchestrator_script
        self.simulate = simulate
        self.csrf_token = secrets.token_hex(24)
        self.lock = threading.Lock()
        self.runner_proc: Optional[subprocess.Popen] = None
        self.backend = HardwareBackend(hwctl_bin=hwctl_bin) if (not simulate and os.path.exists(hwctl_bin)) else None
        self._hw_cache: Optional[Dict[str, Any]] = None
        self._tel_cache: Dict[str, Any] = {}
        self._tel_cache_ts: float = 0.0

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
            "kernelLockdown": get_kernel_lockdown_mode(),
            "smuDevicePresent": bool(os.path.exists("/dev/undervolty_smu") or self.simulate),
            "telemetry": tel,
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
                if action == "start" and bool(body.get("fresh", False)):
                    cmd.append("--fresh")
                elif action == "ram_gate":
                    cmd.append("--ram-gate-only")
                elif action == "bench_ab":
                    cmd.append("--benchmark-ab-only")
                self.runner_proc = subprocess.Popen(cmd)
                msg = "Running Stock (CO=0) vs. Tuned A/B Benchmark..." if action == "bench_ab" else f"Started {action}"
                return {"ok": True, "action": action, "pid": self.runner_proc.pid, "profile": profile, "message": msg}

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
                if self.backend:
                    self.backend.reset_co()
                    try:
                        self.backend.reset_cs()
                    except Exception:
                        pass
                return reboot_to_uefi_bios(dry_run=bool(body.get("dryRun", self.simulate)))

            if action == "reboot_system":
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
</style>
</head>
<body>
<div class="wrap">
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

  <div class="card" id="lockdownBanner" style="display:none;border-color:#ef4444;background:#2a1215;">
    <div style="font-weight:700;color:#fca5a5;margin-bottom:4px;">Secure Boot Kernel Lockdown Active (<span id="lockdownMode">integrity</span>) — Ring-0 SMU Blocked</div>
    <div style="font-size:13px;color:#fecaca;line-height:1.45;">
      UEFI Secure Boot blocked unsigned <code>undervolty_smu.ko</code>. Tap <b>Reboot to BIOS</b> below, set
      <b>ASUS AM5:</b> <code>Boot &rarr; Secure Boot &rarr; OS Type = Other OS</code> (no keys deleted) or
      <b>MSI/Gigabyte/ASRock:</b> <code>Secure Boot = Disabled</code>, press <code>F10</code>, and boot the USB again.
    </div>
  </div>

  <div class="card" id="autoResumeBanner" style="display:none;border-color:#38bdf8;background:#0f2338;">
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

  <div class="card" id="abortBanner" style="display:none;border-color:#ef4444;background:#2a1215;">
    <div id="abortBannerTitle" style="font-weight:700;color:#fca5a5;margin-bottom:4px;">Run Aborted — SMU Reset to Safe CO=0</div>
    <div id="abortBannerReason" style="font-size:13px;color:#fecaca;line-height:1.45;overflow-wrap:anywhere;word-break:break-word;"></div>
  </div>

  <div class="card">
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

  <div class="grid">
    <div class="card"><div class="kpi-lbl">Tctl / CCD0 / CCD1</div><div class="kpi-val" id="kpiTemp">--</div></div>
    <div class="card"><div class="kpi-lbl">Progress</div><div class="kpi-val" id="kpiPct">0%</div><div id="kpiPctSub" style="color:var(--mut);font-size:12px;margin-top:3px;"></div></div>
    <div class="card"><div class="kpi-lbl">Hard Crashes</div><div class="kpi-val" id="kpiCrash">0</div><div id="kpiCrashSub" style="color:var(--mut);font-size:12px;margin-top:3px;"></div></div>
    <div class="card"><div class="kpi-lbl">SMCA Errors</div><div class="kpi-val" id="kpiSmca">0</div></div>
  </div>

  <div class="card">
    <div class="btns">
      <select id="profSel" onchange="userPickedProf=true;updateIdleEstimateLine()">
        <option value="Express">Express</option>
        <option value="Standard" selected>Standard</option>
        <option value="Overnight">Overnight</option>
        <option value="FullWeek">FullWeek</option>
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

  <div class="card" id="benchAbLiveCard" style="display:none;border-color:#0284c7;background:#0c1e33;">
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

  <div class="card hero-complete" id="completeHeroCard" style="display:none;">
    <div class="card-hdr">
      <div>
        <div style="font-weight:700;font-size:18px;color:#4ade80;">&#10003; Tune Complete — Apply Your Values</div>
        <div id="completeSummaryLine" style="color:#cbd5e1;font-size:13px;margin-top:2px;">Final per-core Curve Optimizer offsets verified and saved to USB.</div>
      </div>
      <span class="pill ok" id="completeAvgPill">Avg CO --</span>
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

  <div class="card" id="standaloneAbCard" style="display:none;border-color:#0284c7;">
    <div class="card-hdr" style="margin-bottom:4px;">
      <div id="standaloneAbTitle" style="font-weight:700;font-size:15px;color:#7dd3fc;">Stock (CO=0) vs. Tuned A/B Benchmark</div>
      <button class="mini" id="btnStandaloneBenchAb" onclick="runBenchAbGuarded()">Re-run A/B</button>
    </div>
    <div class="ab-grid" id="standaloneAbGrid"></div>
  </div>

  <div class="card" id="engMatrixCard">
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

  <div class="card" id="exportCard" style="display:none;">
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
  act('start', true);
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
async function act(action, fresh=false) {{
  const el = document.getElementById('msgLine');
  el.style.color = 'var(--acc)';
  el.textContent = action === 'bench_ab' ? 'Running Stock (CO=0) vs. Tuned A/B Benchmark...' : ('Sending ' + action + '...');
  try {{
    const r = await fetch('/api/action', {{
      method: 'POST',
      headers: {{'Content-Type':'application/json','X-Undervolty-Csrf':CSRF}},
      body: JSON.stringify({{action, fresh, profile: document.getElementById('profSel').value}})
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
poll();
setInterval(poll, 2500);
setInterval(async () => {{
  if (lastBenchAbActive && !autoFastPollBusy) {{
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
            if parsed.path not in ("/api/action", "/api/reboot-system"):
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
                  simulate: bool = False):
    ctx = ControlCenterContext(data_root=data_root, hwctl_bin=hwctl_bin,
                               orchestrator_script=orchestrator_script, simulate=simulate)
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

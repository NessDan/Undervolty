#!/usr/bin/env python3
"""Undervolty USB — Live Monitor TUI / Framebuffer Console Dashboard.

Displays live AM5 telemetry, per-core CO / CPPC / stretch matrix, phase progress,
scannable Unicode half-block QR codes (LAN Phone Control + BIOS Cheat-Sheet),
Wi-Fi setup wizard, and 1-key UEFI Reboot-to-BIOS on tty1/framebuffer.
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import select
import subprocess
import sys
import termios
import threading
import time
import tty
from typing import Any, Dict, List, Optional

from undervolty_gpu import (
    DEFAULT_GPUSTRESS_BIN,
    export_uvgpu_profile,
    get_gpu_goal_display_name,
    probe_usb_gpu_status,
)
from undervolty_gpu_orchestrator import (
    clear_gpu_precommit_guard,
    clear_gpu_stop,
    is_gpu_orchestrator_running,
    load_gpu_state,
    read_gpu_live_heartbeat,
    reconcile_gpu_state,
    request_gpu_stop,
    resolve_live_gpu_backend,
    run_standalone_gpu_stress,
)
from undervolty_net import connect_wifi, get_primary_lan_ip, scan_wifi_ssids
from undervolty_platform import (
    HardwareBackend,
    clear_control_commands,
    get_kernel_lockdown_mode,
    is_orchestrator_running,
    is_quiet_bench_active,
    pin_to_housekeeping_cpu,
    read_auto_resume_status,
    read_bench_ab_status,
    read_hwmon_telemetry,
    reboot_system,
    reboot_to_uefi_bios,
    write_control_command,
)
from undervolty_orchestrator import format_estimate_badge, get_all_usb_profile_estimates
from undervolty_qr import encode_qr, render_ansi_halfblock
from undervolty_transfer import (
    build_preflight_advisor,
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

ANSI_CLEAR = "\x1b[2J\x1b[H"
ANSI_BOLD = "\x1b[1m"
ANSI_CYAN = "\x1b[36m"
ANSI_GREEN = "\x1b[32m"
ANSI_YELLOW = "\x1b[33m"
ANSI_RED = "\x1b[31m"
ANSI_DIM = "\x1b[2m"
ANSI_RESET = "\x1b[0m"


def _read_json(path: str) -> Optional[Dict[str, Any]]:
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def _count_nvme_mounts() -> int:
    cnt = 0
    try:
        with open("/proc/mounts", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("/dev/nvme"):
                    cnt += 1
    except OSError:
        pass
    return cnt


def _format_tui_ab_lines(ab: Optional[Dict[str, Any]]) -> List[str]:
    if not isinstance(ab, dict):
        return []
    ac_pct = float(ab.get("allCoreDeltaPct") or 0.0)
    ac_col = ANSI_GREEN if ac_pct >= 0.0 else ANSI_YELLOW
    mhz_d = float(ab.get("effMhzDelta") or 0.0)
    b_mhz = float(ab.get("baseEffMhz") or 0.0)
    f_mhz = float(ab.get("finalEffMhz") or 0.0)
    t_d = float(ab.get("tempDeltaC") or 0.0)
    b_t = float(ab.get("baseTempC") or 0.0)
    f_t = float(ab.get("finalTempC") or 0.0)
    t_col = ANSI_GREEN if t_d <= 0.5 else ANSI_YELLOW
    cs_tag = f"  (CS: {ab['curveShaperSpec']})" if ab.get("curveShaperSpec") else ""
    clk_str = f"{mhz_d:+.0f} MHz ({b_mhz:.0f}->{f_mhz:.0f})" if (b_mhz > 0.0 and f_mhz > 0.0) else "N/A"
    tmp_str = f"{t_col}{t_d:+.1f}C{ANSI_RESET} ({b_t:.1f}->{f_t:.1f}C)" if (b_t > 0.0 and f_t > 0.0) else "N/A"
    vid_d = ab.get("loadVidDeltaMv")
    vid_part = f"  |  VID: {ANSI_GREEN if float(vid_d) <= 0 else ANSI_YELLOW}{float(vid_d):+.0f} mV{ANSI_RESET}" if vid_d is not None else ""
    out = [
        f" {ANSI_BOLD}{ANSI_CYAN}Stock (CO=0) vs Tuned A/B:{ANSI_RESET}{ANSI_DIM}{cs_tag}{ANSI_RESET}",
        f"   All-Core: {ac_col}{ac_pct:+.2f}%{ANSI_RESET} ops/s  |  Clock: {ANSI_CYAN}{clk_str}{ANSI_RESET}  |  Peak: {tmp_str}{vid_part}",
    ]
    if ab.get("hasSingleCore"):
        sc_idx = int(ab.get("singleCoreIndex") or 0)
        sc_pct = float(ab.get("singleCoreDeltaPct") or 0.0)
        sc_col = ANSI_GREEN if sc_pct >= 0.0 else ANSI_YELLOW
        sc_md = float(ab.get("singleEffMhzDelta") or 0.0)
        b_scm = float(ab.get("baseSingleEffMhz") or 0.0)
        f_scm = float(ab.get("finalSingleEffMhz") or 0.0)
        sc_clk = f"  |  Clock: {ANSI_CYAN}{sc_md:+.0f} MHz ({b_scm:.0f}->{f_scm:.0f}){ANSI_RESET}" if (b_scm > 0.0 and f_scm > 0.0) else ""
        pk_mhz = float(ab.get("peakSingleCoreMhz") or 0.0)
        pk_idx = int(ab.get("peakSingleCoreIndex") if ab.get("peakSingleCoreIndex") is not None else sc_idx)
        pk_part = f"  |  Peak: {ANSI_GREEN}{pk_mhz:.0f} MHz{ANSI_RESET} (C{pk_idx})" if pk_mhz > 0.0 else ""
        out.append(f"   1-Core (C{sc_idx}): {sc_col}{sc_pct:+.2f}%{ANSI_RESET} gain{sc_clk}{pk_part}")
    elif float(ab.get("peakSingleCoreMhz") or 0.0) > 0.0:
        pk_mhz = float(ab.get("peakSingleCoreMhz") or 0.0)
        pk_idx = int(ab.get("peakSingleCoreIndex") or 0)
        out.append(f"   Peak 1-Core Boost (C{pk_idx}): {ANSI_GREEN}{pk_mhz:.0f} MHz{ANSI_RESET}")
    return out


def render_dashboard_frame(
    data_root: str,
    hw_info: Dict[str, Any],
    tel: Dict[str, Any],
    state: Optional[Dict[str, Any]],
    port: int,
    status_msg: str = "",
    qr_fullscreen: bool = False,
    selected_profile: str = "Standard",
    kernel_lockdown: Optional[str] = None,
    smu_present: Optional[bool] = None,
    auto_resume: Optional[Dict[str, Any]] = None,
    show_details: bool = False,
    bench_ab: Optional[Dict[str, Any]] = None,
    show_preflight: bool = True,
    selected_seed: Optional[Dict[str, Any]] = None,
) -> str:
    lan_ip = get_primary_lan_ip()
    control_url = f"http://{lan_ip}:{port}" if lan_ip else ""
    exports = (state or {}).get("exports") or {}
    bios_url = exports.get("biosQrUrl", "")
    uv1_code = exports.get("uv1Code", "")
    cloud_code = exports.get("cloudShareCode", "")

    if qr_fullscreen:
        lines = [ANSI_CLEAR, f"{ANSI_BOLD}{ANSI_CYAN}=== UNDERVOLTY USB — PHONE QR CODES & TRANSFER ==={ANSI_RESET}", ""]
        if bios_url:
            lines.append(f"{ANSI_GREEN}Phone BIOS Cheat-Sheet QR (works anywhere on cellular):{ANSI_RESET}")
            try:
                lines.extend(render_ansi_halfblock(encode_qr(bios_url), quiet=2))
            except ValueError as exc:
                lines.append(f"{ANSI_YELLOW}(QR omitted: {exc}){ANSI_RESET}")
            lines.append(f"{ANSI_DIM}{bios_url}{ANSI_RESET}\n")
        elif control_url:
            lines.append(f"{ANSI_CYAN}Live Phone Control Center QR (same LAN / Wi-Fi):{ANSI_RESET}")
            lines.extend(render_ansi_halfblock(encode_qr(control_url), quiet=2))
            lines.append(f"{ANSI_BOLD}{control_url}{ANSI_RESET}\n")
        else:
            lines.append(f"{ANSI_YELLOW}No LAN/Wi-Fi IP detected yet. Press [W] to connect Wi-Fi.{ANSI_RESET}\n")
        if cloud_code:
            lines.append(f"{ANSI_GREEN}8-Char Cloud Transfer Code: {ANSI_BOLD}{cloud_code}{ANSI_RESET}")
        if uv1_code:
            lines.append(f"{ANSI_DIM}Offline UV1 Code (also saved on USB UVDATA/undervolty/exports/transfer_code.txt):{ANSI_RESET}")
            lines.append(uv1_code[:120] + ("..." if len(uv1_code) > 120 else ""))
        lines.append(f"\n{ANSI_BOLD}Press [Q] to return to Live Dashboard.{ANSI_RESET}")
        return "\n".join(lines)

    cpu = hw_info.get("cpu") or {}
    state_plat = ((state or {}).get("hardware") or {}).get("platform")
    live_plat = hw_info.get("platform")
    plat = dict(live_plat) if isinstance(live_plat, dict) else {}
    if isinstance(state_plat, dict):
        st_status_plat = str((state or {}).get("status") or "")
        boot_immutable = {"nohzFullCpus", "isolatedCpus", "scalingDriver"}
        for k, v in state_plat.items():
            if k in boot_immutable:
                if (not isinstance(live_plat, dict)) or (k not in live_plat):
                    if v is not None:
                        plat[k] = v
                continue
            if v is None or v == "":
                continue
            if k == "cppcBoostUnlocked":
                if bool(v) and st_status_plat in ("RUNNING", "PAUSED", "COMPLETED"):
                    plat[k] = True
            elif st_status_plat in ("RUNNING", "PAUSED") or not plat.get(k):
                plat[k] = v
    nvme_cnt = _count_nvme_mounts()
    nvme_badge = f"{ANSI_GREEN}ZERO NVME MOUNTS (SAFE){ANSI_RESET}" if nvme_cnt == 0 else f"{ANSI_RED}{nvme_cnt} NVME MOUNTED{ANSI_RESET}"

    tctl = tel.get("tctlC")
    ccd0 = tel.get("ccd0C")
    ccd1 = tel.get("ccd1C")
    smca_ev = int(tel.get("smcaEvents") or 0)

    nohz_raw = str(plat.get("nohzFullCpus") or "").strip()
    nohz_disp = nohz_raw if (nohz_raw and nohz_raw.lower() not in ("(null)", "none", "null")) else "none"
    lockdown_mode = kernel_lockdown if kernel_lockdown is not None else get_kernel_lockdown_mode()
    has_smu = smu_present if smu_present is not None else (os.path.exists("/dev/undervolty_smu") or bool(hw_info.get("simMode")))

    lines = [
        ANSI_CLEAR,
        f"{ANSI_BOLD}{ANSI_CYAN}╔══════════════════════════════════════════════════════════════════════════════╗{ANSI_RESET}",
        f"{ANSI_BOLD}{ANSI_CYAN}║  UNDERVOLTY USB — LAYER-0 AM5 RAM-BOOT APPLIANCE   [{nvme_badge}{ANSI_CYAN}]  ║{ANSI_RESET}",
        f"{ANSI_BOLD}{ANSI_CYAN}╚══════════════════════════════════════════════════════════════════════════════╝{ANSI_RESET}",
    ]
    if lockdown_mode in ("integrity", "confidentiality") and not has_smu:
        lines.extend([
            f" {ANSI_BOLD}{ANSI_RED}⚠ SECURE BOOT KERNEL LOCKDOWN ACTIVE ({lockdown_mode}) — /dev/undervolty_smu BLOCKED!{ANSI_RESET}",
            f" {ANSI_YELLOW}  ASUS AM5: Press [X] -> BIOS (F7) -> Boot -> Secure Boot -> OS Type = Other OS -> F10{ANSI_RESET}",
            f" {ANSI_YELLOW}  MSI/Gigabyte/ASRock: Set Secure Boot = Disabled -> F10 (re-enable after tuning).{ANSI_RESET}",
            "",
        ])
    boost_tag = "  |  CPPC: 0xFF (+PBO)" if plat.get("cppcBoostUnlocked") else ""
    lines.extend([
        f" {ANSI_BOLD}CPU:{ANSI_RESET} {cpu.get('name', 'AMD Ryzen AM5')}  |  {cpu.get('archGeneration', 'AM5')}  |  FMax: {(hw_info.get('pbo') or {}).get('fmaxMhz', '--')} MHz",
        f" {ANSI_BOLD}Platform:{ANSI_RESET} {plat.get('scalingDriver', 'amd-pstate')} ({plat.get('epp', 'perf')})  |  V-Cache: {plat.get('amd3dVcacheMode') or 'N/A'}  |  nohz_full: {nohz_disp}{boost_tag}",
        f" {ANSI_BOLD}Thermal:{ANSI_RESET} Tctl={f'{tctl:.1f}C' if tctl is not None else '--'}  CCD0={f'{ccd0:.1f}C' if ccd0 is not None else '--'}  CCD1={f'{ccd1:.1f}C' if ccd1 is not None else '--'}  |  {ANSI_BOLD}SMCA:{ANSI_RESET} {(ANSI_GREEN + '0 clean' if smca_ev == 0 else ANSI_RED + str(smca_ev) + ' EVENTS')}{ANSI_RESET}",
        f" {ANSI_BOLD}Phone Web UI:{ANSI_RESET} {ANSI_GREEN + control_url + ANSI_RESET if control_url else ANSI_YELLOW + 'Offline (connect Ethernet or press [W] for Wi-Fi)' + ANSI_RESET}",
        "",
    ])

    if auto_resume and auto_resume.get("active"):
        rem_s = max(1, int(round(float(auto_resume.get("remainingSec") or 0.0))))
        ar_prof = auto_resume.get("profileName") or "tuning"
        ar_pct = float(auto_resume.get("percentComplete") or 0.0)
        lines.extend([
            f" {ANSI_BOLD}{ANSI_YELLOW}⚡ AUTO-RESUMING {ar_prof} run ({ar_pct:.1f}%) in {rem_s}s...  Press [P] to cancel & pause at CO=0{ANSI_RESET}",
            "",
        ])

    if bench_ab and bench_ab.get("active"):
        bab_step = int(bench_ab.get("step") or 1)
        bab_tot = int(bench_ab.get("totalSteps") or 4)
        bab_pct = float(bench_ab.get("percent") or 15.0)
        bab_lbl = str(bench_ab.get("stageLabel") or "Benchmarking Stock (CO=0) vs. Tuned...")
        lines.extend([
            f" {ANSI_BOLD}{ANSI_CYAN}⚡ RUNNING A/B BENCHMARK ({bab_step}/{bab_tot}, {bab_pct:.0f}%): {bab_lbl}  [Press [P] to cancel]{ANSI_RESET}",
            "",
        ])

    gpu_alive = is_gpu_orchestrator_running(data_root)
    gpu_st = reconcile_gpu_state(data_root, load_gpu_state(data_root), gpu_alive)
    gpu_live_cpu = read_gpu_live_heartbeat(data_root)
    if gpu_alive or (isinstance(gpu_live_cpu, dict) and gpu_live_cpu.get("active")):
        gp_pct = float((gpu_st or {}).get("percentComplete") or (gpu_live_cpu or {}).get("percentComplete") or 1.0)
        gp_pre = str((gpu_st or {}).get("goalPreset") or "GPU")
        gp_lbl = str(
            (gpu_live_cpu or {}).get("stageLabel")
            or (gpu_st or {}).get("stageLabel")
            or (gpu_st or {}).get("currentPhase")
            or "Initializing GPU Undervolt Finder..."
        )
        gp_w = (gpu_live_cpu or {}).get("powerWatts")
        gp_clk = (gpu_live_cpu or {}).get("coreClockMhz")
        gp_live_bits = []
        if gp_clk:
            gp_live_bits.append(f"{int(round(float(gp_clk)))} MHz")
        if gp_w is not None:
            gp_live_bits.append(f"{float(gp_w):.0f}W")
        gp_live_tag = f" ({' · '.join(gp_live_bits)})" if gp_live_bits else ""
        lines.extend([
            f" {ANSI_BOLD}{ANSI_CYAN}⚡ GPU UNDERVOLT FINDER ({gp_pre}, {gp_pct:.0f}%{gp_live_tag}): {gp_lbl[:66]}  [Press [G] for Live GPU View]{ANSI_RESET}",
            "",
        ])
    elif isinstance(gpu_st, dict) and gpu_st.get("status") == "COMPLETED":
        gp_prof = str(gpu_st.get("activeProfileName") or gpu_st.get("activeProfileFilename") or gpu_st.get("goalPreset") or "Tuned")
        gp_rec = gpu_st.get("recommended") or {}
        gp_co = int(gp_rec.get("coreClockOffsetMhz") or 0)
        gp_mem = int(gp_rec.get("memClockOffsetMhz") or 0)
        lines.extend([
            f" {ANSI_BOLD}{ANSI_GREEN}✓ GPU PROFILE READY: {gp_prof[:48]} (Core {gp_co:+d} / Mem {gp_mem:+d} MHz)  [Press [G] to view]{ANSI_RESET}",
            "",
        ])
    elif isinstance(gpu_st, dict) and gpu_st.get("status") == "ABORTED" and gpu_st.get("abortReason"):
        gp_ab = str(gpu_st.get("abortReason") or "")
        lines.extend([
            f" {ANSI_BOLD}{ANSI_RED}⚠ GPU FINDER ABORTED: {gp_ab[:110]}  [Press [G] for GPU View]{ANSI_RESET}",
            "",
        ])

    phys_cores = int(
        ((state or {}).get("hardware") or {}).get("physicalCores")
        or (hw_info.get("topology") or {}).get("physicalCores")
        or len((state or {}).get("cores") or {})
        or 8
    )
    cs_sup = bool(
        (((state or {}).get("hardware") or {}).get("curveShaper") or hw_info.get("curveShaper") or {}).get("supported", True)
    )
    est_map = get_all_usb_profile_estimates(phys_cores, curve_shaper_supported=cs_sup)
    sel_est_lbl = (est_map.get(selected_profile) or {}).get("label", "")
    sel_prof_disp = f"{selected_profile} {sel_est_lbl}".strip()

    if state and str(state.get("status") or "IDLE").upper() != "IDLE":
        st_lbl = state.get("status", "IDLE")
        prog = state.get("progress") or {}
        pct = float(prog.get("percentComplete", 0.0))
        filled = int(pct / 2.5)
        bar = "█" * filled + "░" * (40 - filled)
        csum = summarize_crash_counts(state)
        crash_str = (
            f"{csum['totalHardCrashes']} ({csum['allCoreHardCrashes']} all-core)"
            if csum["allCoreHardCrashes"] > 0
            else str(csum["totalHardCrashes"])
        )
        elap_s = resolve_state_elapsed_seconds(state, live_running=(st_lbl == "RUNNING"))
        elap_str = format_elapsed_human(elap_s) if elap_s > 0.0 else "0s"
        eta_txt = str(prog.get("etaText") or "")
        if not eta_txt and prog.get("estimatedRemainingMin"):
            eta_txt = format_estimate_badge(float(prog["estimatedRemainingMin"]))
        if st_lbl == "COMPLETED":
            time_meta = f"Run Time: {elap_str}"
        elif str(st_lbl).startswith("ABORTED"):
            time_meta = f"Elapsed: {elap_str}  |  Aborted"
        else:
            time_meta = f"Elapsed: {elap_str}" + (f"  |  ETA: {eta_txt}" if (eta_txt and eta_txt not in ("Completed", "Aborted")) else "")
        st_disp = (
            f"{ANSI_BOLD}{ANSI_RED}{st_lbl}{ANSI_RESET}"
            if str(st_lbl).startswith("ABORTED")
            else (f"{ANSI_BOLD}{ANSI_GREEN}{st_lbl}{ANSI_RESET}" if st_lbl == "COMPLETED" else str(st_lbl))
        )
        lines.append(f" {ANSI_BOLD}Status:{ANSI_RESET} {st_disp}  |  Profile: {state.get('profileName')}  |  Crashes: {crash_str}")
        lines.append(f" [{ANSI_CYAN}{bar}{ANSI_RESET}] {pct:5.1f}%  {time_meta}")
        if prog.get("activeStageLabel"):
            lines.append(f" {ANSI_DIM}{prog.get('activeStageLabel', '')}{ANSI_RESET}")
        lines.append("")
        if str(st_lbl).startswith("ABORTED"):
            ab_cat = str(state.get("abortCategory") or "").strip()
            ab_reason = str(state.get("abortReason") or "").strip() or "Run aborted cleanly (SMU reset to safe CO=0)."
            cat_tag = f" [{ab_cat}]" if ab_cat else ""
            lines.extend([
                f" {ANSI_BOLD}{ANSI_RED}⚠ RUN ABORTED{cat_tag} — SMU RESET TO SAFE CO=0{ANSI_RESET}",
                f" {ANSI_BOLD}{ANSI_RED}  Reason: {ab_reason}{ANSI_RESET}",
                f" {ANSI_YELLOW}  Press [S] to start a fresh run, [R] for RAM/EXPO Gate, or [X] to reboot to BIOS.{ANSI_RESET}",
                "",
            ])
        cores = state.get("cores") or {}
        sorted_keys = sorted(cores.keys(), key=int)
        has_final_co = any((cores.get(k) or {}).get("finalRecommendedCo") is not None for k in sorted_keys)

        if st_lbl == "COMPLETED" and has_final_co and not show_details:
            hw_state = state.get("hardware") or cpu
            guide = get_vendor_bios_guide(
                str(hw_state.get("mbVendor") or cpu.get("mbVendor") or ""),
                str(hw_state.get("mbName") or cpu.get("mbName") or ""),
            )
            fin_vals = [int(cores[k]["finalRecommendedCo"]) for k in sorted_keys if cores[k].get("finalRecommendedCo") is not None]
            avg_co = (sum(fin_vals) / len(fin_vals)) if fin_vals else 0.0
            lines.append(
                f" {ANSI_BOLD}{ANSI_GREEN}✓ TUNE COMPLETE — FINAL BIOS VALUES  "
                f"(Avg CO: {avg_co:+.1f}  |  {state.get('profileName')}  |  {elap_str}){ANSI_RESET}"
            )
            lines.append(" " + "─" * 74)
            # 4-per-row final values grid (cleanly fits 16 cores in 4 compact rows)
            for row_start in range(0, min(len(sorted_keys), 32), 4):
                row_cells: List[str] = []
                for k in sorted_keys[row_start : row_start + 4]:
                    idx = int(k)
                    fin = cores[k].get("finalRecommendedCo")
                    if fin is None:
                        cell = f"C{idx:<2d}:  --      "
                    else:
                        v = int(fin)
                        tag = "Neg" if v < 0 else ("Pos" if v > 0 else "Stk")
                        col = ANSI_GREEN if v < 0 else (ANSI_YELLOW if v > 0 else ANSI_DIM)
                        cell = f"C{idx:<2d}: {col}{v:+3d} ({tag}){ANSI_RESET}"
                    row_cells.append(cell)
                lines.append("  " + "   ".join(row_cells))
            if len(sorted_keys) > 32:
                lines.append(f" {ANSI_DIM}... +{len(sorted_keys) - 32} more cores (view full list in Phone Web UI){ANSI_RESET}")

            cs_obj = state.get("curveShaper") or {}
            if cs_obj.get("tuned") and cs_obj.get("spec"):
                lines.append(f" {ANSI_BOLD}Curve Shaper:{ANSI_RESET} {ANSI_CYAN}{cs_obj['spec']}{ANSI_RESET}  ({guide['csPath']})")

            ab_comp = compute_ab_summary(state)
            if ab_comp:
                lines.append(" " + "─" * 74)
                lines.extend(_format_tui_ab_lines(ab_comp))

            lot_tui = state.get("siliconLottery") if isinstance(state.get("siliconLottery"), dict) else None
            if not lot_tui or not lot_tui.get("tier"):
                lot_tui = compute_silicon_lottery_estimate(state)
            if isinstance(lot_tui, dict) and lot_tui.get("tier") and lot_tui.get("percentile") is not None:
                l_pct = int(lot_tui["percentile"])
                l_top = int(lot_tui.get("topPercent") or max(1, 100 - l_pct))
                is_live_l = str(lot_tui.get("source") or "") == "live-d1-cohort"
                n_chips = int(lot_tui.get("sampleSize") or lot_tui.get("liveSampleCount") or 0)
                if is_live_l:
                    src_tag = f"{ANSI_GREEN}Live Global Cohort ({n_chips} chips){ANSI_RESET}" if n_chips > 0 else f"{ANSI_GREEN}Live Global Cohort{ANSI_RESET}"
                else:
                    src_tag = f"{ANSI_YELLOW}Offline AM5 Prior{ANSI_RESET} {ANSI_DIM}(press [L] to opt-in / sync on Wi-Fi){ANSI_RESET}"
                lines.append(
                    f" {ANSI_BOLD}Silicon Lottery:{ANSI_RESET} {ANSI_CYAN}{lot_tui['tier']}{ANSI_RESET} "
                    f"(Top {l_top}% / {l_pct}th pct)  |  {src_tag}"
                )

            lines.append(" " + "─" * 74)
            lines.append(f" {ANSI_BOLD}{ANSI_GREEN}Option 1 — Permanent {guide['vendor']} UEFI BIOS (No Windows App Needed — Works on Any OS):{ANSI_RESET}")
            lines.append(f"   {ANSI_CYAN}{guide['coPath']}{ANSI_RESET}  ({guide['entryKey']} | Save: {guide['saveKey']})")
            lines.append(f"   Press [Q] Phone BIOS QR (or note values above) -> [X] Reboot to BIOS once.")
            lines.append(f" {ANSI_BOLD}Option 2 — Windows Undervolty App (1-Click Software Apply & Cloud Lottery):{ANSI_RESET}")
            lines.append(f"   Leave USB plugged in & press [O] Reboot PC to Windows for 1-click Auto-Import")
            lines.append(f"   (or transfer via .uvprofile.json / UV1: / [U] 8-Char Cloud Code).")
            lines.append(f"   {ANSI_DIM}Press [D] for Full Engineering Matrix{ANSI_RESET}")
        else:
            if not str(st_lbl).startswith("ABORTED"):
                ab_det = compute_ab_summary(state)
                if ab_det:
                    lines.extend(_format_tui_ab_lines(ab_det))
                    lines.append("")
            lines.append(f" {ANSI_BOLD}{'Core':<6} {'CCD':<5} {'CPPC':<5} {'EffMHz':<7} {'Stretch':<8} {'Rough':<6} {'Knee':<6} {'Deep':<6} {'Final':<6} {'Crash':<5}{ANSI_RESET}")
            lines.append(" " + "─" * 74)
            for k in sorted_keys[:16]:
                c = cores[k]
                sp = f"{c.get('lastStretchPpm', 1000000) / 10000.0:.2f}%"
                em = f"{c.get('lastEffectiveMhz', 0.0):.0f}" if c.get("lastEffectiveMhz") else "--"
                lines.append(
                    f" C{int(k):<5d} {c.get('ccd',0):<5d} {c.get('cppcPerfRank',0):<5d} {em:<7s} {sp:<8s} "
                    f"{str(c.get('roughLimit','—')):<6s} {str(c.get('perfKnee','—')):<6s} "
                    f"{str(c.get('deepIsolatedLimit','—')):<6s} {str(c.get('finalRecommendedCo','—')):<6s} {c.get('hardCrashes',0):<5d}"
                )
            if len(sorted_keys) > 16:
                lines.append(f" {ANSI_DIM}... +{len(sorted_keys) - 16} more cores (view full matrix in Phone Web UI){ANSI_RESET}")
    else:
        lines.append(f" {ANSI_YELLOW}No active tuning run yet. Press [S] to start {sel_prof_disp} ({phys_cores}C) ([M] to change profile).{ANSI_RESET}")
        if selected_seed:
            sm_lbl = (
                f"BCLK Shift ({int(selected_seed.get('vfShiftCo') or 0):+d} CO)"
                if selected_seed.get("recommendedSeedMode") == "bclk_shift"
                else f"Deepen {selected_seed.get('tuningProfile')} (Skip Ph 0-3)"
            )
            lines.append(f" {ANSI_CYAN}Seed Profile Active:{ANSI_RESET} {sm_lbl}  ({selected_seed.get('name', selected_seed.get('id', ''))})  {ANSI_DIM}[E] Change{ANSI_RESET}")
        if show_preflight and should_show_preflight_wizard(
            state,
            auto_resume=auto_resume,
            data_root=data_root,
            kernel_lockdown=lockdown_mode,
            smu_present=has_smu,
            usb_writable=True,
        ):
            pf = build_preflight_advisor(hw_info, data_root=data_root)
            pf_hdr = f"{ANSI_GREEN}ALL READY{ANSI_RESET}" if pf.get("allReady") else f"{ANSI_YELLOW}CHECK BIOS{ANSI_RESET}"
            lines.append("")
            lines.append(f" {ANSI_BOLD}{ANSI_CYAN}Pre-Flight BIOS & Rig Readiness ({pf.get('vendor', 'AM5')}){ANSI_RESET}  [{pf_hdr}]  {ANSI_DIM}([F] Hide){ANSI_RESET}")
            lines.append(" " + "─" * 74)
            for it in pf.get("items") or []:
                st_it = it.get("status", "info")
                if st_it == "warn":
                    icon = f"{ANSI_YELLOW}⚠{ANSI_RESET}"
                elif st_it == "ok":
                    icon = f"{ANSI_GREEN}✓{ANSI_RESET}"
                else:
                    icon = f"{ANSI_CYAN}★{ANSI_RESET}"
                extra_path = f"  {ANSI_DIM}[{it['biosPath']}]{ANSI_RESET}" if it.get("id") == "core_watchdog" and it.get("biosPath") else ""
                lines.append(f"  {icon} {it.get('title', '')}: {ANSI_BOLD}{it.get('badge', '')}{ANSI_RESET}{extra_path}")

    if status_msg:
        lines.append(f"\n {ANSI_CYAN}» {status_msg}{ANSI_RESET}")

    is_idle_view = not state or str(state.get("status") or "IDLE").upper() == "IDLE"
    detail_hint = f"   {ANSI_BOLD}[D]{ANSI_RESET} {'Summary' if show_details else 'Matrix'}" if (state and state.get("status") == "COMPLETED") else ""
    pf_hint = f"   {ANSI_BOLD}[F]{ANSI_RESET} Pre-Flight" if is_idle_view else ""
    seed_hint = f"   {ANSI_BOLD}[E]{ANSI_RESET} Seed" if is_idle_view else ""
    lines.extend([
        "",
        f" {ANSI_BOLD}[S]{ANSI_RESET} Start ({sel_prof_disp})   {ANSI_BOLD}[M]{ANSI_RESET} Profile   {ANSI_BOLD}[P]{ANSI_RESET} Pause/Resume   {ANSI_BOLD}[R]{ANSI_RESET} RAM Gate   {ANSI_BOLD}[B]{ANSI_RESET} A/B Bench{detail_hint}{pf_hint}{seed_hint}",
        f" {ANSI_BOLD}[W]{ANSI_RESET} Wi-Fi   {ANSI_BOLD}[L]{ANSI_RESET} Leaderboard   {ANSI_BOLD}[G]{ANSI_RESET} GPU View   {ANSI_BOLD}[Q]{ANSI_RESET} QR   {ANSI_BOLD}[U]{ANSI_RESET} Cloud   {ANSI_BOLD}[0]{ANSI_RESET} CO=0   {ANSI_BOLD}[O]{ANSI_RESET} Reboot   {ANSI_BOLD}[X]{ANSI_RESET} BIOS",
    ])
    return "\n".join(lines)


def _fmt_gpu_phase_strip(phase_idx: int, status_str: str) -> str:
    names = ("P0 Stock", "P1 V/F", "P2 Transients", "P3 GDDR7", "P4 Soak&AB")
    parts: List[str] = []
    for i, nm in enumerate(names):
        if status_str == "COMPLETED" or (status_str == "RUNNING" and i < phase_idx):
            parts.append(f"{ANSI_GREEN}✓{nm}{ANSI_RESET}")
        elif status_str == "RUNNING" and i == phase_idx:
            parts.append(f"{ANSI_BOLD}{ANSI_CYAN}▶{nm}{ANSI_RESET}")
        elif status_str == "ABORTED" and i == phase_idx:
            parts.append(f"{ANSI_BOLD}{ANSI_RED}✗{nm}{ANSI_RESET}")
        else:
            parts.append(f"{ANSI_DIM}{nm}{ANSI_RESET}")
    return " -> ".join(parts)


def _wrap_text_lines(text: str, width: int = 74, max_lines: int = 3) -> List[str]:
    words = str(text or "").split()
    out: List[str] = []
    cur = ""
    for w in words:
        if not cur:
            cur = w
        elif len(cur) + 1 + len(w) <= width:
            cur += " " + w
        else:
            out.append(cur)
            cur = w
            if len(out) >= max_lines:
                break
    if cur and len(out) < max_lines:
        out.append(cur)
    return out


def render_gpu_dashboard_frame(
    data_root: str,
    gpu_status: Optional[Dict[str, Any]],
    gpu_state: Optional[Dict[str, Any]],
    gpu_live: Optional[Dict[str, Any]],
    port: int,
    selected_preset: str = "SweetSpot",
    selected_profile: str = "Standard",
    selected_stress_op: str = "combined",
    gpu_probing: bool = False,
    stress_inflight: bool = False,
    last_stress_summary: Optional[Dict[str, Any]] = None,
    status_msg: str = "",
    gpu_alive: Optional[bool] = None,
) -> str:
    lan_ip = get_primary_lan_ip()
    gpu_web_url = f"http://{lan_ip}:{port}/?view=gpu" if lan_ip else ""
    gs = gpu_status if isinstance(gpu_status, dict) else {}
    primary = gs.get("primaryGpu") if isinstance(gs.get("primaryGpu"), dict) else None
    sc = gs.get("stressCapabilities") if isinstance(gs.get("stressCapabilities"), dict) else {}
    boot_diag = gs.get("bootDiag") if isinstance(gs.get("bootDiag"), dict) else {}
    gst = gpu_state if isinstance(gpu_state, dict) else None
    glive = gpu_live if isinstance(gpu_live, dict) else None

    finder_alive = bool(gpu_alive) if gpu_alive is not None else is_gpu_orchestrator_running(data_root)
    live_active = bool(glive and glive.get("active"))
    live_mode = str((glive or {}).get("mode") or "")
    effective_stress = bool(stress_inflight or (live_active and live_mode == "standalone_stress"))

    eff_status = str((gst or {}).get("status") or "IDLE").upper()
    if finder_alive or (live_active and live_mode == "finder"):
        eff_status = "RUNNING"

    lines = [
        ANSI_CLEAR,
        f"{ANSI_BOLD}{ANSI_CYAN}╔══════════════════════════════════════════════════════════════════════════════╗{ANSI_RESET}",
        f"{ANSI_BOLD}{ANSI_CYAN}║  UNDERVOLTY USB — GPU UNDERVOLT FINDER & STRESS LAB   [View: GPU | [C] CPU]  ║{ANSI_RESET}",
        f"{ANSI_BOLD}{ANSI_CYAN}╚══════════════════════════════════════════════════════════════════════════════╝{ANSI_RESET}",
    ]

    if gpu_probing and primary is None:
        lines.append(f" {ANSI_CYAN}Probing GPU hardware, NVML v1, CUDA/Tensor & Vulkan 3D/RT engines...{ANSI_RESET}")
    elif primary:
        drv_str = str(primary.get("driverVersion") or primary.get("activeDriver") or "unbound")
        lines.append(
            f" {ANSI_BOLD}GPU:{ANSI_RESET} {primary.get('gpuName', 'GPU')} ({primary.get('pciDeviceId', '')})  |  "
            f"{ANSI_BOLD}Driver:{ANSI_RESET} {drv_str}"
        )
        badges: List[str] = []
        if gs.get("gpuRuntimeMounted"):
            badges.append(f"{ANSI_GREEN}[Runtime: RAM]{ANSI_RESET}")
        else:
            badges.append(f"{ANSI_YELLOW}[Runtime: Absent]{ANSI_RESET}")
        if primary.get("nvmlAvailable"):
            badges.append(f"{ANSI_GREEN}[NVML v1]{ANSI_RESET}")
        if sc.get("cudaAvailable"):
            badges.append(f"{ANSI_GREEN}[{'CUDA+Tensor' if sc.get('tensorCoresSupported') else 'CUDA PTX'}]{ANSI_RESET}")
        elif sc.get("vulkanComputeFallback"):
            badges.append(f"{ANSI_GREEN}[Vulkan Compute]{ANSI_RESET}")
        if sc.get("vulkan3dSupported"):
            badges.append(f"{ANSI_GREEN}[Vulkan 3D]{ANSI_RESET}")
        if sc.get("rtCoresSupported"):
            badges.append(f"{ANSI_GREEN}[Vulkan RT]{ANSI_RESET}")
        if gpu_probing:
            badges.append(f"{ANSI_CYAN}[Probing...]{ANSI_RESET}")
        lines.append(" " + " ".join(badges))

        if not primary.get("liveTuningAvailable") and not finder_alive:
            ld = str(boot_diag.get("kernelLockdown") or "none").lower()
            is_err = (ld in ("integrity", "confidentiality")) or bool(boot_diag.get("kmodError") or boot_diag.get("mountError"))
            col = ANSI_RED if is_err else ANSI_YELLOW
            exp_txt = str(primary.get("explanation") or "Live GPU tuning unavailable (Probe Only).")
            for idx_w, ln in enumerate(_wrap_text_lines(exp_txt, width=74, max_lines=3)):
                prefix = "⚠ " if idx_w == 0 else "  "
                lines.append(f" {col}{prefix}{ln}{ANSI_RESET}")
    else:
        lines.append(f" {ANSI_YELLOW}No discrete NVIDIA/AMD PCI GPU detected (manual .uvgpu.json export ready).{ANSI_RESET}")

    # Live GPU Telemetry Bar (prefer fresh RAM live heartbeat over cached probe)
    lt_probe = (primary.get("liveTelemetry") or {}) if primary else {}
    use_live = bool(glive and (glive.get("active") or glive.get("coreClockMhz") is not None or glive.get("powerWatts") is not None))
    c_mhz = glive.get("coreClockMhz") if (use_live and glive and glive.get("coreClockMhz") is not None) else lt_probe.get("coreClockMhz")
    m_mhz = glive.get("memClockMhz") if (use_live and glive and glive.get("memClockMhz") is not None) else lt_probe.get("memClockMhz")
    pwr_w = glive.get("powerWatts") if (use_live and glive and glive.get("powerWatts") is not None) else lt_probe.get("powerDrawWatts")
    pwr_lim = glive.get("powerLimitWatts") if (use_live and glive and glive.get("powerLimitWatts") is not None) else lt_probe.get("powerLimitWatts")
    temp_c = glive.get("tempC") if (use_live and glive and glive.get("tempC") is not None) else lt_probe.get("tempC")
    fan_p = glive.get("fanPct") if (use_live and glive and glive.get("fanPct") is not None) else lt_probe.get("fanSpeedPct")
    pstate = glive.get("pstate") if (use_live and glive and glive.get("pstate") is not None) else lt_probe.get("pstate")
    g_util = glive.get("gpuUtilPct") if (use_live and glive and glive.get("gpuUtilPct") is not None) else lt_probe.get("gpuUtilizationPct")
    c_off = glive.get("coreOffsetMhz") if (use_live and glive and glive.get("coreOffsetMhz") is not None) else lt_probe.get("coreClockOffsetMhz")
    m_off = glive.get("memOffsetMhz") if (use_live and glive and glive.get("memOffsetMhz") is not None) else lt_probe.get("memClockOffsetMhz")
    max_cap = glive.get("maxLockedClockMhz") if (use_live and glive) else None

    c_str = f"{int(round(float(c_mhz)))} MHz" if c_mhz is not None else "-- MHz"
    if c_off is not None and int(c_off) != 0:
        c_str += f" ({int(c_off):+d})"
    if max_cap:
        c_str += f" Cap {int(max_cap)}"
    m_str = f"{int(round(float(m_mhz)))} MHz" if m_mhz is not None else "-- MHz"
    if m_off is not None and int(m_off) != 0:
        m_str += f" ({int(m_off):+d})"
    w_str = f"{float(pwr_w):.1f}W" if pwr_w is not None else "--W"
    if pwr_lim:
        w_str += f"/{int(round(float(pwr_lim)))}W"
    t_str = f"{float(temp_c):.0f}C" if temp_c is not None else "--C"
    f_str = f"{int(round(float(fan_p)))}%" if fan_p is not None else "--%"
    p_str = f"P{int(pstate)}" if pstate is not None else "P--"
    u_str = f"{int(round(float(g_util)))}%" if g_util is not None else "--%"

    tick_tag = f"{ANSI_GREEN}● LIVE{ANSI_RESET}" if (finder_alive or effective_stress) else f"{ANSI_DIM}○ IDLE{ANSI_RESET}"
    lines.extend([
        f" {ANSI_BOLD}Live Telemetry [{tick_tag}{ANSI_BOLD}]:{ANSI_RESET} Core {ANSI_CYAN}{c_str}{ANSI_RESET}  |  GDDR7 {ANSI_CYAN}{m_str}{ANSI_RESET}",
        f"   Power {ANSI_YELLOW}{w_str}{ANSI_RESET}  |  Temp {t_str}  |  Fan {f_str}  |  {p_str}  |  Util {u_str}",
        f" {ANSI_BOLD}Phone Web UI:{ANSI_RESET} {ANSI_GREEN + gpu_web_url + ANSI_RESET if gpu_web_url else ANSI_DIM + 'Offline (press [C] then [W] for Wi-Fi)' + ANSI_RESET}",
        "",
    ])

    # 5-Phase Pipeline & Progress
    p_idx = int((glive or {}).get("phaseIndex") if (live_active and live_mode == "finder") else ((gst or {}).get("phaseIndex") or 0))
    pct = float((gst or {}).get("percentComplete") or (glive or {}).get("percentComplete") or (1.0 if finder_alive else 0.0))
    if finder_alive and pct < 1.0:
        pct = 1.0
    filled = max(0, min(40, int(pct / 2.5)))
    bar = "█" * filled + "░" * (40 - filled)

    elap_s = float((glive or {}).get("runElapsedSec") or 0.0)
    step_elap = float((glive or {}).get("stepElapsedSec") or 0.0)
    step_tgt = float((glive or {}).get("stepTargetSec") or 0.0)
    step_tag = f"  |  Step {step_elap:.0f}s/{step_tgt:.0f}s" if (live_active and step_tgt > 0.0) else ""
    elap_tag = f"Elapsed {format_elapsed_human(elap_s)}" if elap_s > 0.0 else ""

    st_col = ANSI_GREEN if eff_status in ("COMPLETED", "RUNNING") else (ANSI_RED if eff_status == "ABORTED" else ANSI_YELLOW)
    pre_disp = str((gst or {}).get("goalPreset") or selected_preset)
    prof_disp = str((gst or {}).get("tuneProfile") or selected_profile)
    time_suffix = f"  |  {elap_tag}{step_tag}" if (elap_tag or step_tag) else ""
    lines.append(f" {ANSI_BOLD}Pipeline:{ANSI_RESET} {_fmt_gpu_phase_strip(p_idx, eff_status)}")
    lines.append(
        f" {ANSI_BOLD}Status:{ANSI_RESET} {ANSI_BOLD}{st_col}{eff_status}{ANSI_RESET}  |  "
        f"Preset: {pre_disp} / {prof_disp}{time_suffix}"
    )
    lines.append(f" [{ANSI_CYAN}{bar}{ANSI_RESET}] {pct:5.1f}%")

    stage_txt = str(
        ((glive or {}).get("stageLabel") if (live_active and live_mode == "finder") else "")
        or (gst or {}).get("stageLabel")
        or ("Phase 0/4: Starting GPU Undervolt Finder..." if finder_alive else "Ready. Press [S] to start GPU Finder or [T] to run a stress check.")
    )
    lines.append(f" {ANSI_DIM}{stage_txt[:76]}{ANSI_RESET}")

    if effective_stress:
        s_op = str((glive or {}).get("op") or selected_stress_op).upper()
        s_lbl = str((glive or {}).get("stageLabel") or f"Running standalone {s_op} stress...")
        s_prog = f" ({step_elap:.1f}s/{step_tgt:.1f}s)" if step_tgt > 0.0 else ""
        lines.append(f" {ANSI_BOLD}{ANSI_CYAN}⚡ STRESS [{s_op}]{s_prog}: {s_lbl[:60]}{ANSI_RESET}")
    else:
        lr = last_stress_summary
        if lr is None and isinstance(glive, dict) and glive.get("mode") == "standalone_stress" and isinstance(glive.get("lastResult"), dict):
            lr = glive["lastResult"]
        if isinstance(lr, dict):
            lr_op = str(lr.get("op") or "stress").upper()
            lr_m = lr.get("metrics") if isinstance(lr.get("metrics"), dict) else {}
            if lr.get("ok"):
                if lr_op == "VRAM":
                    lines.append(
                        f" {ANSI_BOLD}{ANSI_GREEN}✓ STRESS [VRAM] PASS:{ANSI_RESET} "
                        f"{float(lr_m.get('vramBandwidthGbs') or 0.0):.1f} GB/s · Checksum clean"
                    )
                else:
                    rt_bit = f" · {float(lr.get('rtMraysPerSec') or 0.0):.0f} MRays/s" if float(lr.get("rtMraysPerSec") or 0.0) > 0 else ""
                    lines.append(
                        f" {ANSI_BOLD}{ANSI_GREEN}✓ STRESS [{lr_op}] PASS:{ANSI_RESET} "
                        f"{float(lr_m.get('computeGflops') or 0.0):.0f} GFLOPS · "
                        f"{float(lr_m.get('renderScoreFps') or 0.0):.0f} 3D FPS{rt_bit}"
                    )
            else:
                lines.append(
                    f" {ANSI_BOLD}{ANSI_RED}✗ STRESS [{lr_op}] FAILED:{ANSI_RESET} "
                    f"{str(lr.get('failureReason') or lr.get('error') or 'error')[:60]}"
                )

    lines.append("")
    if eff_status == "ABORTED" and gst:
        ab_r = str(gst.get("abortReason") or gst.get("stageLabel") or "Aborted cleanly.")
        lines.append(f" {ANSI_BOLD}{ANSI_RED}⚠ GPU FINDER ABORTED — GPU RESET TO STOCK (0 / 0){ANSI_RESET}")
        for ln in _wrap_text_lines(ab_r, width=74, max_lines=2):
            lines.append(f" {ANSI_RED}  {ln}{ANSI_RESET}")
    elif eff_status == "COMPLETED" and gst and isinstance(gst.get("recommended"), dict):
        rec = gst.get("recommended") or {}
        base = gst.get("baseline") or {}
        tun = gst.get("tuned") or {}
        dl = gst.get("delta") or {}
        co_r = int(rec.get("coreClockOffsetMhz") or 0)
        cap_r = f"{rec['maxLockedClockMhz']} MHz" if rec.get("maxLockedClockMhz") else "Unlocked"
        mem_r = int(rec.get("memClockOffsetMhz") or 0)
        lines.append(
            f" {ANSI_BOLD}{ANSI_GREEN}✓ GPU TUNE COMPLETE — Core {co_r:+d} MHz | Cap {cap_r} | Mem {mem_r:+d} MHz{ANSI_RESET}"
        )
        lines.append(" " + "─" * 74)
        lines.append(f"  {'Metric':<18} {'Stock (0/0)':<16} {'Tuned':<16} {'Delta':<18}")
        b_clk = f"{base.get('coreClockMhz', 0)} MHz"
        t_clk = f"{tun.get('coreClockMhz', 0)} MHz"
        b_pt = f"{float(base.get('powerWatts') or 0):.0f}W / {float(base.get('tempC') or 0):.0f}C"
        t_pt = f"{float(tun.get('powerWatts') or 0):.0f}W / {float(tun.get('tempC') or 0):.0f}C"
        b_gf = f"{float(base.get('computeGflops') or 0):.0f} GF"
        t_gf = f"{float(tun.get('computeGflops') or 0):.0f} GF"
        b_bw = f"{float(base.get('vramBandwidthGbs') or 0):.1f} GB/s"
        t_bw = f"{float(tun.get('vramBandwidthGbs') or 0):.1f} GB/s"
        lines.append(
            f"  {'Core Clock':<18} {b_clk:<16} {t_clk:<16} {int(dl.get('clockDeltaMhz') or 0):+d} MHz"
        )
        lines.append(
            f"  {'Power / Temp':<18} {b_pt:<16} {t_pt:<16} "
            f"{float(dl.get('powerDeltaWatts') or 0):+.1f}W / {float(dl.get('tempDeltaC') or 0):+.1f}C"
        )
        lines.append(
            f"  {'Compute / 3D':<18} {b_gf:<16} {t_gf:<16} {float(dl.get('perfDeltaPct') or 0):+.2f}%"
        )
        lines.append(
            f"  {'GDDR7 Bandwidth':<18} {b_bw:<16} {t_bw:<16} {float(dl.get('vramBandwidthDeltaPct') or 0):+.2f}%"
        )
        fn_p = str(gst.get("activeProfileFilename") or "")
        if fn_p:
            lines.append(f" {ANSI_CYAN}Saved USB Profile:{ANSI_RESET} {fn_p}  {ANSI_DIM}(Auto-imports in Windows Undervolty){ANSI_RESET}")
    else:
        steps = list((gst or {}).get("steps") or [])[-5:]
        if steps:
            lines.append(f" {ANSI_BOLD}{'Phase':<6} {'Core':<7} {'Mem':<7} {'Outcome':<14} {'Clock':<9} {'Power':<8} {'Temp':<6} {'GDDR7':<9}{ANSI_RESET}")
            lines.append(" " + "─" * 74)
            for sp in steps:
                p_lbl = f"P{int(sp.get('phaseIndex') or 0)}"
                co_s = f"{int(sp.get('coreOffsetMhz') or 0):+d}"
                mm_s = f"{int(sp.get('memOffsetMhz') or 0):+d}"
                oc = str(sp.get("outcome") or "")[:13]
                clk_s = f"{int(sp.get('coreClockMhz') or 0)}MHz" if sp.get("coreClockMhz") else "--"
                pw_s = f"{float(sp.get('powerWatts') or 0):.0f}W" if sp.get("powerWatts") else "--"
                tp_s = f"{float(sp.get('tempC') or 0):.0f}C" if sp.get("tempC") else "--"
                bw_s = f"{float(sp.get('vramBandwidthGbs') or 0):.1f}GB/s" if sp.get("vramBandwidthGbs") else "--"
                lines.append(f" {p_lbl:<6} {co_s:<7} {mm_s:<7} {oc:<14} {clk_s:<9} {pw_s:<8} {tp_s:<6} {bw_s:<9}")
        else:
            lines.append(
                f" {ANSI_DIM}Selected: {get_gpu_goal_display_name(selected_preset)} / {selected_profile}  |  "
                f"Stress Op: {selected_stress_op}{ANSI_RESET}"
            )

    if status_msg:
        lines.append(f"\n {ANSI_CYAN}» {status_msg}{ANSI_RESET}")

    lines.extend([
        "",
        f" {ANSI_BOLD}[S]{ANSI_RESET} Start ({selected_preset}/{selected_profile})   {ANSI_BOLD}[1]{ANSI_RESET} Preset   {ANSI_BOLD}[2]{ANSI_RESET} Profile   {ANSI_BOLD}[P]{ANSI_RESET} Stop   {ANSI_BOLD}[0]{ANSI_RESET} Stock 0/0",
        f" {ANSI_BOLD}[T]{ANSI_RESET} Stress ({selected_stress_op})   {ANSI_BOLD}[3]{ANSI_RESET} Op   {ANSI_BOLD}[R]{ANSI_RESET} Re-Probe   {ANSI_BOLD}[E]{ANSI_RESET} Export .uvgpu   {ANSI_BOLD}[C]{ANSI_RESET} CPU View   {ANSI_BOLD}[O]{ANSI_RESET} Reboot",
    ])
    return "\n".join(lines)


def _open_ram_gpu_orch_log() -> int:
    """Open RAM-backed /tmp/undervolty-gpu-orch.log with O_CLOEXEC for child stdout/stderr (0 FAT32 FDs)."""
    return os.open(
        "/tmp/undervolty-gpu-orch.log",
        os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_CLOEXEC", 0),
        0o644,
    )


def run_tui(data_root: str, port: int, hwctl_bin: str, orchestrator_script: str, once: bool = False) -> int:
    pin_to_housekeeping_cpu()
    backend = HardwareBackend(hwctl_bin=hwctl_bin) if os.path.exists(hwctl_bin) else None
    hw_info = backend.info() if backend else {"cpu": {"name": "AMD Ryzen AM5"}, "platform": {}}

    if once:
        tel = backend.telemetry() if backend else {}
        st = load_state_resilient(data_root, repair=False)
        ar = read_auto_resume_status(data_root)
        bab = read_bench_ab_status(data_root)
        print(render_dashboard_frame(data_root, hw_info, tel, st, port, auto_resume=ar, bench_ab=bab))
        return 0

    fd = sys.stdin.fileno()
    old_tty = termios.tcgetattr(fd) if sys.stdin.isatty() else None
    runner_proc: Optional[subprocess.Popen] = None
    gpu_runner_proc: Optional[subprocess.Popen] = None
    view_mode = "cpu"  # "cpu" | "gpu"
    qr_mode = False
    show_details = False
    show_preflight = True
    seed_idx = 0
    matching_seeds: List[Dict[str, Any]] = scan_matching_usb_profiles(data_root, hw_info=hw_info)
    was_bench_ab_active = False
    profile_choices = ["Express", "Standard", "Overnight", "FullWeek"]
    profile_idx = 1  # Standard
    gpu_presets = ["SweetSpot", "Quiet", "MaxFps"]
    gpu_preset_idx = 0
    gpu_profiles = ["Quick", "Standard", "Overnight"]
    gpu_profile_idx = 1
    gpu_stress_ops = ["combined", "transient", "vram"]
    gpu_stress_op_idx = 0
    gpu_lock = threading.Lock()
    gpu_status_cache: Optional[Dict[str, Any]] = None
    gpu_probing = False
    gpu_last_probe_ts = 0.0
    gpu_stress_inflight = False
    gpu_last_stress: Optional[Dict[str, Any]] = None
    gpu_orch_script = os.path.join(os.path.dirname(os.path.abspath(orchestrator_script)), "undervolty_gpu_orchestrator.py")
    confirm_bios_until = 0.0
    confirm_reboot_until = 0.0
    confirm_fresh_until = 0.0
    status_msg = "USB persistence ready at " + data_root

    def _is_running() -> bool:
        return (runner_proc is not None and runner_proc.poll() is None) or is_orchestrator_running(data_root)

    def _is_gpu_finder_running() -> bool:
        return (gpu_runner_proc is not None and gpu_runner_proc.poll() is None) or is_gpu_orchestrator_running(data_root)

    def _trigger_gpu_probe_bg(probe_stress: bool = True) -> None:
        nonlocal gpu_probing, gpu_status_cache, gpu_last_probe_ts
        with gpu_lock:
            if gpu_probing:
                return
            gpu_probing = True

        def _bg() -> None:
            nonlocal gpu_probing, gpu_status_cache, gpu_last_probe_ts
            try:
                active_now = _is_gpu_finder_running() or gpu_stress_inflight
                res = probe_usb_gpu_status(
                    data_root=data_root,
                    probe_stress=(probe_stress and not active_now),
                    skip_nvml=active_now,
                )
                with gpu_lock:
                    gpu_status_cache = res
                    gpu_last_probe_ts = time.monotonic()
            except Exception:
                pass
            finally:
                with gpu_lock:
                    gpu_probing = False

        threading.Thread(target=_bg, daemon=True).start()

    def _launch_gpu_finder() -> bool:
        nonlocal gpu_runner_proc, status_msg
        if _is_running():
            status_msg = "Pause active CPU run before starting GPU Undervolt Finder."
            return False
        if _is_gpu_finder_running() or gpu_stress_inflight:
            status_msg = "GPU Finder or standalone stress is already running."
            return False
        preset_g = gpu_presets[gpu_preset_idx]
        prof_g = gpu_profiles[gpu_profile_idx]
        clear_gpu_stop(data_root)
        cmd = [
            sys.executable,
            gpu_orch_script,
            "--data-root", data_root,
            "--gpustress", DEFAULT_GPUSTRESS_BIN,
            "--preset", preset_g,
            "--profile", prof_g,
        ]
        log_fd = -1
        try:
            log_fd = _open_ram_gpu_orch_log()
            gpu_runner_proc = subprocess.Popen(cmd, stdout=log_fd, stderr=subprocess.STDOUT)
            status_msg = f"Started 5-phase GPU Undervolt Finder ({preset_g} / {prof_g}, pid {gpu_runner_proc.pid})."
            return True
        except Exception as exc:
            status_msg = f"Failed to start GPU Finder: {exc}"
            return False
        finally:
            if log_fd >= 0:
                try:
                    os.close(log_fd)
                except OSError:
                    pass

    def _launch_gpu_stress_bg(op_name: str) -> bool:
        nonlocal gpu_stress_inflight, gpu_last_stress, status_msg
        if _is_running():
            status_msg = "Pause active CPU run before running standalone GPU stress."
            return False
        if _is_gpu_finder_running() or gpu_stress_inflight:
            status_msg = "Wait for active GPU Finder or stress operation to finish."
            return False
        gpu_stress_inflight = True
        status_msg = f"Running live GPU stress ({op_name}) — watching 1s telemetry..."

        def _bg() -> None:
            nonlocal gpu_stress_inflight, gpu_last_stress, status_msg
            try:
                s_res = run_standalone_gpu_stress(
                    op=op_name,
                    duration_ms=4000,
                    pulses=6,
                    passes=12,
                    data_root=data_root,
                )
                r_obj = s_res.get("result") if isinstance(s_res.get("result"), dict) else {}
                r_met = r_obj.get("metrics") if isinstance(r_obj.get("metrics"), dict) else {}
                gpu_last_stress = {
                    "ok": bool(s_res.get("ok")),
                    "op": op_name,
                    "metrics": r_met,
                    "rtMraysPerSec": r_obj.get("rtMraysPerSec", 0.0),
                    "failureReason": r_obj.get("failureReason") or s_res.get("error") or "",
                }
                if s_res.get("ok"):
                    status_msg = (
                        f"GPU stress ({op_name}) PASS: GFLOPS={float(r_met.get('computeGflops') or 0):.0f}, "
                        f"FPS={float(r_met.get('renderScoreFps') or 0):.0f}, "
                        f"GDDR7={float(r_met.get('vramBandwidthGbs') or 0):.1f} GB/s."
                    )
                else:
                    status_msg = f"GPU stress ({op_name}) FAILED: {gpu_last_stress['failureReason'] or 'error'}"
            except Exception as exc:
                gpu_last_stress = {"ok": False, "op": op_name, "metrics": {}, "failureReason": str(exc)}
                status_msg = f"GPU stress ({op_name}) error: {exc}"
            finally:
                gpu_stress_inflight = False

        threading.Thread(target=_bg, daemon=True).start()
        return True

    def _launch(extra_args: List[str], launch_msg: str = "") -> bool:
        nonlocal runner_proc, status_msg
        if _is_running():
            status_msg = "Busy: wait for active run/benchmark to finish (or press [P] to pause)."
            return False
        if _is_gpu_finder_running() or gpu_stress_inflight:
            status_msg = "GPU Undervolt Finder is currently running — press [G] to stop it before CPU tuning."
            return False
        clear_control_commands(data_root)
        cmd = [sys.executable, orchestrator_script, "--data-root", data_root, "--hwctl", hwctl_bin] + extra_args
        runner_proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        status_msg = launch_msg or f"Launched orchestrator (pid {runner_proc.pid})"
        return True

    try:
        if old_tty is not None:
            tty.setcbreak(fd)
        last_tel: Dict[str, Any] = {}
        last_tel_ts = 0.0
        while True:
            running_now = _is_running()
            gpu_finder_now = _is_gpu_finder_running()
            gpu_active_now = gpu_finder_now or gpu_stress_inflight
            now_m = time.monotonic()
            # During active single-core boost probes, defer all CPU 0 SMN/USB/tty1 activity
            # so the idle CCD remains in deep C6 (while still honoring keypresses immediately).
            if running_now and is_quiet_bench_active():
                rlist_q, _, _ = select.select([sys.stdin], [], [], 0.5)
                if not rlist_q:
                    continue
                st = load_state_resilient(data_root, repair=False)
                ar = read_auto_resume_status(data_root)
            else:
                ar = read_auto_resume_status(data_root)
                bab = read_bench_ab_status(data_root)
                bab_active = bool(bab and bab.get("active"))
                st = load_state_resilient(data_root, repair=False)
                if bab_active:
                    was_bench_ab_active = True
                elif was_bench_ab_active and not running_now:
                    was_bench_ab_active = False
                    status_msg = str((bab or {}).get("message") or "A/B Benchmark complete — Stock (CO=0) vs. Tuned updated!")

                if view_mode == "gpu":
                    with gpu_lock:
                        gs_snap = dict(gpu_status_cache) if isinstance(gpu_status_cache, dict) else None
                        probing_snap = bool(gpu_probing)
                        last_p_ts = gpu_last_probe_ts
                    if gs_snap is None and not probing_snap:
                        _trigger_gpu_probe_bg(probe_stress=True)
                        probing_snap = True
                    elif (not gpu_active_now) and (not probing_snap) and (now_m - last_p_ts) >= 3.0:
                        _trigger_gpu_probe_bg(probe_stress=False)
                    gst_cur = reconcile_gpu_state(data_root, load_gpu_state(data_root), gpu_finder_now)
                    glive_cur = read_gpu_live_heartbeat(data_root)
                    sys.stdout.write(
                        render_gpu_dashboard_frame(
                            data_root=data_root,
                            gpu_status=gs_snap,
                            gpu_state=gst_cur,
                            gpu_live=glive_cur,
                            port=port,
                            selected_preset=gpu_presets[gpu_preset_idx],
                            selected_profile=gpu_profiles[gpu_profile_idx],
                            selected_stress_op=gpu_stress_ops[gpu_stress_op_idx],
                            gpu_probing=probing_snap,
                            stress_inflight=gpu_stress_inflight,
                            last_stress_summary=gpu_last_stress,
                            status_msg=status_msg,
                            gpu_alive=gpu_finder_now,
                        )
                    )
                    sys.stdout.flush()
                else:
                    if running_now:
                        hwm_tel = read_hwmon_telemetry(fallback_smca_events=int(last_tel.get("smcaEvents") or 0))
                        if hwm_tel is not None:
                            tel = hwm_tel
                            last_tel = tel
                            last_tel_ts = now_m
                        elif backend and ((now_m - last_tel_ts) >= 2.5 or not last_tel):
                            tel = backend.telemetry()
                            last_tel = tel
                            last_tel_ts = now_m
                        else:
                            tel = last_tel
                    else:
                        tel = backend.telemetry() if backend else {}
                        last_tel = tel
                        last_tel_ts = now_m
                    selected_seed = matching_seeds[seed_idx - 1] if (1 <= seed_idx <= len(matching_seeds)) else None
                    sys.stdout.write(
                        render_dashboard_frame(
                            data_root, hw_info, tel, st, port, status_msg, qr_mode,
                            selected_profile=profile_choices[profile_idx],
                            auto_resume=ar,
                            show_details=show_details,
                            bench_ab=bab,
                            show_preflight=show_preflight,
                            selected_seed=selected_seed,
                        )
                    )
                    sys.stdout.flush()

                wait_sec = 0.5 if (ar and ar.get("active")) else (1.0 if (bab_active or gpu_active_now) else (1.5 if view_mode == "gpu" else 2.0))
                rlist, _, _ = select.select([sys.stdin], [], [], wait_sec)
                if not rlist:
                    continue
            ch = sys.stdin.read(1).lower()
            if ch == "y" and time.monotonic() < confirm_bios_until:
                if _is_gpu_finder_running():
                    request_gpu_stop(data_root)
                    _dl = time.monotonic() + 1.5
                    while time.monotonic() < _dl and _is_gpu_finder_running():
                        time.sleep(0.1)
                if backend:
                    backend.reset_co()
                    try:
                        backend.reset_cs()
                    except Exception:
                        pass
                status_msg = "Rebooting directly into UEFI BIOS (remounting UVDATA read-only)..."
                reboot_to_uefi_bios(dry_run=False)
                time.sleep(2.0)
                continue
            if ch == "y" and time.monotonic() < confirm_reboot_until:
                if _is_gpu_finder_running():
                    request_gpu_stop(data_root)
                    _dl = time.monotonic() + 1.5
                    while time.monotonic() < _dl and _is_gpu_finder_running():
                        time.sleep(0.1)
                if backend:
                    backend.reset_co()
                    try:
                        backend.reset_cs()
                    except Exception:
                        pass
                status_msg = "Rebooting PC cleanly (remounting UVDATA read-only)..."
                reboot_system(dry_run=False)
                time.sleep(2.0)
                continue
            confirm_bios_until = 0.0
            confirm_reboot_until = 0.0
            if ch != "s":
                confirm_fresh_until = 0.0

            if view_mode == "gpu":
                if ch in ("c", "g"):
                    view_mode = "cpu"
                    status_msg = "Switched to CPU Tuning view."
                elif ch == "1":
                    gpu_preset_idx = (gpu_preset_idx + 1) % len(gpu_presets)
                    status_msg = f"Selected GPU Goal Preset: {get_gpu_goal_display_name(gpu_presets[gpu_preset_idx])}"
                elif ch == "2":
                    gpu_profile_idx = (gpu_profile_idx + 1) % len(gpu_profiles)
                    status_msg = f"Selected GPU Tune Profile: {gpu_profiles[gpu_profile_idx]}"
                elif ch == "3":
                    gpu_stress_op_idx = (gpu_stress_op_idx + 1) % len(gpu_stress_ops)
                    status_msg = f"Selected Standalone GPU Stress Op: {gpu_stress_ops[gpu_stress_op_idx]}"
                elif ch == "s":
                    _launch_gpu_finder()
                elif ch == "p":
                    if _is_gpu_finder_running():
                        request_gpu_stop(data_root)
                        status_msg = "Requested GPU Finder stop — resetting GPU safely to stock (0/0)..."
                    elif gpu_stress_inflight:
                        status_msg = "Standalone GPU stress finishes automatically in a few seconds."
                    else:
                        status_msg = "No active GPU Finder run to stop."
                elif ch == "t":
                    _launch_gpu_stress_bg(gpu_stress_ops[gpu_stress_op_idx])
                elif ch == "0":
                    if gpu_stress_inflight:
                        status_msg = "Wait for standalone GPU stress to finish before resetting clocks."
                    else:
                        if _is_gpu_finder_running():
                            request_gpu_stop(data_root)
                            _dl = time.monotonic() + 2.0
                            while time.monotonic() < _dl and _is_gpu_finder_running():
                                time.sleep(0.1)
                        hw_g, _k = resolve_live_gpu_backend()
                        try:
                            ok_r, err_r = hw_g.reset_to_stock()
                        finally:
                            if hasattr(hw_g, "shutdown"):
                                hw_g.shutdown()
                        clear_gpu_precommit_guard(data_root, "Manual GPU reset from TUI GPU view.")
                        status_msg = "GPU reset to stock (0 / 0, unlocked clocks)." if ok_r else f"GPU stock reset: {err_r}"
                        _trigger_gpu_probe_bg(probe_stress=False)
                elif ch == "r":
                    _trigger_gpu_probe_bg(probe_stress=True)
                    status_msg = "Re-probing GPU driver, NVML v1, & CUDA/Vulkan stress engines..."
                elif ch == "e":
                    with gpu_lock:
                        pg_exp = (gpu_status_cache or {}).get("primaryGpu") if isinstance(gpu_status_cache, dict) else None
                    exp_g = export_uvgpu_profile(data_root, gpu_info=pg_exp, core_clock_offset_mhz=150, max_locked_clock_mhz=2800, mem_clock_offset_mhz=500)
                    status_msg = f"Saved manual GPU profile: {exp_g.get('filename')} (auto-imports in Windows Undervolty)."
                elif ch == "o":
                    confirm_reboot_until = time.monotonic() + 8.0
                    status_msg = "Press [Y] within 8s to confirm Clean Reboot -> Windows / PC (any other key cancels)."
                elif ch == "x":
                    confirm_bios_until = time.monotonic() + 8.0
                    status_msg = "Press [Y] within 8s to confirm Reboot -> UEFI BIOS (any other key cancels)."
                continue

            if ch == "q":
                qr_mode = not qr_mode
            elif ch == "f":
                show_preflight = not show_preflight
                status_msg = "Pre-Flight BIOS Readiness shown." if show_preflight else "Pre-Flight BIOS Readiness hidden."
            elif ch == "e":
                matching_seeds = scan_matching_usb_profiles(data_root, hw_info=hw_info)
                if not matching_seeds:
                    seed_idx = 0
                    status_msg = "No matching completed USB profiles found for seeding."
                else:
                    seed_idx = (seed_idx + 1) % (len(matching_seeds) + 1)
                    if seed_idx == 0:
                        status_msg = "Seed cleared: next run will do a Fresh Start (Phases 0-7)."
                    else:
                        s_pick = matching_seeds[seed_idx - 1]
                        status_msg = f"Seed selected: {s_pick.get('name')} ({s_pick.get('recommendedSeedMode')})"
            elif ch == "l":
                cur_c = get_telemetry_consent(data_root)
                new_opt = not bool(cur_c.get("optedIn", False))
                set_telemetry_consent(data_root, new_opt, source="USB_Appliance")
                status_msg = (
                    "Anonymous Silicon Lottery global ranking OPTED IN (auto-syncs on Wi-Fi/LAN)."
                    if new_opt
                    else "Anonymous Silicon Lottery global ranking OPTED OUT (offline only)."
                )
                if new_opt and st and st.get("status") == "COMPLETED" and not st.get("simulated") and get_primary_lan_ip(force_refresh=True):
                    sr = submit_anonymous_telemetry(st, data_root, persist_exports=True)
                    if sr.get("ok") and isinstance(sr.get("siliconLottery"), dict):
                        sl_ok = sr["siliconLottery"]
                        status_msg = f"Live Global Rank synced: {sl_ok.get('tier')} (Top {sl_ok.get('topPercent')}%, n={sl_ok.get('sampleSize', 0)} chips)!"
            elif ch == "g":
                view_mode = "gpu"
                qr_mode = False
                if gpu_status_cache is None:
                    _trigger_gpu_probe_bg(probe_stress=True)
                status_msg = "Live GPU Tuning view active (press [C] to return to CPU view)."
            elif ch == "d":
                show_details = not show_details
                status_msg = "Showing full engineering matrix." if show_details else "Showing completed final BIOS summary."
            elif ch == "m":
                profile_idx = (profile_idx + 1) % len(profile_choices)
                status_msg = f"Selected tuning profile: {profile_choices[profile_idx]}"
            elif ch == "s":
                has_unfinished = bool(st and st.get("status") in ("PAUSED", "RUNNING") and not _is_running())
                if has_unfinished and time.monotonic() >= confirm_fresh_until:
                    confirm_fresh_until = time.monotonic() + 8.0
                    pct_f = float(((st or {}).get("progress") or {}).get("percentComplete", 0.0))
                    status_msg = (
                        f"Unfinished {pct_f:.0f}% run exists! Press [P] to RESUME, or press [S] again within 8s to wipe & Start Fresh."
                    )
                else:
                    confirm_fresh_until = 0.0
                    launch_args = ["--profile", profile_choices[profile_idx], "--fresh"]
                    if 1 <= seed_idx <= len(matching_seeds):
                        s_pick = matching_seeds[seed_idx - 1]
                        launch_args += ["--seed-profile-id", str(s_pick["id"]), "--seed-mode", str(s_pick.get("recommendedSeedMode") or "auto")]
                    _launch(launch_args)
            elif ch == "r":
                _launch(["--ram-gate-only"])
            elif ch == "b":
                if _is_running():
                    status_msg = "Busy: wait for active run/benchmark to finish (or press [P] to pause)."
                else:
                    ok_ab, why_no = can_run_ab_benchmark(st)
                    if not ok_ab:
                        status_msg = f"Cannot run A/B Bench yet: {why_no}"
                    else:
                        prof_ab = (st or {}).get("profileName")
                        if prof_ab not in ("Express", "Standard", "Overnight", "FullWeek", "SelfTest"):
                            prof_ab = profile_choices[profile_idx]
                        if _launch(
                            ["--profile", str(prof_ab), "--benchmark-ab-only"],
                            launch_msg="Running Stock (CO=0) vs. Tuned A/B Benchmark...",
                        ):
                            was_bench_ab_active = True
            elif ch == "p":
                if _is_running() or (ar and ar.get("active")):
                    write_control_command(data_root, "pause")
                    status_msg = (
                        "Cancelling auto-resume (holding safe CO=0)..."
                        if (ar and ar.get("active"))
                        else "Pause requested (SMU resetting safely to CO=0)..."
                    )
                else:
                    _launch(["--profile", (st or {}).get("profileName", profile_choices[profile_idx])])
            elif ch == "0":
                if backend:
                    backend.reset_co()
                    try:
                        backend.reset_cs()
                    except Exception:
                        pass
                status_msg = "Emergency SMU Reset: All cores set to CO = 0."
            elif ch == "u":
                if st and st.get("status") == "COMPLETED":
                    res = upload_cloud_transfer_code(st)
                    if res.get("ok") and res.get("shareCode"):
                        ex = export_all_usb_artifacts(data_root, st, share_code=res["shareCode"])
                        st["exports"] = ex
                        st["exports"]["cloudShareCode"] = res["shareCode"]
                        save_state_dual_fsync(os.path.join(data_root, "state", "state.json"), json.dumps(st, indent=2).encode("utf-8"))
                        status_msg = f"Cloud Transfer Code generated: {res['shareCode']}"
                    else:
                        status_msg = f"Cloud upload failed: {res.get('error')}"
                else:
                    status_msg = "Complete a run before generating a Cloud Transfer Code."
            elif ch == "w":
                if old_tty is not None:
                    termios.tcsetattr(fd, termios.TCSADRAIN, old_tty)
                sys.stdout.write(ANSI_CLEAR + "=== Undervolty USB Wi-Fi Setup ===\nScanning networks...\n")
                sys.stdout.flush()
                ssids = scan_wifi_ssids()
                for idx, s in enumerate(ssids[:12], 1):
                    print(f"  {idx}. {s}")
                choice = input("Enter SSID or list number (blank to cancel): ").strip()
                ssid = ""
                if choice.isdigit() and 1 <= int(choice) <= len(ssids[:12]):
                    ssid = ssids[int(choice) - 1]
                else:
                    ssid = choice
                if ssid:
                    psk = getpass.getpass("Enter WPA2/WPA3 Password (hidden): ").strip()
                    res = connect_wifi(ssid, psk, save_conf_path=os.path.join(data_root, "wifi.conf"))
                    status_msg = f"Wi-Fi connected: {res.get('ip')}" if res.get("ok") else f"Wi-Fi failed: {res.get('error')}"
                    if res.get("ok") and st and st.get("status") == "COMPLETED" and not st.get("simulated"):
                        if get_telemetry_consent(data_root).get("optedIn"):
                            lot_cur = st.get("siliconLottery") if isinstance(st.get("siliconLottery"), dict) else {}
                            if str(lot_cur.get("source") or "") != "live-d1-cohort":
                                sr = submit_anonymous_telemetry(st, data_root, persist_exports=True)
                                if sr.get("ok") and isinstance(sr.get("siliconLottery"), dict):
                                    sl_ok = sr["siliconLottery"]
                                    status_msg += f" | Global Rank: {sl_ok.get('tier')} (Top {sl_ok.get('topPercent')}%)"
                if old_tty is not None:
                    tty.setcbreak(fd)
            elif ch == "o":
                confirm_reboot_until = time.monotonic() + 8.0
                status_msg = "Press [Y] within 8s to confirm Clean Reboot -> Windows / PC (any other key cancels)."
            elif ch == "x":
                confirm_bios_until = time.monotonic() + 8.0
                status_msg = "Press [Y] within 8s to confirm Reboot -> UEFI BIOS (any other key cancels)."
    except KeyboardInterrupt:
        pass
    finally:
        if old_tty is not None:
            termios.tcsetattr(fd, termios.TCSADRAIN, old_tty)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Undervolty USB Live Monitor TUI")
    parser.add_argument("--data-root", default="/mnt/usb/undervolty")
    parser.add_argument("--port", type=int, default=8484)
    parser.add_argument("--hwctl", default="/usr/local/bin/uv-hwctl")
    parser.add_argument("--orchestrator", default="/opt/undervolty/app/undervolty_orchestrator.py")
    parser.add_argument("--once", action="store_true")
    args = parser.parse_args()
    return run_tui(args.data_root, args.port, args.hwctl, args.orchestrator, once=args.once)


if __name__ == "__main__":
    sys.exit(main())

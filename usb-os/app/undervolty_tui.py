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
import time
import tty
from typing import Any, Dict, List, Optional

from undervolty_gpu import (
    DEFAULT_GPUSTRESS_BIN,
    export_uvgpu_profile,
    probe_usb_gpu_status,
)
from undervolty_gpu_orchestrator import (
    clear_gpu_precommit_guard,
    clear_gpu_stop,
    is_gpu_orchestrator_running,
    load_gpu_state,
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
    if isinstance(gpu_st, dict) and gpu_alive:
        gp_pct = float(gpu_st.get("percentComplete") or 0.0)
        gp_pre = str(gpu_st.get("goalPreset") or "SweetSpot")
        gp_lbl = str(gpu_st.get("stageLabel") or gpu_st.get("currentPhase") or "Running 5-phase GPU Undervolt Finder...")
        lines.extend([
            f" {ANSI_BOLD}{ANSI_CYAN}⚡ GPU UNDERVOLT FINDER ({gp_pre}, {gp_pct:.0f}%): {gp_lbl}  [Press [G] for GPU menu]{ANSI_RESET}",
            "",
        ])
    elif isinstance(gpu_st, dict) and gpu_st.get("status") == "ABORTED" and gpu_st.get("abortReason"):
        gp_ab = str(gpu_st.get("abortReason") or "")
        lines.extend([
            f" {ANSI_BOLD}{ANSI_RED}⚠ GPU FINDER ABORTED: {gp_ab[:110]}  [Press [G] for GPU menu]{ANSI_RESET}",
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
        f" {ANSI_BOLD}[W]{ANSI_RESET} Wi-Fi   {ANSI_BOLD}[L]{ANSI_RESET} Leaderboard   {ANSI_BOLD}[G]{ANSI_RESET} GPU Lab   {ANSI_BOLD}[Q]{ANSI_RESET} QR   {ANSI_BOLD}[U]{ANSI_RESET} Cloud   {ANSI_BOLD}[0]{ANSI_RESET} CO=0   {ANSI_BOLD}[O]{ANSI_RESET} Reboot   {ANSI_BOLD}[X]{ANSI_RESET} BIOS",
    ])
    return "\n".join(lines)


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
    qr_mode = False
    show_details = False
    show_preflight = True
    seed_idx = 0
    matching_seeds: List[Dict[str, Any]] = scan_matching_usb_profiles(data_root, hw_info=hw_info)
    was_bench_ab_active = False
    profile_choices = ["Express", "Standard", "Overnight", "FullWeek"]
    profile_idx = 1  # Standard
    confirm_bios_until = 0.0
    confirm_reboot_until = 0.0
    confirm_fresh_until = 0.0
    status_msg = "USB persistence ready at " + data_root

    def _is_running() -> bool:
        return (runner_proc is not None and runner_proc.poll() is None) or is_orchestrator_running(data_root)

    def _launch(extra_args: List[str], launch_msg: str = "") -> bool:
        nonlocal runner_proc, status_msg
        if _is_running():
            status_msg = "Busy: wait for active run/benchmark to finish (or press [P] to pause)."
            return False
        if is_gpu_orchestrator_running(data_root):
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
                st = load_state_resilient(data_root, repair=False)
                ar = read_auto_resume_status(data_root)
                bab = read_bench_ab_status(data_root)
                bab_active = bool(bab and bab.get("active"))
                if bab_active:
                    was_bench_ab_active = True
                elif was_bench_ab_active and not running_now:
                    was_bench_ab_active = False
                    status_msg = str((bab or {}).get("message") or "A/B Benchmark complete — Stock (CO=0) vs. Tuned updated!")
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

                wait_sec = 0.5 if (ar and ar.get("active")) else (1.0 if bab_active else 2.0)
                rlist, _, _ = select.select([sys.stdin], [], [], wait_sec)
                if not rlist:
                    continue
            ch = sys.stdin.read(1).lower()
            if ch == "y" and time.monotonic() < confirm_bios_until:
                if is_gpu_orchestrator_running(data_root):
                    request_gpu_stop(data_root)
                    _dl = time.monotonic() + 1.5
                    while time.monotonic() < _dl and is_gpu_orchestrator_running(data_root):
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
                if is_gpu_orchestrator_running(data_root):
                    request_gpu_stop(data_root)
                    _dl = time.monotonic() + 1.5
                    while time.monotonic() < _dl and is_gpu_orchestrator_running(data_root):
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
                if old_tty is not None:
                    termios.tcsetattr(fd, termios.TCSADRAIN, old_tty)
                gpu_active = is_gpu_orchestrator_running(data_root)
                gs = probe_usb_gpu_status(
                    data_root=data_root,
                    probe_stress=(not gpu_active),
                    skip_nvml=gpu_active,
                )
                pg = gs.get("primaryGpu")
                gst = reconcile_gpu_state(data_root, load_gpu_state(data_root), gpu_active)
                sys.stdout.write(ANSI_CLEAR + "=== Undervolty USB — GPU Undervolt Finder & Stress Lab ===\n\n")
                if pg:
                    print(f"Detected GPU:   {pg.get('gpuName')} ({pg.get('pciDeviceId')})")
                    print(f"Driver/Method:  {pg.get('activeDriver')}  |  {pg.get('method')}  |  Live Tuning: {pg.get('liveTuningAvailable')}")
                    lt = pg.get("liveTelemetry") or {}
                    if lt:
                        print(f"Telemetry:      Core={lt.get('coreClockMhz','--')} MHz  Mem={lt.get('memClockMhz','--')} MHz  Power={lt.get('powerDrawWatts','--')} W  Temp={lt.get('tempC','--')} C")
                    print(f"GPU Runtime:    {'Mounted in RAM' if gs.get('gpuRuntimeMounted') else 'Not loaded (copy gpu-runtime.sqfs to UVDATA/undervolty/)'}")
                    sc = gs.get("stressCapabilities") or {}
                    print(f"Stress Engines: CUDA={sc.get('cudaAvailable', False)}  Tensor={sc.get('tensorCoresSupported', False)}  Vulkan3D={sc.get('vulkan3dSupported', False)}  RT={sc.get('rtCoresSupported', False)}")
                    print(f"Note:           {pg.get('explanation')}\n")
                else:
                    print("No discrete NVIDIA/AMD PCI GPU detected (manual .uvgpu.json export still available).\n")
                if isinstance(gst, dict) and gst.get("status"):
                    print(f"Last GPU Run:   {gst.get('status')} ({gst.get('goalPreset')}/{gst.get('tuneProfile')}, {gst.get('percentComplete', 0)}%) — {gst.get('stageLabel', '')}\n")
                print("  1. Start Automated 5-Phase GPU Undervolt Finder (SweetSpot / Quiet / MaxFps)")
                print("  2. Run Standalone GPU Stress Test (combined / transient / vram)")
                print("  3. Stop Active GPU Finder / Reset GPU to Stock (0 / 0)")
                print("  4. Save Manual .uvgpu.json Profile (+150 MHz Core / 2800 MHz Cap)")
                choice_g = input("\nSelect option [1-4, or Enter to return]: ").strip()
                gpu_orch_script = os.path.join(os.path.dirname(os.path.abspath(orchestrator_script)), "undervolty_gpu_orchestrator.py")
                if choice_g == "1":
                    if _is_running():
                        status_msg = "Pause active CPU run before starting GPU Undervolt Finder."
                    elif gpu_active:
                        status_msg = "GPU Undervolt Finder is already running."
                    else:
                        p_sel = input("Goal Preset [1=SweetSpot, 2=Quiet, 3=MaxFps] (default 1): ").strip()
                        preset_g = "Quiet" if p_sel == "2" else ("MaxFps" if p_sel == "3" else "SweetSpot")
                        t_sel = input("Tune Profile [1=Quick ~4m, 2=Standard ~12m, 3=Overnight ~45m] (default 2): ").strip()
                        prof_g = "Quick" if t_sel == "1" else ("Overnight" if t_sel == "3" else "Standard")
                        clear_gpu_stop(data_root)
                        subprocess.Popen(
                            [sys.executable, gpu_orch_script, "--data-root", data_root, "--gpustress", DEFAULT_GPUSTRESS_BIN, "--preset", preset_g, "--profile", prof_g],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        )
                        status_msg = f"Started 5-phase GPU Undervolt Finder ({preset_g} / {prof_g})."
                elif choice_g == "2":
                    if _is_running():
                        status_msg = "Pause active CPU run before running standalone GPU stress."
                    elif gpu_active:
                        status_msg = "Stop active GPU Finder before running standalone GPU stress."
                    else:
                        op_sel = input("Stress Op [1=combined 3D+CUDA+RT, 2=transient P8<->P0, 3=vram GDDR7] (default 1): ").strip()
                        op_name = "transient" if op_sel == "2" else ("vram" if op_sel == "3" else "combined")
                        print(f"Running GPU stress ({op_name})...")
                        s_res = run_standalone_gpu_stress(op=op_name, duration_ms=4000, pulses=6, passes=12)
                        if s_res.get("ok"):
                            m = (s_res.get("result") or {}).get("metrics") or {}
                            status_msg = f"GPU stress ({op_name}) PASS: GFLOPS={m.get('computeGflops',0):.0f}, FPS={m.get('renderScoreFps',0):.0f}, GDDR7={m.get('vramBandwidthGbs',0):.1f} GB/s."
                        else:
                            err_s = (s_res.get("result") or {}).get("failureReason") or s_res.get("error") or "failed"
                            status_msg = f"GPU stress ({op_name}) FAILED: {err_s}"
                elif choice_g == "3":
                    if gpu_active:
                        request_gpu_stop(data_root)
                        _dl = time.monotonic() + 2.0
                        while time.monotonic() < _dl and is_gpu_orchestrator_running(data_root):
                            time.sleep(0.1)
                    hw_g, _k = resolve_live_gpu_backend()
                    try:
                        ok_r, err_r = hw_g.reset_to_stock()
                    finally:
                        if hasattr(hw_g, "shutdown"):
                            hw_g.shutdown()
                    clear_gpu_precommit_guard(data_root, "Manual GPU reset from TUI.")
                    status_msg = "GPU stopped & reset to stock (0/0)." if ok_r else f"GPU stock reset: {err_r}"
                elif choice_g == "4":
                    exp_g = export_uvgpu_profile(data_root, gpu_info=pg, core_clock_offset_mhz=150, max_locked_clock_mhz=2800, mem_clock_offset_mhz=500)
                    status_msg = f"Saved GPU Lab profile: {exp_g.get('filename')} (auto-imports in Windows Undervolty)."
                else:
                    status_msg = "Closed GPU Undervolt Finder & Stress Lab."
                if old_tty is not None:
                    tty.setcbreak(fd)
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

#!/usr/bin/env python3
"""Undervolty USB — Crash-Resilient 8-Phase AMD AM5 Layer-0 Tuning Orchestrator.

Runs in RAM-resident Linux while persisting fsync'd pre-commit crash markers,
state.json (schemaVersion 2), Windows-compatible .uvprofile.json, UV1 offline
transfer codes, Phone BIOS Cheat-Sheet QR URLs, and A/B benchmark reports
strictly to the writable USB persistence partition (zero internal NVMe mounts).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import time
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

from undervolty_net import get_primary_lan_ip
from undervolty_platform import (
    HardwareBackend,
    HardwareWatchdog,
    OrchestratorLock,
    SimHardwareBackend,
    attribute_smca_events,
    clear_auto_resume_status,
    clear_bench_ab_status,
    clear_control_commands,
    diff_smca_events,
    extract_ycruncher_subtest_from_workload,
    parse_dmesg_mce_events,
    pin_to_housekeeping_cpu,
    read_bench_ab_status,
    read_control_command,
    read_pstore_crash_logs,
    write_auto_resume_status,
    write_bench_ab_status,
)
from undervolty_transfer import (
    DEFAULT_TELEMETRY_ENDPOINT,
    PROFILE_DEPTH,
    can_run_ab_benchmark,
    clear_precommit_slot,
    compute_ab_summary,
    export_all_usb_artifacts,
    extract_final_co_list,
    format_elapsed_human,
    get_telemetry_consent,
    load_state_resilient,
    normalize_curve_shaper_spec,
    parse_iso_utc_timestamp,
    read_precommit_slot,
    resolve_state_elapsed_seconds,
    save_atomic_fsync,
    save_state_dual_fsync,
    scan_matching_usb_profiles,
    select_peak_boost_candidate_core,
    select_peak_boost_candidate_cores,
    select_top_boost_core,
    submit_anonymous_telemetry,
    summarize_crash_counts,
    utc_now_iso,
    vf_demand_basis_co,
    write_precommit_slot,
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
        "soakBlockSec": 20.0,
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
        "soakBlockSec": 45.0,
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
        "soakBlockSec": 60.0,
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
        "soakBlockSec": 60.0,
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
        "soakBlockSec": 0.3,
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


def format_co_map_fingerprint(co_map: Optional[Dict[Any, Any]], cs_spec: str = "") -> str:
    """Return a canonical sorted CO-map (+ optional Curve Shaper spec) fingerprint for crash markers."""
    if not co_map or not isinstance(co_map, dict):
        return ""
    try:
        items = sorted((int(k), int(v)) for k, v in co_map.items() if v is not None)
    except (TypeError, ValueError):
        return ""
    if not items:
        return ""
    fp = ",".join(f"{k}:{v}" for k, v in items)
    cs_clean = str(cs_spec or "").strip()
    if cs_clean:
        fp += f"|cs={cs_clean}"
    return fp


def format_duration_compact(seconds: float) -> str:
    """Format remaining duration seconds compactly ('< 1m', '24m', '1h 05m', '1.8d')."""
    sec = max(0.0, float(seconds or 0.0))
    if sec < 60.0:
        return "< 1m"
    if sec < 3600.0:
        return f"{int(round(sec / 60.0))}m"
    if sec < 86400.0:
        total_min = int(round(sec / 60.0))
        hrs, mins = divmod(total_min, 60)
        return f"{hrs}h {mins:02d}m"
    days = sec / 86400.0
    s = f"{days:.1f}".rstrip("0").rstrip(".")
    return f"{s}d"


def format_estimate_badge(minutes: float) -> str:
    """Format a pre-run or live ETA estimate string ('~25m', '~1h', '~2.8h', '~1.8d')."""
    m = max(0.0, float(minutes or 0.0))
    if m < 1.0:
        return "< 1m"
    if m < 55.0:
        rounded = max(5, int(round(m / 5.0) * 5)) if m >= 10.0 else max(1, int(round(m)))
        return f"~{rounded}m"
    if m < 105.0:
        if m < 68.0:
            return "~1h"
        if m < 83.0:
            return "~1h 15m"
        return "~1.5h"
    if m < 1440.0:
        hrs_half = round((m / 60.0) * 2.0) / 2.0
        if hrs_half >= 10.0:
            return f"~{int(round(m / 60.0))}h"
        s = f"{hrs_half:.1f}".rstrip("0").rstrip(".")
        return f"~{s}h"
    days = round((m / 1440.0) * 10.0) / 10.0
    s = f"{days:.1f}".rstrip("0").rstrip(".")
    return f"~{s}d"


def estimate_usb_phase_seconds(
    profile_name: str,
    physical_cores: int,
    curve_shaper_supported: bool = True,
) -> Dict[str, float]:
    """Estimate realistic phase-by-phase wall-clock seconds for Undervolty USB on N physical cores."""
    prof = PROFILES.get(profile_name) or PROFILES["Standard"]
    n = max(1, int(physical_cores or 8))
    if profile_name == "SelfTest":
        return {
            "p0": 1.0,
            "p1": 0.2,
            "p2": 1.5,
            "p2_per_core": 1.5 / n,
            "p3": 0.8,
            "p3_per_core": 0.8 / n,
            "p4": 1.5,
            "p4_per_core": 1.5 / n,
            "p5": 0.6,
            "p6": 0.6,
            "p7": 0.5,
            "total": 6.7,
        }

    ram_sec = float(prof["ramGateSec"])
    bench_sec = float(prof["benchSec"])
    bin_stress_sec = float(prof["binStressSec"])
    deep_sec = float(prof["deepWorkloadSec"])
    pulse_sec = float(prof["pulseSec"])
    comb_sec = float(prof["combinedSec"])
    cs_sec = float(prof["csProbeSec"])
    soak_sec = float(prof["soakTotalSec"])

    p0 = (2.0 * ram_sec) + bench_sec + (n * max(0.25, bench_sec * 0.6)) + 12.0
    p1 = 3.0
    p2_per_probe = bin_stress_sec + max(0.3, bin_stress_sec * 0.5) + 1.4
    p2_probes = 10.0
    p2_per_core = p2_probes * p2_per_probe
    p2 = n * p2_per_core
    p3_per_core = 7.5 * (max(0.25, bench_sec * 0.5) + 0.35)
    p3 = n * p3_per_core
    p4_per_core = (3.75 * deep_sec) + pulse_sec + 5.0
    p4 = n * p4_per_core
    p5_sub_sec = max(10.0, min(35.0, comb_sec * 0.25)) if n >= 4 else 0.0
    p5_rot_sec = max(8.0, min(30.0, comb_sec * 0.15)) if n > 1 else 0.0
    p5_extra_stages = (2.0 * p5_sub_sec) + (n * p5_rot_sec)
    p5 = ((2.4 * comb_sec) + p5_extra_stages + 10.0) * 1.2 + ((3.0 * cs_sec) if curve_shaper_supported else 0.0)
    p6 = soak_sec * 1.08
    p7 = bench_sec + (n * max(0.25, bench_sec * 0.5)) + 8.0
    total = p0 + p1 + p2 + p3 + p4 + p5 + p6 + p7
    return {
        "p0": p0,
        "p1": p1,
        "p2": p2,
        "p2_per_core": p2_per_core,
        "p3": p3,
        "p3_per_core": p3_per_core,
        "p4": p4,
        "p4_per_core": p4_per_core,
        "p5": p5,
        "p6": p6,
        "p7": p7,
        "total": total,
    }


def estimate_usb_profile_minutes(
    profile_name: str,
    physical_cores: int,
    curve_shaper_supported: bool = True,
) -> float:
    phases = estimate_usb_phase_seconds(profile_name, physical_cores, curve_shaper_supported=curve_shaper_supported)
    return round(phases["total"] / 60.0, 1)


def get_all_usb_profile_estimates(
    physical_cores: int,
    curve_shaper_supported: bool = True,
) -> Dict[str, Dict[str, Any]]:
    out: Dict[str, Dict[str, Any]] = {}
    for pname in ("Express", "Standard", "Overnight", "FullWeek"):
        mins = estimate_usb_profile_minutes(pname, physical_cores, curve_shaper_supported=curve_shaper_supported)
        out[pname] = {
            "minutes": mins,
            "label": format_estimate_badge(mins),
        }
    return out

AM5_STOCK_FUSED_FMAX_MHZ: Dict[str, int] = {
    "9950X3D": 5750,
    "9950X": 5750,
    "9900X": 5650,
    "9900X3D": 5550,
    "9800X3D": 5250,
    "9700X": 5550,
    "9600X": 5450,
    "9600": 5250,
    "9500F": 5050,
    "7950X": 5750,
    "7900X": 5650,
    "7900": 5500,
    "7700X": 5550,
    "7700": 5350,
    "7600X": 5450,
    "7600": 5150,
    "7500F": 5050,
    "8700G": 5150,
    "8700F": 5050,
    "8600G": 5050,
    "8500G": 5050,
    "8300G": 4950,
    "8400F": 4750,
}


def get_am5_stock_fused_ceiling_mhz(cpu_name: str) -> int:
    """Return stock fused FMax ceiling (MHz) for known AM5 Ryzen SKUs, or 0 if unknown."""
    if not cpu_name:
        return 0
    m = re.search(r"\b([5789]\d{3}(?:X3D|X|F|G|GT)?)\b", cpu_name, re.I)
    if not m:
        return 0
    return AM5_STOCK_FUSED_FMAX_MHZ.get(m.group(1).upper(), 0)


def resolve_recommended_safety_buffer(
    base_buffer: int,
    profile_name: str,
    cpu_name: str = "",
    ccds: int = 1,
    physical_cores: int = 0,
    fmax_mhz: int = 0,
    is_x3d: bool = False,
    arch_gen: str = "",
) -> Dict[str, Any]:
    """Compute recommended CO safety buffer (+1 CO for Dual-CCD non-7000X3D with +200 MHz PBO)."""
    is_zen5 = (arch_gen.lower() == "zen5") or bool(re.search(r"\b9\d{3}", cpu_name or "", re.I))
    is_7000_x3d = (is_x3d or bool(re.search(r"X3D", cpu_name or "", re.I))) and (
        (not is_zen5) or bool(re.search(r"\b7\d{3}X3D", cpu_name or "", re.I))
    )
    supports_boost_override = not is_7000_x3d
    is_dual_ccd = (
        int(ccds) >= 2
        or int(physical_cores) > 8
        or bool(re.search(r"\b(7900|7950|9900|9950)", cpu_name or "", re.I))
    )
    stock_ceiling = get_am5_stock_fused_ceiling_mhz(cpu_name)
    boost_delta = (
        int(fmax_mhz) - stock_ceiling
        if (supports_boost_override and stock_ceiling > 0 and int(fmax_mhz) > 0)
        else 0
    )
    is_pbo200 = bool(supports_boost_override and stock_ceiling > 0 and boost_delta >= 150)

    bonus = 1 if (profile_name != "SelfTest" and is_dual_ccd and is_pbo200) else 0
    effective_buf = max(0, int(base_buffer)) + bonus
    if bonus > 0:
        reason = (
            f"Dual-CCD +{boost_delta} MHz PBO boost ({int(fmax_mhz)} MHz vs stock {stock_ceiling} MHz) "
            f"-> +{bonus} extra CO safety margin ({int(base_buffer)} -> {effective_buf})"
        )
    else:
        reason = f"Standard {profile_name} profile safety margin (+{effective_buf})"

    return {
        "bufferCo": effective_buf,
        "baseBufferCo": int(base_buffer),
        "bonusCo": bonus,
        "isDualCcd": is_dual_ccd,
        "isPbo200Boost": is_pbo200,
        "boostDeltaMhz": boost_delta,
        "stockFmaxCeilingMhz": stock_ceiling,
        "fmaxMhz": int(fmax_mhz),
        "reason": reason,
    }


def get_ccd_preferred_cores(
    cores: Dict[str, Dict[str, Any]],
    top_per_ccd: int = 2,
) -> Dict[int, Dict[str, Any]]:
    """Identify the top-N CPPC preferred cores per CCD (sorted by cppcPerfRank desc, core idx asc)."""
    by_ccd: Dict[int, List[Tuple[int, int]]] = {}
    for cid, c in cores.items():
        idx = int(c.get("logicalCore", cid))
        ccd = int(c.get("ccd", 0))
        rank = int(c.get("cppcPerfRank", 0))
        by_ccd.setdefault(ccd, []).append((idx, rank))

    result: Dict[int, Dict[str, Any]] = {}
    for ccd, entries in by_ccd.items():
        ranks = [r for _idx, r in entries]
        max_rank = max(ranks) if ranks else 0
        min_rank = min(ranks) if ranks else 0
        has_cppc = max_rank > 0 and max_rank > min_rank

        if len(entries) <= 1:
            quota = 0
        elif len(entries) == 2:
            quota = min(1, max(0, top_per_ccd))
        else:
            quota = min(len(entries), max(0, top_per_ccd))

        ordered = sorted(entries, key=lambda x: (-x[1], x[0]))
        cutoff_rank = ordered[quota - 1][1] if (has_cppc and quota > 0 and len(ordered) >= quota) else (1 << 30)

        cur_rank_num = 0
        prev_rank_val: Optional[int] = None
        for pos, (idx, rank) in enumerate(ordered):
            if has_cppc:
                if prev_rank_val is None or rank != prev_rank_val:
                    cur_rank_num = pos + 1
                    prev_rank_val = rank
                rank_in_ccd = cur_rank_num
            else:
                rank_in_ccd = 0
            is_pref = bool(has_cppc and quota > 0 and rank >= cutoff_rank and rank > min_rank)
            result[idx] = {
                "logicalCore": idx,
                "ccd": ccd,
                "cppcPerfRank": rank,
                "cppcRankInCcd": rank_in_ccd,
                "isPreferred": is_pref,
                "hasCppcData": has_cppc,
            }
    return result


def get_phase2_next_negative_probe(
    current_pass: int,
    is_preferred: bool,
    co_min: int,
    profile_name: str = "Standard",
    bin_step: int = 2,
) -> Optional[int]:
    """Return the next negative CO probe using CPPC-aware decelerating steps for real profiles.

    Real profiles (Express, Standard, Overnight, FullWeek):
      - Top-2 preferred cores per CCD: -3 down to -12 (-3, -6, -9, -12), then -2 beyond (-14, -16, ...).
      - Non-preferred cores: -5 down to -15 (-5, -10, -15), -3 down to -27 (-18..-27), then -2 (-29, -31, ...).
    SelfTest:
      - Fast cadence (-10 preferred / -15 non-preferred, then step by max(bin_step * 2, 10)).
    """
    if current_pass <= co_min:
        return None
    if profile_name == "SelfTest":
        if current_pass >= 0:
            nxt = -10 if is_preferred else -15
        else:
            nxt = current_pass - max(int(bin_step) * 2, 10)
        nxt = max(co_min, nxt)
        return nxt if nxt < current_pass else None

    if is_preferred:
        delta = 3 if current_pass > -12 else 2
    else:
        if current_pass > -15:
            delta = 5
        elif current_pass > -27:
            delta = 3
        else:
            delta = 2
    nxt = max(co_min, current_pass - delta)
    return nxt if nxt < current_pass else None


def compute_curve_shaper_caps(
    cores: Dict[str, Dict[str, Any]],
    co_map: Dict[int, int],
    safety_buffer: int,
    ccds: int,
    is_pbo200_dual_ccd: bool = False,
    preferred_cores: Optional[Set[int]] = None,
    crash_history: Optional[Sequence[Dict[str, Any]]] = None,
    is_pbo_boost_active: Optional[bool] = None,
    cs_backoff: int = 3,
    cs_step: int = 3,
    cfg_max_neg_med: int = -12,
    cfg_max_neg_high: int = -15,
    cfg_max_neg_max: int = -12,
) -> Dict[str, Any]:
    """Compute Phase 5b Curve Shaper ceilings enforcing dual per-core failure invariants,
    crashHistory folding (attributed + unattributed Phase 5 + >=0 offsets), +200 MHz PBO
    Max-freq boost caps, and 0-yield step-quantized normalization (matching main v3.3.0)."""
    if not co_map:
        return {
            "headroomCapMed": 0,
            "headroomCapHigh": 0,
            "headroomCapMax": 0,
            "headroomCapHighMax": 0,
            "rawHeadroomCapHighMax": 0,
            "perCoreProbeCap": 0,
            "perCoreFinalCap": 0,
            "phase5UnattributedCap": 0,
            "limitingCore": None,
            "maxBoostCeilingCapped": False,
        }

    safe_buf = max(0, int(safety_buffer))
    cs_bk = max(0, int(cs_backoff))
    cs_st = max(1, int(cs_step))
    abs_floor_high_max = -36 if int(ccds) >= 2 else -38
    abs_floor_med = -40 if int(ccds) >= 2 else -42
    min_co = min(co_map.values())
    any_non_neg = any(v >= 0 for v in co_map.values())
    any_non_neg_failed = False

    max_neg_failed_by_core: Dict[int, int] = {}
    for idx in sorted(co_map.keys()):
        c = cores.get(str(idx)) or {}
        max_neg: Optional[int] = None
        for f_item in c.get("failedOffsets", []) or []:
            if f_item is None:
                continue
            fv = int(f_item)
            if fv >= 0:
                any_non_neg_failed = True
            elif max_neg is None or fv > max_neg:
                max_neg = fv
        if max_neg is not None:
            max_neg_failed_by_core[idx] = max_neg

    # Fold non-CurveShaper crashHistory entries into per-core maxNegativeFailed AND unattributed Phase 5 ceiling
    p5_unattr_neg_fails: List[int] = []
    p5_subset_caps: List[int] = []
    p5_unattr_non_neg_failed = False
    for ce in (crash_history or []):
        if not isinstance(ce, dict):
            continue
        ce_reason = str(ce.get("reason") or "")
        ce_workload = str(ce.get("workload") or "")
        if ce_reason.lower().startswith("curveshaper") or ce_workload.startswith("curve_shaper"):
            continue
        ce_phase = str(ce.get("phase") or "")
        ce_core_raw = ce.get("core")
        ce_off_raw = ce.get("offset")
        if ce_off_raw is None:
            continue
        ce_off = int(ce_off_raw)
        has_known_core = (ce_core_raw is not None) and (int(ce_core_raw) in co_map)
        if has_known_core:
            ce_core = int(ce_core_raw)
            if ce_off >= 0:
                any_non_neg_failed = True
            elif ce_core not in max_neg_failed_by_core or ce_off > max_neg_failed_by_core[ce_core]:
                max_neg_failed_by_core[ce_core] = ce_off
        elif ce_phase == "Phase5_CombinedValidation":
            # Skip pre-bisect / intermediate bisect entries already resolved to a single culprit core
            # (that core's failure offset is strictly folded via max_neg_failed_by_core[culprit]).
            resolved_c = ce.get("resolvedByBisectCore")
            if resolved_c is not None and int(resolved_c) in co_map:
                continue
            if ce_off >= 0:
                any_non_neg_failed = True
                p5_unattr_non_neg_failed = True
            else:
                raw_sub = ce.get("subsetCores")
                valid_sub = (
                    [int(k) for k in raw_sub if int(k) in co_map]
                    if isinstance(raw_sub, list)
                    else []
                )
                if valid_sub and len(valid_sub) < len(co_map):
                    sub_min = min(co_map[k] for k in valid_sub)
                    sub_probe_cap = (ce_off + 1) - sub_min
                    sub_final_cap = (ce_off + safe_buf + 1 - cs_bk) - sub_min
                    p5_subset_caps.append(min(0, max(sub_probe_cap, sub_final_cap)))
                else:
                    p5_unattr_neg_fails.append(ce_off)

    # Dual per-core ceiling invariant across ALL cores with negative failure history maxNegativeFailed[i]:
    #   1. Live probe safety: final_co[i] + cand >= max_failed[i] + 1  => probe_cap = (max_failed + 1) - final_co
    #   2. Locked post-backoff safety: final_co[i] + (cand + cs_bk) >= max_failed[i] + safe_buf + 1
    #        => final_cap = (max_failed + safe_buf + 1 - cs_bk) - final_co
    #   core_allowed = min(0, max(probe_cap, final_cap))
    cfg_deepest_hm = min(int(cfg_max_neg_high), int(cfg_max_neg_max))
    per_core_cap = cfg_deepest_hm
    per_core_probe_cap = cfg_deepest_hm
    per_core_final_cap = cfg_deepest_hm
    limiting_core: Optional[int] = None

    for idx in sorted(co_map.keys()):
        if idx not in max_neg_failed_by_core:
            continue
        mf = max_neg_failed_by_core[idx]
        fco = int(co_map[idx])
        probe_cap = (mf + 1) - fco
        final_cap = (mf + safe_buf + 1 - cs_bk) - fco
        core_allowed = min(0, max(probe_cap, final_cap))
        if limiting_core is None or core_allowed > per_core_cap:
            per_core_cap = core_allowed
            per_core_probe_cap = min(0, probe_cap)
            per_core_final_cap = min(0, final_cap)
            limiting_core = idx

    # Combine per-core invariant with unattributed Phase 5 ceiling and absolute effective CO floor
    abs_headroom_high_max = min(0, abs_floor_high_max - min_co)
    p5_cap_candidates: List[int] = list(p5_subset_caps)
    if p5_unattr_neg_fails:
        p5_max_fail = max(p5_unattr_neg_fails)
        p5_probe_cap = (p5_max_fail + 1) - min_co
        p5_final_cap = (p5_max_fail + safe_buf + 1 - cs_bk) - min_co
        p5_cap_candidates.append(min(0, max(p5_probe_cap, p5_final_cap)))
    p5_unattr_cap = max(p5_cap_candidates) if p5_cap_candidates else cfg_deepest_hm

    if any_non_neg or any_non_neg_failed:
        raw_high_max_cap = 0
    else:
        base_cap = per_core_cap if limiting_core is not None else cfg_deepest_hm
        raw_high_max_cap = min(0, max(abs_headroom_high_max, base_cap, p5_unattr_cap))

    raw_high = min(0, max(int(cfg_max_neg_high), raw_high_max_cap))
    raw_max = min(0, max(int(cfg_max_neg_max), raw_high_max_cap))

    # Protect +200 MHz PBO Max-Freq boost walls (Dual-CCD: -3, Single-CCD: -6; 0 if dual-CCD preferred hit ceiling)
    pbo_boost = bool(is_pbo_boost_active) if is_pbo_boost_active is not None else bool(is_pbo200_dual_ccd)
    max_boost_capped = False
    if pbo_boost:
        boost_max_cap = -3 if int(ccds) >= 2 else -6
        if raw_max < boost_max_cap:
            raw_max = boost_max_cap
            max_boost_capped = True

    pref_set = preferred_cores if preferred_cores is not None else set()
    if is_pbo200_dual_ccd and pref_set:
        pref_hit_ceiling = any(
            bool((cores.get(str(i)) or {}).get("failedOffsets"))
            or int((cores.get(str(i)) or {}).get("hardCrashes", 0)) > 0
            or int((cores.get(str(i)) or {}).get("softErrors", 0)) > 0
            for i in pref_set
        )
        if pref_hit_ceiling and raw_max < 0:
            raw_max = 0
            max_boost_capped = True

    # 0-yield step-quantized normalization: if deepest step-aligned probe yields >= 0 after +cs_bk, clamp to 0
    def _normalize_zero_yield(cap_val: int) -> int:
        if cap_val >= 0:
            return 0
        deepest_step = -((abs(cap_val) // cs_st) * cs_st)
        if deepest_step >= 0 or (deepest_step + cs_bk) >= 0:
            return 0
        return cap_val

    headroom_cap_high_max = _normalize_zero_yield(raw_high_max_cap)
    headroom_cap_high = _normalize_zero_yield(raw_high)
    headroom_cap_max = _normalize_zero_yield(raw_max)

    # Fold unattributed all-core Phase 5 failures (core is None) into Med headroom while keeping
    # attributed single-core rotation/isolated crashes governed by abs_floor_med + Band 0 cliff_drop!
    p5_unattr_med_cap = max(p5_cap_candidates) if p5_cap_candidates else int(cfg_max_neg_med)
    if any_non_neg or p5_unattr_non_neg_failed:
        raw_med = 0
        headroom_cap_med = 0
    else:
        raw_med = min(0, max(int(cfg_max_neg_med), abs_floor_med - min_co, p5_unattr_med_cap))
        headroom_cap_med = _normalize_zero_yield(raw_med)

    return {
        "headroomCapMed": headroom_cap_med,
        "rawHeadroomCapMed": raw_med,
        "headroomCapHigh": headroom_cap_high,
        "headroomCapMax": headroom_cap_max,
        "headroomCapHighMax": headroom_cap_high_max,
        "rawHeadroomCapHighMax": raw_high_max_cap,
        "perCoreProbeCap": per_core_probe_cap,
        "perCoreFinalCap": per_core_final_cap,
        "phase5UnattributedCap": p5_unattr_cap,
        "phase5UnattributedMedCap": p5_unattr_med_cap,
        "limitingCore": limiting_core,
        "maxBoostCeilingCapped": max_boost_capped,
    }


compute_curve_shaper_ceiling = compute_curve_shaper_caps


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
        stretch_min_ppm: int = 996500,  # 0.35% tolerance (immune to AM5 Spread-Spectrum & 5 MHz FID quantization)
        seed_profile_id: str = "",
        seed_mode: str = "",
        telemetry_endpoint_url: str = "",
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
        self.seed_profile_id = str(seed_profile_id or "").strip()
        self.seed_mode = str(seed_mode or "").strip().lower()
        self.telemetry_endpoint_url = str(telemetry_endpoint_url or "").strip()
        self.watchdog = HardwareWatchdog() if use_watchdog else None
        if hasattr(self.backend, "watchdog"):
            self.backend.watchdog = self.watchdog
        self.run_lock = OrchestratorLock(self.data_root)
        self.state: Dict[str, Any] = {}
        self._session_start_mono: Optional[float] = None
        self._base_elapsed_sec: float = 0.0

    def _current_elapsed_sec(self) -> float:
        if self._session_start_mono is None:
            return round(max(0.0, float(self.state.get("elapsedSeconds") or 0.0)), 1)
        return round(max(0.0, self._base_elapsed_sec + max(0.0, time.monotonic() - self._session_start_mono)), 1)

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
        if self._session_start_mono is not None:
            self.state["elapsedSeconds"] = self._current_elapsed_sec()
        sync_fs = not isinstance(self.backend, SimHardwareBackend)
        save_state_dual_fsync(
            self.state_file,
            json.dumps(self.state, indent=2).encode("utf-8"),
            sync_fs=sync_fs,
        )

    def load_state(self) -> Optional[Dict[str, Any]]:
        return load_state_resilient(self.data_root, repair=True)

    def write_precommit(self, phase: str, core: Optional[int], offset: Optional[int],
                        workload: str, extra: Optional[Dict[str, Any]] = None) -> None:
        """Persist fixed-sector in-place crash marker to USB with fsync + syncfs BEFORE applying
        risky SMU CO offsets. Never rewrites state.json right before a crash-prone probe."""
        marker = {
            "active": True,
            "writtenUtc": utc_now_iso(),
            "phase": phase,
            "core": core,
            "offset": offset,
            "workload": workload,
            "extra": extra or {},
        }
        is_sim = isinstance(self.backend, SimHardwareBackend)
        write_precommit_slot(
            self.precommit_file,
            marker,
            sync_fs=not is_sim,
            settle_sec=(0.05 if not is_sim else 0.0),
        )
        self.state["activeTest"] = marker

    def clear_precommit(self, unlink: bool = False) -> None:
        clear_precommit_slot(self.precommit_file, unlink=unlink)
        if self.state:
            self.state["activeTest"] = None

    def check_control_commands(self) -> None:
        if self.watchdog:
            self.watchdog.ping()
        cmd = read_control_command(self.data_root)
        if not cmd:
            return
        action = str(cmd.get("action", "")).lower()
        if action in ("pause", "stop"):
            clear_control_commands(self.data_root)
            self.backend.reset_co()
            self.backend.reset_cs()
            self.clear_precommit(unlink=True)
            self.state["status"] = "PAUSED"
            self.state["progress"]["activeStageLabel"] = "Paused by user (SMU held at safe CO=0)"
            self.save_state()
            self.log("Run paused by user control command; SMU reset to CO=0.")
            raise PauseRequested()
        if action == "abort":
            clear_control_commands(self.data_root)
            self.backend.reset_co()
            self.backend.reset_cs()
            self.clear_precommit(unlink=True)
            self.state["status"] = "ABORTED_USER"
            self.state["abortCategory"] = "USER_ABORT"
            self.state["abortReason"] = "Aborted by user."
            prog = self.state.setdefault("progress", {})
            prog["estimatedRemainingMin"] = 0.0
            prog["etaText"] = "Aborted"
            prog["activeStageLabel"] = "Aborted by user (SMU held at safe CO=0)"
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
        ccds = int(topo.get("ccds") or (2 if phys_cores > 8 else 1))
        cpu_name = str(cpu.get("name", "AMD Ryzen AM5"))
        arch_gen = str(cpu.get("archGeneration", "Zen5"))
        is_x3d = bool(cpu.get("isX3d", False))
        default_tjmax = 89.0 if (is_x3d and arch_gen != "Zen5") else 95.0
        rec_temp = float(cpu.get("recommendedMaxTempC") or default_tjmax)
        eff_temp = min(95.0, rec_temp)
        pbo_fmax = int(pbo.get("fmaxMhz") or 0)
        plat_fmax = int(round(float(plat.get("amdPstateMaxMhz") or 0.0)))
        init_fmax = max(pbo_fmax, plat_fmax)
        true_peak = int(round(init_fmax * (self.bclk_mhz / 100.0))) if init_fmax > 0 else 0

        buf_info = resolve_recommended_safety_buffer(
            base_buffer=int(self.prof["safetyBufferCo"]),
            profile_name=self.profile_name,
            cpu_name=cpu_name,
            ccds=ccds,
            physical_cores=phys_cores,
            fmax_mhz=init_fmax,
            is_x3d=is_x3d,
            arch_gen=arch_gen,
        )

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
                "baselineIpcMilli": None,
                "baselineStretchPpm": None,
                "phase2BestPass": None,
                "phase2CrashCeil": None,
                "lastStretchPpm": 1000000,
                "lastEffectiveMhz": 0.0,
                "lastPeakEffectiveMhz": 0.0,
                "perfCurve": [],
                "failedOffsets": [],
                "phase2Done": False,
                "phase3Done": False,
                "phase4Done": False,
            }

        now = utc_now_iso()
        est_init_min = estimate_usb_profile_minutes(
            self.profile_name,
            phys_cores,
            curve_shaper_supported=bool(cs_hw.get("supported", False)),
        )
        return {
            "schemaVersion": 2,
            "appliance": "Undervolty-USB-Linux",
            "status": "RUNNING",
            "simulated": bool(hw_info.get("simMode", False)),
            "currentPhase": "Phase0_Baseline",
            "profileName": self.profile_name,
            "safetyBufferCo": int(buf_info["bufferCo"]),
            "safetyBufferReason": str(buf_info["reason"]),
            "userSafetyAddCo": 0,
            "bclkMhz": self.bclk_mhz,
            "notes": "",
            "startedUtc": now,
            "attemptStartedUtc": now,
            "elapsedSeconds": 0.0,
            "completedUtc": None,
            "updatedUtc": now,
            "activeTest": None,
            "abortCategory": "",
            "abortReason": "",
            "hardware": {
                "cpuName": cpu_name,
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
                "ccds": ccds,
                "isX3d": is_x3d,
                "archGeneration": arch_gen,
                "bclkMhz": self.bclk_mhz,
                "initialFmaxMhz": init_fmax,
                "truePeakFmaxMhz": true_peak,
                "recommendedMaxTempC": rec_temp,
                "effectiveMaxTempC": eff_temp,
                "coMin": self.co_min,
                "coMax": self.co_max,
                "hasNonZeroInitialCo": bool(pbo.get("hasNonZeroCo", False)),
                "isExpoActive": pbo.get("isExpoActive"),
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
                "medFreqRaw": 0,
                "medFreqFinal": 0,
                "headroomCapHighMax": 0,
                "limitingCore": None,
                "highFreqRaw": 0,
                "highFreqFinal": 0,
                "maxFreqRaw": 0,
                "maxFreqFinal": 0,
            },
            "cores": cores_dict,
            "baseline": None,
            "finalBench": None,
            "phase7AbSummary": None,
            "soak": {"cleanSecondsElapsed": 0.0, "adjustments": 0, "done": False},
            "progress": {
                "phaseIndex": 0,
                "totalPhases": 8,
                "percentComplete": 0.0,
                "estimatedRemainingMin": est_init_min,
                "etaText": format_estimate_badge(est_init_min),
                "elapsedSeconds": 0.0,
                "activeStageLabel": "Initializing Layer-0 AM5 Environment",
            },
            "crashHistory": [],
            "exports": {},
        }

    def _reset_phase6_curve_shaper_first(self, reason: str, error_type: str = "SOFT_ERROR") -> bool:
        """If Zen 5 Curve Shaper is active during Phase 6 soak instability/crash, reset CS to 0 first
        before penalizing verified per-core CO offsets (matching main v3.3.0 soak backoff policy)."""
        cs = self.state.get("curveShaper") or {}
        if not cs.get("tuned"):
            return False
        cur_med = int(cs.get("medFreqFinal", 0))
        cur_high = int(cs.get("highFreqFinal", 0))
        cur_max = int(cs.get("maxFreqFinal", 0))
        if not (cur_med < 0 or cur_high < 0 or cur_max < 0 or cs.get("spec")):
            return False

        old_spec = str(cs.get("spec") or "")
        cs["medFreqFinal"] = 0
        cs["highFreqFinal"] = 0
        cs["maxFreqFinal"] = 0
        cs["spec"] = ""
        cs["tuned"] = False
        cs["skippedReason"] = f"Reset to 0 after Phase 6 soak {error_type} ({reason})"

        self.state.setdefault("crashHistory", []).append({
            "timestampUtc": utc_now_iso(),
            "type": error_type,
            "phase": "Phase6_LongSoak",
            "core": None,
            "offset": None,
            "workload": "curve_shaper_soak_backoff",
            "reason": f"CurveShaper reset to 0 first (was '{old_spec}'): {reason}",
        })
        soak = self.state.setdefault("soak", {"cleanSecondsElapsed": 0.0, "adjustments": 0, "done": False})
        soak["initialized"] = True
        soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
        soak["cleanSecondsElapsed"] = 0.0
        self.backend.reset_cs()
        self.log(f"Phase 6 soak {error_type} ({reason}) while Curve Shaper active ('{old_spec}') -> reset Curve Shaper to 0 first; per-core CO untouched.")
        return True

    def _sync_core_combined_floor(self, core_obj: Dict[str, Any], new_final_co: int, safety_buf: int) -> None:
        """Keep combinedLimit monotonically synced with Phase 6 soak backoffs without overshooting > 0."""
        buf = max(0, int(safety_buf))
        cur_comb = core_obj.get("combinedLimit")
        target_comb = int(new_final_co) - buf
        if cur_comb is None:
            core_obj["combinedLimit"] = min(self.co_max, target_comb)
        else:
            core_obj["combinedLimit"] = min(self.co_max, max(int(cur_comb), target_comb))

    def _abort_run(self, status: str, category: str, reason: str, reset_hw: bool = True) -> None:
        """Persist clean abort status/reason/stage label, export USB reports, and raise AbortRequested."""
        if reset_hw:
            try:
                self.backend.reset_co()
                self.backend.reset_cs()
            except Exception:
                pass
        self.state["status"] = status
        self.state["abortCategory"] = category
        self.state["abortReason"] = reason
        prog = self.state.setdefault("progress", {})
        prog["estimatedRemainingMin"] = 0.0
        prog["etaText"] = "Aborted"
        prog["activeStageLabel"] = f"Aborted ({category}) — SMU reset to safe CO=0"
        self.state["exports"] = export_all_usb_artifacts(self.data_root, self.state)
        self.save_state()
        self.log(f"ABORTED ({category}): {reason}")
        raise AbortRequested()

    def _sync_backend_topology(self) -> None:
        if hasattr(self.backend, "set_topology_cache") and self.state.get("cores"):
            hw = self.state.get("hardware") or {}
            self.backend.set_topology_cache(
                self.state["cores"],
                arch_gen=hw.get("archGeneration"),
                threads_per_core=hw.get("threadsPerCore"),
            )

    def _phase2_ycruncher_workload(self) -> str:
        arch = str((self.state.get("hardware") or {}).get("archGeneration") or "")
        return "ycruncher_komari" if arch.lower() == "zen5" else "ycruncher_kizuna"

    def _os_cpus_for_cores(self, core_ids: Sequence[int]) -> List[int]:
        cores = self.state.get("cores") or {}
        out: List[int] = []
        seen: Set[int] = set()
        for cid in core_ids:
            c = cores.get(str(int(cid)))
            threads = (c.get("osThreads") if isinstance(c, dict) else None) or [int(cid)]
            for t in threads:
                ti = int(t)
                if ti not in seen:
                    seen.add(ti)
                    out.append(ti)
        return sorted(out)

    def _ccd_core_groups(self, core_ids: Optional[Sequence[int]] = None) -> List[List[int]]:
        cores = self.state.get("cores") or {}
        ids = (
            sorted({int(c) for c in core_ids if str(int(c)) in cores})
            if core_ids is not None
            else sorted(int(k) for k in cores.keys())
        )
        by_ccd: Dict[int, List[int]] = {}
        for idx in ids:
            ccd = int((cores.get(str(idx)) or {}).get("ccd", 0))
            by_ccd.setdefault(ccd, []).append(idx)
        return [sorted(by_ccd[ccd]) for ccd in sorted(by_ccd.keys())]

    def _split_bisect_halves(
        self,
        candidates: Sequence[int],
        co_map: Optional[Dict[int, int]] = None,
    ) -> Tuple[List[int], List[int]]:
        """Split candidate cores cleanly by CCD boundary first (CCD0 vs CCD1 on Dual-CCD),
        then into halves (4 -> 2 -> 1), ordering the higher-risk (higher CPPC / deeper CO) half first."""
        cores = self.state.get("cores") or {}
        cands = sorted({int(c) for c in candidates if str(int(c)) in cores})
        if len(cands) <= 1:
            return cands, []

        groups = self._ccd_core_groups(cands)
        if len(groups) >= 2:
            mid_g = len(groups) // 2
            left = [c for g in groups[:mid_g] for c in g]
            right = [c for g in groups[mid_g:] for c in g]
        else:
            mid = len(cands) // 2
            left = cands[:mid]
            right = cands[mid:]

        def _risk_key(grp: List[int]) -> Tuple[int, int, int]:
            max_cppc = max((int((cores.get(str(c)) or {}).get("cppcPerfRank", 0)) for c in grp), default=0)
            min_co = min((int(co_map[c]) for c in grp if co_map and c in co_map), default=0)
            return (-max_cppc, min_co, grp[0] if grp else 0)

        ordered = sorted([left, right], key=_risk_key)
        return ordered[0], ordered[1]

    def _bisect_probe_workload(self, failed_workload: str, failed_subtest: str = "") -> str:
        raw_sub = (failed_subtest or "").strip()
        sub = (
            (extract_ycruncher_subtest_from_workload(f"y:{raw_sub}") if raw_sub else None)
            or extract_ycruncher_subtest_from_workload(failed_workload)
            or ""
        )
        base_wl = (failed_workload or "").split(":", 1)[0].lower()
        arch = str((self.state.get("hardware") or {}).get("archGeneration") or "").lower()
        if "cliff" in base_wl:
            return "bisect_mprime_sse"
        if "mprime" in base_wl:
            return "bisect_mprime_sse" if "sse" in base_wl else "bisect_mprime_blend"
        if "kagari" in base_wl:
            target = "bisect_ycruncher_kagari"
        else:
            target = "bisect_ycruncher_komari" if arch == "zen5" else "bisect_ycruncher_kizuna"
        return f"{target}:{sub}" if sub else target

    def _mark_bisect_resolved_crashes(self, phase: str, culprit_core: int) -> None:
        """Annotate unresolved pre-bisect / intermediate bisect HARD_CRASH entries in this phase
        once binary bisect definitively isolates the single culprit core."""
        hist = self.state.get("crashHistory") or []
        for ev in reversed(hist):
            if not isinstance(ev, dict):
                continue
            if ev.get("phase") != phase:
                break
            if ev.get("type") != "HARD_CRASH":
                continue
            if ev.get("core") is not None:
                # Stop at a previously attributed single-core crash unless it's this same bisect resolution
                if int(ev["core"]) != int(culprit_core):
                    break
                continue
            if ev.get("resolvedByBisectCore") is not None:
                break
            ev["resolvedByBisectCore"] = int(culprit_core)

    def _bisect_probe_duration(self) -> float:
        if self.profile_name == "SelfTest":
            return 0.2
        if self.profile_name == "Express":
            return 12.0
        if self.profile_name == "Standard":
            return 18.0
        if self.profile_name == "Overnight":
            return 18.0
        return 25.0

    def _bisect_failing_core(
        self,
        phase: str,
        candidates: Sequence[int],
        co_map: Dict[int, int],
        failed_workload: str,
        max_t: float,
        cs_spec: str = "",
        narrowed_initial: bool = False,
        failed_subtest: str = "",
    ) -> Dict[str, Any]:
        """Quickly binary-bisect an unattributed multi-core failure across CCD0/CCD1 -> 4 -> 2 -> 1 core
        with all active CO offsets held on the SMU, so ONLY the weak core backs off."""
        cores = self.state.get("cores") or {}
        current = sorted({int(c) for c in candidates if str(int(c)) in cores})
        if not current:
            return {"culpritCore": None, "narrowedCores": [], "reason": "NO_CANDIDATES", "res": None}
        if len(current) == 1:
            return {"culpritCore": current[0], "narrowedCores": current, "reason": "SINGLE_CANDIDATE", "res": None}

        probe_wl = self._bisect_probe_workload(failed_workload, failed_subtest=failed_subtest)
        probe_sec = self._bisect_probe_duration()
        narrowed_ever = bool(narrowed_initial)
        last_reason = "CALC_ERROR"
        last_res: Optional[Dict[str, Any]] = None

        self.backend.set_co_map(co_map)
        if cs_spec:
            self.backend.set_cs(cs_spec)
        else:
            self.backend.reset_cs()

        while len(current) > 1:
            self.check_control_commands()
            first_half, second_half = self._split_bisect_halves(current, co_map=co_map)
            matched_half: Optional[List[int]] = None

            for half in (first_half, second_half):
                if not half:
                    continue
                self.check_control_commands()
                os_cpus = self._os_cpus_for_cores(half)
                core_arg = half[0] if len(half) == 1 else -1
                sub_tag = ",".join(str(x) for x in half)
                fp = format_co_map_fingerprint(co_map, cs_spec=cs_spec) + f"|bisect={sub_tag}"
                pct = 79.0 if phase == "Phase5_CombinedValidation" else 87.0
                ph_short = "Phase 5" if phase == "Phase5_CombinedValidation" else "Phase 6"
                self._set_progress(
                    phase,
                    pct,
                    f"{ph_short}: Bisecting culprit core [{sub_tag}] ({len(half)}C)",
                )
                self.write_precommit(
                    phase,
                    half[0] if len(half) == 1 else None,
                    min(co_map[c] for c in half),
                    "bisect_probe",
                    {
                        "coMap": co_map,
                        "coFingerprint": fp,
                        "csSpec": cs_spec,
                        "bisectSubset": list(half),
                        "bisectWorkload": probe_wl,
                    },
                )
                res = self.backend.run_workload(probe_wl, os_cpus, core_arg, probe_sec, max_t, self.watchdog)
                self.clear_precommit()

                if not res["passed"]:
                    last_res = res
                    last_reason = str(res.get("reason") or "CALC_ERROR")
                    if last_reason == "THERMAL_LIMIT":
                        return {"culpritCore": None, "narrowedCores": [], "reason": "THERMAL_LIMIT", "res": res}
                    h = res.get("failingCoreHint")
                    if h is not None and int(h) in half:
                        return {"culpritCore": int(h), "narrowedCores": [int(h)], "reason": last_reason, "res": res}
                    attr_cores = [int(x) for x in (res.get("attributedCores") or []) if int(x) in half]
                    if len(attr_cores) == 1:
                        return {"culpritCore": attr_cores[0], "narrowedCores": attr_cores, "reason": last_reason, "res": res}
                    if len(attr_cores) > 1 and len(attr_cores) < len(half):
                        matched_half = sorted(attr_cores)
                    else:
                        matched_half = list(half)
                    narrowed_ever = True
                    break

            if matched_half is None:
                return {
                    "culpritCore": None,
                    "narrowedCores": current if narrowed_ever else [],
                    "reason": last_reason,
                    "res": last_res,
                }
            current = matched_half
            pb_live = self.state.get("pendingBisect")
            if isinstance(pb_live, dict) and pb_live.get("phase") == phase:
                pb_live["candidates"] = list(current)
                pb_live["narrowedFromCrash"] = True

        return {"culpritCore": current[0], "narrowedCores": current, "reason": last_reason, "res": last_res}

    def _recover_from_precommit_crash(self) -> Optional[Dict[str, Any]]:
        """Detect an active uncommitted USB pre-commit marker after an unexpected crash reboot."""
        marker = read_precommit_slot(self.precommit_file)
        if marker is None:
            self.clear_precommit(unlink=True)
            return None

        pstore = read_pstore_crash_logs(clear=True)
        smca = self.backend.poll_smca(clear=True)
        cores_map = self.state.get("cores", {})
        smca_events = list(smca.get("events") or [])
        dmesg_reader = getattr(self.backend, "read_boot_dmesg", None)
        dmesg_text = dmesg_reader() if callable(dmesg_reader) else ""
        dmesg_events = parse_dmesg_mce_events(dmesg_text, cores_map)
        all_boot_mces = smca_events + diff_smca_events(smca_events, dmesg_events)
        smca_attr = attribute_smca_events(all_boot_mces, cores_map)
        smca_core = smca_attr.get("failingCoreHint")
        smca_ccd = smca_attr.get("attributedCcd")

        core = marker.get("core")
        offset = marker.get("offset")
        phase = marker.get("phase", self.state.get("currentPhase", ""))
        workload = marker.get("workload", "unknown")
        extra = marker.get("extra") if isinstance(marker.get("extra"), dict) else {}
        raw_co_map = extra.get("coMap") if isinstance(extra.get("coMap"), dict) else None
        cs_spec_mk = str(extra.get("csSpec") or "").strip()
        co_fp = str(extra.get("coFingerprint") or "").strip()
        if not co_fp and raw_co_map:
            co_fp = format_co_map_fingerprint(raw_co_map, cs_spec=cs_spec_mk)

        raw_subset = extra.get("bisectSubset") or extra.get("subsetCores")
        subset_cores: List[int] = []
        if isinstance(raw_subset, list):
            subset_cores = sorted({int(x) for x in raw_subset if str(int(x)) in cores_map})

        active_co_cores = (
            sum(1 for v in raw_co_map.values() if v is not None and int(v) != 0)
            if raw_co_map
            else 0
        )
        multi_active_co = active_co_cores >= 2
        is_cs_marker = (phase == "Phase5_CombinedValidation" and bool(extra.get("curveShaperTier")))
        is_phase0_marker = (phase == "Phase0_Baseline")

        # Promote single-core SMCA/dmesg MCE attribution to exact core blame; when multiple COs
        # are simultaneously active (Phase 5/6), prefer hardware core-private SMCA/dmesg over heuristic marker.core!
        # NEVER promote onto Curve Shaper or Phase 0 stock baseline markers (their offset is CS delta / 0, not per-core CO!).
        smca_attributed_boot = False
        orig_marker_core: Optional[int] = None
        if (not is_cs_marker) and (not is_phase0_marker) and smca_core is not None and str(smca_core) in cores_map:
            if core is None:
                core = int(smca_core)
                smca_attributed_boot = True
            elif multi_active_co and int(smca_core) != int(core):
                orig_marker_core = int(core)
                core = int(smca_core)
                smca_attributed_boot = True
        elif (not is_cs_marker) and (not is_phase0_marker) and core is None and len(subset_cores) == 1:
            core = subset_cores[0]

        if core is not None and raw_co_map is not None:
            mv_c = raw_co_map.get(str(core), raw_co_map.get(int(core)))
            if mv_c is not None and (offset is None or smca_attributed_boot):
                offset = int(mv_c)
        if offset is None and raw_co_map:
            try:
                vals = [int(v) for v in raw_co_map.values() if v is not None]
                if vals:
                    offset = min(vals)
            except (TypeError, ValueError):
                pass

        event: Dict[str, Any] = {
            "timestampUtc": utc_now_iso(),
            "type": "HARD_CRASH",
            "phase": phase,
            "core": core,
            "offset": offset,
            "workload": workload,
            "pstoreCount": len(pstore),
            "smcaBootEvents": max(int(smca.get("eventCount", 0)), len(all_boot_mces)),
            "dmesgBootMceEvents": len(dmesg_events),
        }
        if co_fp:
            event["coFingerprint"] = co_fp
        if smca_attr.get("summary"):
            event["smcaSummary"] = smca_attr["summary"]
        if orig_marker_core is not None:
            event["heuristicMarkerCore"] = orig_marker_core
        if subset_cores:
            event["subsetCores"] = subset_cores
        self.state.setdefault("crashHistory", []).append(event)

        if phase == "Phase6_LongSoak":
            # Back off active Curve Shaper to 0 first before touching verified per-core CO!
            if self._reset_phase6_curve_shaper_first(f"hard crash during {workload}", error_type="HARD_CRASH"):
                self.state.pop("pendingBisect", None)
            else:
                soak = self.state.setdefault("soak", {"cleanSecondsElapsed": 0.0, "adjustments": 0, "done": False})
                buf = int(self.state.get("safetyBufferCo", 2))
                soak["initialized"] = True

                def _cur_soak_co(cid_str: str, core_obj: Dict[str, Any]) -> int:
                    cands: List[int] = []
                    if raw_co_map is not None:
                        mv = raw_co_map.get(cid_str, raw_co_map.get(int(cid_str)))
                        if mv is not None:
                            cands.append(int(mv))
                    if core_obj.get("finalRecommendedCo") is not None:
                        cands.append(int(core_obj["finalRecommendedCo"]))
                    elif core_obj.get("discoveredFinalCo") is not None:
                        cands.append(int(core_obj["discoveredFinalCo"]))
                    if not cands:
                        comb = int(core_obj.get("combinedLimit") if core_obj.get("combinedLimit") is not None else 0)
                        cands.append(min(0, comb + buf) if comb <= 0 else min(self.co_max, comb + buf))
                    return max(cands)

                eff_p6_map = {int(cid): _cur_soak_co(cid, c) for cid, c in cores_map.items()}
                prev_all_max = bool(eff_p6_map) and all(v >= self.co_max for v in eff_p6_map.values())
                max_soak_adj = max(16, len(cores_map) * 4)

                if core is not None and str(core) in cores_map:
                    soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
                    soak["cleanSecondsElapsed"] = 0.0
                    c = cores_map[str(core)]
                    c["hardCrashes"] = int(c.get("hardCrashes", 0)) + 1
                    cur_v = eff_p6_map[int(core)]
                    if cur_v not in c.get("failedOffsets", []):
                        c.setdefault("failedOffsets", []).append(cur_v)
                    new_v = min(self.co_max, cur_v + 1)
                    self._sync_core_combined_floor(c, new_v, buf)
                    c["discoveredFinalCo"] = new_v
                    c["finalRecommendedCo"] = new_v
                    if workload == "bisect_probe" or isinstance(self.state.get("pendingBisect"), dict):
                        self._mark_bisect_resolved_crashes("Phase6_LongSoak", int(core))
                    self.state.pop("pendingBisect", None)
                    if (cur_v >= self.co_max) or int(soak["adjustments"]) >= max_soak_adj:
                        soak["exhausted"] = True
                elif len(subset_cores) > 1:
                    # Hard crash during Phase 6 CCD subset or bisect probe: narrow directly to subset_cores
                    # without penalizing any innocent core!
                    soak["cleanSecondsElapsed"] = 0.0
                    self.state["pendingBisect"] = {
                        "phase": "Phase6_LongSoak",
                        "candidates": list(subset_cores),
                        "coMap": {str(k): int(v) for k, v in eff_p6_map.items()},
                        "csSpec": cs_spec_mk,
                        "workload": str(extra.get("bisectWorkload") or workload),
                        "narrowedFromCrash": True,
                        "fromHardCrash": True,
                    }
                elif prev_all_max or int(soak.get("adjustments", 0)) + 1 >= max_soak_adj:
                    soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
                    soak["cleanSecondsElapsed"] = 0.0
                    soak["exhausted"] = True
                    self.state.pop("pendingBisect", None)
                elif len(cores_map) >= 4:
                    # Unattributed all-core Phase 6 hard crash on 4C..64C AM5 CPUs -> arm CCD & core bisect on resume!
                    soak["cleanSecondsElapsed"] = 0.0
                    if smca_ccd is not None:
                        init_cands = [int(cid) for cid, c in cores_map.items() if int(c.get("ccd", 0)) == int(smca_ccd)]
                    else:
                        init_cands = sorted(int(cid) for cid in cores_map.keys())
                    self.state["pendingBisect"] = {
                        "phase": "Phase6_LongSoak",
                        "candidates": init_cands or sorted(int(cid) for cid in cores_map.keys()),
                        "coMap": {str(k): int(v) for k, v in eff_p6_map.items()},
                        "csSpec": cs_spec_mk,
                        "workload": str(extra.get("bisectWorkload") or workload),
                        "narrowedFromCrash": bool(smca_ccd is not None),
                        "fromHardCrash": True,
                    }
                else:
                    soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
                    soak["cleanSecondsElapsed"] = 0.0
                    for cid, c in cores_map.items():
                        cur_v = eff_p6_map[int(cid)]
                        new_v = min(self.co_max, cur_v + 1)
                        self._sync_core_combined_floor(c, new_v, buf)
                        c["discoveredFinalCo"] = new_v
                        c["finalRecommendedCo"] = new_v
                    self.state.pop("pendingBisect", None)
        elif is_cs_marker:
            tier = str(extra.get("curveShaperTier") or "").lower()
            cs_obj = self.state.setdefault("curveShaper", {})
            cs_obj["done"] = True
            cs_obj["highFreqRaw"] = 0
            cs_obj["highFreqFinal"] = 0
            cs_obj["maxFreqRaw"] = 0
            cs_obj["maxFreqFinal"] = 0
            if tier in ("high", "max"):
                saved_med = int(extra.get("medFreqFinal") if extra.get("medFreqFinal") is not None else cs_obj.get("medFreqFinal", 0))
                saved_med_raw = int(extra.get("medFreqRaw") if extra.get("medFreqRaw") is not None else cs_obj.get("medFreqRaw", 0))
                if saved_med < 0:
                    cs_obj["medFreqRaw"] = saved_med_raw
                    cs_obj["medFreqFinal"] = saved_med
                    cs_obj["probeVerified"] = True
                    cs_obj["tuned"] = True
                    cs_obj["spec"] = f"med:0,{saved_med},{saved_med}"
                    cs_obj["skippedReason"] = f"Backed off {tier} band after Curve Shaper hard crash (preserved verified med:0,{saved_med},{saved_med})"
                else:
                    cs_obj["medFreqFinal"] = 0
                    cs_obj["tuned"] = False
                    cs_obj["spec"] = ""
                    cs_obj["skippedReason"] = f"Backed off after Curve Shaper {tier} hard crash"
            else:
                cs_obj["medFreqRaw"] = 0
                cs_obj["medFreqFinal"] = 0
                cs_obj["tuned"] = False
                cs_obj["spec"] = ""
                cs_obj["skippedReason"] = "Backed off after Curve Shaper med hard crash"
            self.state.pop("pendingBisect", None)
        elif is_phase0_marker:
            self.state.pop("pendingBisect", None)
        elif core is not None and str(core) in cores_map:
            c = cores_map[str(core)]
            c["hardCrashes"] = int(c.get("hardCrashes", 0)) + 1
            eff_off = offset
            if eff_off is None:
                if phase == "Phase5_CombinedValidation":
                    eff_off = c.get("combinedLimit") if c.get("combinedLimit") is not None else c.get("deepIsolatedLimit", 0)
                elif phase == "Phase4_DeepIsolated":
                    eff_off = c.get("deepIsolatedLimit", 0)
            if eff_off is not None and int(eff_off) not in c.get("failedOffsets", []):
                c.setdefault("failedOffsets", []).append(int(eff_off))
            # Apply adaptive backoff; if offset is ALREADY at or above co_max (+5), mark > co_max so we NEVER bootloop!
            backoff = min(6, 2 + c["hardCrashes"])
            if eff_off is not None:
                safe_ceil = (self.co_max + 1) if int(eff_off) >= self.co_max else min(self.co_max, int(eff_off) + backoff)
                if phase == "Phase4_DeepIsolated":
                    c["deepIsolatedLimit"] = safe_ceil
                elif phase == "Phase2_BinarySearch":
                    prev_ceil = c.get("phase2CrashCeil")
                    new_ceil = safe_ceil if prev_ceil is None else max(int(prev_ceil), safe_ceil)
                    c["phase2CrashCeil"] = new_ceil
                    c["roughLimit"] = max(c.get("roughLimit") if c.get("roughLimit") is not None else new_ceil, new_ceil)
                    if c.get("phase2BestPass") is not None and int(c["phase2BestPass"]) < new_ceil:
                        c["phase2BestPass"] = None
                elif phase == "Phase5_CombinedValidation":
                    self.state["phase5CombinedDone"] = False
                    if workload == "combined_rotate" or ("|rot=" in co_fp):
                        self.state["phase5KillerStage"] = "rotate"
                        self.state["phase5KillerCore"] = int(core)
                    elif workload == "subset_ycruncher_kizuna" or subset_cores:
                        self.state["phase5KillerStage"] = "ccd_subset"
                        if subset_cores:
                            self.state["phase5KillerSubset"] = list(subset_cores)
                    else:
                        self.state["phase5KillerStage"] = "all_core"
                    c["combinedLimit"] = min(self.co_max, max(int(eff_off) + 2, safe_ceil)) if int(eff_off) < self.co_max else (self.co_max + 1)
                    if c["combinedLimit"] > self.co_max:
                        self.state["phase5Exhausted"] = True
                    if workload == "bisect_probe" or isinstance(self.state.get("pendingBisect"), dict):
                        self._mark_bisect_resolved_crashes("Phase5_CombinedValidation", int(core))
            self.state.pop("pendingBisect", None)
        elif phase == "Phase5_CombinedValidation":
            self.state["phase5CombinedDone"] = False
            if workload == "subset_ycruncher_kizuna" or subset_cores:
                self.state["phase5KillerStage"] = "ccd_subset"
                if subset_cores:
                    self.state["phase5KillerSubset"] = list(subset_cores)
            else:
                self.state["phase5KillerStage"] = "all_core"
            # Phase 5 multi-core hard crash (all-core, CCD subset, or bisect subset):
            # narrow via pendingBisect so ONLY the culprit core/CCD backs off!
            co_map_src = raw_co_map or {}
            eff_map: Dict[int, int] = {}
            for cid, c in cores_map.items():
                idx = int(cid)
                v = co_map_src.get(cid, co_map_src.get(idx))
                if v is None:
                    v = c.get("combinedLimit") if c.get("combinedLimit") is not None else c.get("deepIsolatedLimit", 0)
                eff_map[idx] = int(v)
            if eff_map:
                if all(v >= self.co_max for v in eff_map.values()):
                    self.state["phase5Exhausted"] = True
                    self.state.pop("pendingBisect", None)
                elif len(subset_cores) > 1:
                    self.state["pendingBisect"] = {
                        "phase": "Phase5_CombinedValidation",
                        "candidates": list(subset_cores),
                        "coMap": {str(k): int(v) for k, v in eff_map.items()},
                        "csSpec": "",
                        "workload": str(extra.get("bisectWorkload") or workload),
                        "narrowedFromCrash": True,
                        "fromHardCrash": True,
                    }
                elif len(cores_map) >= 4:
                    if smca_ccd is not None:
                        init_cands = [int(cid) for cid, c in cores_map.items() if int(c.get("ccd", 0)) == int(smca_ccd)]
                    else:
                        init_cands = sorted(eff_map.keys())
                    self.state["pendingBisect"] = {
                        "phase": "Phase5_CombinedValidation",
                        "candidates": init_cands or sorted(eff_map.keys()),
                        "coMap": {str(k): int(v) for k, v in eff_map.items()},
                        "csSpec": "",
                        "workload": str(extra.get("bisectWorkload") or workload),
                        "narrowedFromCrash": bool(smca_ccd is not None),
                        "fromHardCrash": True,
                    }
                else:
                    min_v = min(eff_map.values())
                    for idx, val in eff_map.items():
                        new_v = min(self.co_max, val + 2) if val == min_v else val
                        cores_map[str(idx)]["combinedLimit"] = new_v

        # Global 2-strike anti-bootloop fuse: ONLY trips if the exact same
        # (phase, core, offset, workload, coFingerprint) hard-crashes >= 2 times without progressing!
        same_crashes = sum(
            1 for e in self.state.get("crashHistory", [])
            if e.get("type") == "HARD_CRASH"
            and e.get("phase") == phase
            and e.get("core") == core
            and e.get("offset") == offset
            and e.get("workload") == workload
            and str(e.get("coFingerprint") or "") == co_fp
        )
        if same_crashes >= 2:
            fp_tag = f", coMap={co_fp}" if co_fp else ""
            self.state.pop("pendingBisect", None)
            self.state["bootloopTripped"] = (
                f"Anti-bootloop guard stopped repeated hard crash ({phase}, core={core}, co={offset}, workload={workload}{fp_tag})."
            )

        self.backend.reset_co()
        self.backend.reset_cs()
        self.clear_precommit(unlink=True)
        fp_log = f" fp={co_fp}" if co_fp else ""
        smca_log = f" smca={smca_attr['summary']}" if smca_attr.get("summary") else ""
        self.log(f"CRASH RECOVERED from USB pre-commit marker: phase={phase} core={core} co={offset} workload={workload}{fp_log}{smca_log}")
        self.save_state()
        return event

    def _estimate_remaining_seconds(self, phase: str) -> float:
        idx = PHASE_ORDER.index(phase) if phase in PHASE_ORDER else 0
        if self.state.get("status") == "COMPLETED":
            return 0.0
        cores = self.state.get("cores") or {}
        hw = self.state.get("hardware") or {}
        n_cores = max(1, int(hw.get("physicalCores") or len(cores) or 1))
        cs_sup = bool((self.state.get("curveShaper") or {}).get("supported", False))
        ph = estimate_usb_phase_seconds(self.profile_name, n_cores, curve_shaper_supported=cs_sup)

        rem = 0.0
        if idx == 0:
            rem += (ph["p0"] * 0.6) if self.state.get("baseline") is None else 0.0
        if idx < 1:
            rem += ph["p1"]
        elif idx == 1:
            rem += ph["p1"] * 0.5

        if idx < 2:
            rem += ph["p2"]
        elif idx == 2:
            undone2 = sum(1 for c in cores.values() if isinstance(c, dict) and not c.get("phase2Done"))
            rem += max(0, undone2) * ph["p2_per_core"]

        if idx < 3:
            rem += ph["p3"]
        elif idx == 3:
            undone3 = sum(1 for c in cores.values() if isinstance(c, dict) and not c.get("phase3Done"))
            rem += max(0, undone3) * ph["p3_per_core"]

        if idx < 4:
            rem += ph["p4"]
        elif idx == 4:
            undone4 = sum(1 for c in cores.values() if isinstance(c, dict) and not c.get("phase4Done"))
            rem += max(0, undone4) * ph["p4_per_core"]

        if idx < 5:
            rem += ph["p5"]
        elif idx == 5:
            cs_obj = self.state.get("curveShaper") or {}
            all_comb_set = bool(cores) and all((c or {}).get("combinedLimit") is not None for c in cores.values())
            if all_comb_set and cs_sup and not cs_obj.get("done"):
                rem += 3.0 * float(self.prof["csProbeSec"])
            else:
                rem += ph["p5"] * 0.55

        if idx < 6:
            rem += ph["p6"]
        elif idx == 6:
            soak_target = float(self.prof["soakTotalSec"])
            soak_el = float((self.state.get("soak") or {}).get("cleanSecondsElapsed", 0.0))
            rem += max(0.0, soak_target - soak_el) * 1.05

        if idx <= 7:
            rem += ph["p7"] if idx < 7 else (ph["p7"] * 0.5)
        return max(0.0, rem)

    def _set_progress(self, phase: str, pct: float, label: str) -> None:
        idx = PHASE_ORDER.index(phase) if phase in PHASE_ORDER else 0
        self.state["currentPhase"] = phase
        pct_clamped = round(max(0.0, min(100.0, pct)), 1)
        rem_sec = 0.0 if pct_clamped >= 100.0 else self._estimate_remaining_seconds(phase)
        rem_min = round(rem_sec / 60.0, 1)
        if pct_clamped >= 100.0:
            eta_txt = "Completed"
        elif rem_sec < 45.0:
            eta_txt = "< 1m"
        else:
            eta_txt = format_estimate_badge(rem_sec / 60.0)
        elapsed_now = self._current_elapsed_sec()
        self.state["progress"] = {
            "phaseIndex": idx,
            "totalPhases": len(PHASE_ORDER),
            "percentComplete": pct_clamped,
            "estimatedRemainingMin": rem_min,
            "etaText": eta_txt,
            "elapsedSeconds": elapsed_now,
            "activeStageLabel": label,
        }
        self.save_state()

    def _effective_max_temp(self) -> float:
        return float(self.state.get("hardware", {}).get("effectiveMaxTempC", 95.0))

    def _thermal_settle(self, seconds: float) -> None:
        """Brief thermal cooldown pause on real hardware so 1T boost tests start cool (no-op in SelfTest/Sim)."""
        if self.profile_name == "SelfTest" or isinstance(self.backend, SimHardwareBackend):
            return
        rem = max(0.0, float(seconds))
        deadline = time.monotonic() + rem
        while True:
            self.check_control_commands()
            left = deadline - time.monotonic()
            if left <= 0.0:
                break
            time.sleep(min(0.5, left))

    @staticmethod
    def _update_core_clock_telemetry(core_obj: Optional[Dict[str, Any]], bench_res: Optional[Dict[str, Any]]) -> None:
        """Refresh cores[k]['lastEffectiveMhz'], lastPeakEffectiveMhz, and lastStretchPpm from tuned measurements."""
        if not isinstance(core_obj, dict) or not isinstance(bench_res, dict):
            return
        eff = float(bench_res.get("effectiveMhz") or 0.0)
        peak_eff = float(bench_res.get("peakEffectiveMhz") or 0.0)
        if eff > 0.0:
            core_obj["lastEffectiveMhz"] = round(eff, 1)
        elif peak_eff > 0.0:
            core_obj["lastEffectiveMhz"] = round(peak_eff, 1)
        if peak_eff > 0.0:
            core_obj["lastPeakEffectiveMhz"] = round(peak_eff, 1)
        sppm = bench_res.get("stretchPpm")
        if sppm is not None and int(sppm) > 0:
            core_obj["lastStretchPpm"] = int(sppm)
        elif bench_res.get("stretchRatio") is not None:
            sr = float(bench_res["stretchRatio"])
            if sr > 0.0:
                core_obj["lastStretchPpm"] = int(round(sr * 1_000_000))

    # ------------------------------------------------------------------
    # Standalone Utility Modes (Pre-flight RAM Gate & A/B Benchmark)
    # ------------------------------------------------------------------

    def _clear_stale_control_cmd(self) -> None:
        clear_control_commands(self.data_root)

    def run_ram_gate_only(self) -> Dict[str, Any]:
        """Standalone DDR5/EXPO/IMC stability verification at stock CO=0."""
        if not self.run_lock.acquire():
            raise RuntimeError("Another Undervolty orchestrator instance is already running.")
        try:
            clear_bench_ab_status(self.data_root)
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
            r2 = (
                self.backend.run_workload("baseline_mprime_blend", [], -1, dur, max_t, self.watchdog)
                if r1["passed"]
                else {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
            )
            passed = bool(r1["passed"] and r2["passed"])
            result = {"ok": passed, "passed": passed, "ycruncherVt3": r1, "mprimeBlend": r2}
            if passed:
                self.state["status"] = "COMPLETED"
            else:
                failed_res = r1 if not r1["passed"] else r2
                reason = str(failed_res.get("reason") or "CALC_ERROR")
                prog = self.state.setdefault("progress", {})
                prog["estimatedRemainingMin"] = 0.0
                prog["etaText"] = "Aborted"
                if reason == "THERMAL_LIMIT":
                    peak_t = float(failed_res.get("peakTempC") or 0.0)
                    self.state["status"] = "ABORTED_THERMAL_LIMIT"
                    self.state["abortCategory"] = "THERMAL_LIMIT"
                    self.state["abortReason"] = (
                        f"Sustained thermal emergency (peak {peak_t:.1f}C; TjMax {max_t:.1f}C) "
                        "during stock CO=0 RAM/EXPO gate."
                    )
                    prog["activeStageLabel"] = "Aborted (THERMAL_LIMIT) — SMU reset to safe CO=0"
                else:
                    self.state["status"] = "ABORTED_BASELINE_UNSTABLE"
                    self.state["abortCategory"] = "BASELINE_RAM_UNSTABLE"
                    self.state["abortReason"] = f"DDR5/EXPO/IMC failed at stock CO=0 ({reason})."
                    prog["activeStageLabel"] = "Aborted (BASELINE_RAM_UNSTABLE) — SMU reset to safe CO=0"
            self.save_state()
            return result
        finally:
            self.run_lock.release()

    def run_benchmark_ab_only(self) -> Dict[str, Any]:
        """Compare stock CO=0 (CS=0) vs currently discovered CO (+ Zen 5 CS) offsets in state.json."""
        if not self.run_lock.acquire():
            return {
                "ok": False,
                "error": "ALREADY_RUNNING",
                "message": "Another Undervolty orchestrator run or benchmark is already active.",
            }
        try:
            loaded = self.load_state()
            ok_can, reason_cannot = can_run_ab_benchmark(loaded)
            if not ok_can or not isinstance(loaded, dict):
                write_bench_ab_status(
                    self.data_root,
                    {
                        "active": False,
                        "state": "failed",
                        "message": reason_cannot,
                        "expiresEpoch": time.time() + 15.0,
                    },
                )
                return {"ok": False, "error": "NO_TUNED_OFFSETS", "message": reason_cannot}

            self.state = loaded
            pin_to_housekeeping_cpu()
            self._clear_stale_control_cmd()
            if self.watchdog:
                self.watchdog.arm()

            co_list = extract_final_co_list(self.state)
            co_map = {i: int(v) for i, v in enumerate(co_list)}
            cs_obj = self.state.get("curveShaper") or {}
            cs_spec = (
                normalize_curve_shaper_spec(str(cs_obj.get("spec") or ""))
                if (cs_obj.get("tuned") or cs_obj.get("spec"))
                else ""
            )
            top_core = select_top_boost_core(self.state)
            top_cppc = int(((self.state.get("cores") or {}).get(str(top_core)) or {}).get("cppcPerfRank", 0))
            peak_cand_cores = select_peak_boost_candidate_cores(self.state, top_core=top_core)
            peak_cand_core = peak_cand_cores[0] if peak_cand_cores else None

            # Archive original Phase 7 A/B summary before standalone A/B overwrites baseline/finalBench
            if not self.state.get("phase7AbSummary"):
                orig_ab = self.state.get("abSummary") or compute_ab_summary(self.state)
                if isinstance(orig_ab, dict):
                    self.state["phase7AbSummary"] = dict(orig_ab)

            saved_prof = str(self.state.get("profileName") or "")
            is_fast_bench = (
                self.profile_name == "SelfTest"
                or saved_prof == "SelfTest"
                or isinstance(self.backend, SimHardwareBackend)
            )
            if self.profile_name == "SelfTest" or saved_prof == "SelfTest":
                dur = float(PROFILES["SelfTest"]["benchSec"])
            else:
                prof_src = PROFILES.get(saved_prof) or self.prof
                dur = max(3.0, float(prof_src["benchSec"]))

            def _pub_ab(step: int, pct: int, label: str) -> Optional[Dict[str, Any]]:
                cmd = read_control_command(self.data_root)
                if cmd and str(cmd.get("action", "")).lower() in ("pause", "stop", "abort"):
                    clear_control_commands(self.data_root)
                    write_bench_ab_status(
                        self.data_root,
                        {
                            "active": False,
                            "state": "cancelled",
                            "percent": 0,
                            "stageLabel": "A/B Benchmark cancelled (SMU reset to CO=0).",
                            "message": "A/B Benchmark cancelled (SMU reset to CO=0).",
                            "expiresEpoch": time.time() + 15.0,
                        },
                    )
                    return {"ok": False, "error": "CANCELLED", "message": "A/B Benchmark cancelled."}
                write_bench_ab_status(
                    self.data_root,
                    {
                        "active": True,
                        "state": "running",
                        "step": step,
                        "totalSteps": 4,
                        "percent": pct,
                        "stageLabel": label,
                        "topCore": top_core,
                        "peakBoostCore": peak_cand_core if peak_cand_core is not None else top_core,
                        "csSpec": cs_spec,
                        "expiresEpoch": time.time() + max(90.0, dur * 6.0),
                    },
                )
                return None

            def _ab_settle(sec: float) -> Optional[Dict[str, Any]]:
                if is_fast_bench:
                    return None
                deadline = time.monotonic() + max(0.0, float(sec))
                while True:
                    if self.watchdog:
                        self.watchdog.ping()
                    cmd = read_control_command(self.data_root)
                    if cmd and str(cmd.get("action", "")).lower() in ("pause", "stop", "abort"):
                        return _pub_ab(0, 0, "")
                    left = deadline - time.monotonic()
                    if left <= 0.0:
                        return None
                    time.sleep(min(0.5, left))

            stock_peak_scs: Dict[int, Dict[str, Any]] = {}
            tuned_peak_scs: Dict[int, Dict[str, Any]] = {}
            try:
                self.backend.platform_tune(vcache_mode="frequency")
                hw_info = self.backend.info()
                if isinstance(hw_info, dict) and isinstance(hw_info.get("platform"), dict):
                    self.state.setdefault("hardware", {})["platform"] = dict(hw_info["platform"])
                self._sync_backend_topology()

                # Step 1/4: Cool Stock (CO=0, CS=0) Single-Core BEFORE All-Core!
                pk_hint = (" + " + "+".join(f"C{c}" for c in peak_cand_cores)) if peak_cand_cores else ""
                cancel = _pub_ab(
                    1,
                    15,
                    f"Step 1/4: Benchmarking Stock (CO=0) Single-Core (Core {top_core}, CPPC {top_cppc}{pk_hint})...",
                )
                if cancel is not None:
                    return cancel
                self.backend.reset_co()
                self.backend.reset_cs()
                stock_sc = self.backend.bench(core=top_core, all_cores=False, duration_sec=dur, watchdog=self.watchdog)
                stock_sc["core"] = top_core
                for pc_idx in peak_cand_cores:
                    cancel = _ab_settle(1.0)
                    if cancel is not None:
                        return cancel
                    sc_pk = self.backend.bench(core=pc_idx, all_cores=False, duration_sec=dur, watchdog=self.watchdog)
                    sc_pk["core"] = pc_idx
                    stock_peak_scs[pc_idx] = sc_pk

                cancel = _ab_settle(1.5)
                if cancel is not None:
                    return cancel

                # Step 2/4: Cool Tuned (CO + Zen 5 Curve Shaper) Single-Core BEFORE All-Core!
                cs_tag = " + CS" if cs_spec else ""
                cancel = _pub_ab(
                    2,
                    40,
                    f"Step 2/4: Benchmarking Tuned Single-Core (Core {top_core}, CO {co_map[top_core]:+d}{pk_hint}{cs_tag})...",
                )
                if cancel is not None:
                    return cancel
                self.backend.set_co_map(co_map)
                if cs_spec:
                    self.backend.set_cs(cs_spec)
                else:
                    self.backend.reset_cs()
                tuned_sc = self.backend.bench(core=top_core, all_cores=False, duration_sec=dur, watchdog=self.watchdog)
                tuned_sc["core"] = top_core
                for pc_idx in peak_cand_cores:
                    cancel = _ab_settle(1.0)
                    if cancel is not None:
                        return cancel
                    tn_pk = self.backend.bench(core=pc_idx, all_cores=False, duration_sec=dur, watchdog=self.watchdog)
                    tn_pk["core"] = pc_idx
                    tuned_peak_scs[pc_idx] = tn_pk

                cancel = _ab_settle(2.0)
                if cancel is not None:
                    return cancel

                # Step 3/4: Stock (CO=0, CS=0) All-Core
                cancel = _pub_ab(3, 65, "Step 3/4: Benchmarking Stock (CO=0) All-Core...")
                if cancel is not None:
                    return cancel
                self.backend.reset_co()
                self.backend.reset_cs()
                stock_ac = self.backend.bench(all_cores=True, duration_sec=dur, watchdog=self.watchdog)

                cancel = _ab_settle(3.0)
                if cancel is not None:
                    return cancel

                # Step 4/4: Tuned (CO + Zen 5 Curve Shaper) All-Core
                cancel = _pub_ab(4, 88, f"Step 4/4: Benchmarking Tuned CO{cs_tag} All-Core...")
                if cancel is not None:
                    return cancel
                self.backend.set_co_map(co_map)
                if cs_spec:
                    self.backend.set_cs(cs_spec)
                else:
                    self.backend.reset_cs()
                tuned_ac = self.backend.bench(all_cores=True, duration_sec=dur, watchdog=self.watchdog)
            finally:
                try:
                    self.backend.reset_co()
                except Exception:
                    pass
                try:
                    self.backend.reset_cs()
                except Exception:
                    pass
                if self.watchdog:
                    self.watchdog.disarm()

            # Refresh tuned core effective clock & stretch telemetry so Web UI & TUI [D] matrix stay current!
            cores_map = self.state.get("cores") or {}
            self._update_core_clock_telemetry(cores_map.get(str(top_core)), tuned_sc)
            for pc_idx, tn_pk in tuned_peak_scs.items():
                self._update_core_clock_telemetry(cores_map.get(str(pc_idx)), tn_pk)

            # Pick best peak-boost candidate among probed secondary cores
            best_pk_core: Optional[int] = None
            best_pk_mhz = -1.0
            for pc_idx, tn_pk in tuned_peak_scs.items():
                m_pk = max(float(tn_pk.get("peakEffectiveMhz") or 0.0), float(tn_pk.get("effectiveMhz") or 0.0))
                if m_pk > best_pk_mhz:
                    best_pk_mhz = m_pk
                    best_pk_core = pc_idx

            # Preserve baseline.ramGatePassed and all existing perCoreBench entries (Windows ReportGenerator parity!)
            prev_base = dict(self.state.get("baseline") or {})
            prev_base_pc = dict(prev_base.get("perCoreBench") or {})
            prev_base_pc[str(top_core)] = stock_sc
            for pc_idx, sc_pk in stock_peak_scs.items():
                prev_base_pc[str(pc_idx)] = sc_pk
            if best_pk_core is not None and best_pk_core in stock_peak_scs:
                prev_base["peakBoostCore"] = best_pk_core
                prev_base["peakBoostBench"] = stock_peak_scs[best_pk_core]
            prev_base["allCoreBench"] = stock_ac
            prev_base["singleCoreBench"] = stock_sc
            prev_base["perCoreBench"] = prev_base_pc
            prev_base["topBoostCore"] = top_core
            self.state["baseline"] = prev_base

            prev_fin = dict(self.state.get("finalBench") or {})
            prev_fin_pc = dict(prev_fin.get("perCoreBench") or {})
            prev_fin_pc[str(top_core)] = tuned_sc
            for pc_idx, tn_pk in tuned_peak_scs.items():
                prev_fin_pc[str(pc_idx)] = tn_pk
            if best_pk_core is not None and best_pk_core in tuned_peak_scs:
                prev_fin["peakBoostCore"] = best_pk_core
                prev_fin["peakBoostBench"] = tuned_peak_scs[best_pk_core]
            prev_fin["allCoreBench"] = tuned_ac
            prev_fin["singleCoreBench"] = tuned_sc
            prev_fin["perCoreBench"] = prev_fin_pc
            prev_fin["topBoostCore"] = top_core
            prev_fin["appliedCurveShaperSpec"] = cs_spec
            prev_fin["benchmarkedUtc"] = utc_now_iso()
            self.state["finalBench"] = prev_fin

            ab_sum = compute_ab_summary(self.state)
            self.state["abSummary"] = ab_sum

            prev_cloud = str((self.state.get("exports") or {}).get("cloudShareCode") or "").strip()
            exports = export_all_usb_artifacts(self.data_root, self.state, share_code=prev_cloud)
            if prev_cloud:
                exports["cloudShareCode"] = prev_cloud
            self.state["exports"] = exports
            self.save_state()

            write_bench_ab_status(
                self.data_root,
                {
                    "active": False,
                    "state": "completed",
                    "step": 4,
                    "totalSteps": 4,
                    "percent": 100,
                    "stageLabel": "A/B Benchmark complete — Stock vs. Tuned comparison updated.",
                    "message": "A/B Benchmark complete — Stock vs. Tuned comparison updated.",
                    "topCore": top_core,
                    "peakBoostCore": peak_cand_core if peak_cand_core is not None else top_core,
                    "csSpec": cs_spec,
                    "expiresEpoch": time.time() + 20.0,
                },
            )
            pk_log = (
                f", Peak 1T {(ab_sum or {}).get('peakSingleCoreMhz', 0.0):.1f} MHz (C{(ab_sum or {}).get('peakSingleCoreIndex', top_core)})"
                if (ab_sum or {}).get("peakSingleCoreMhz", 0.0) > 0.0
                else ""
            )
            self.log(
                f"A/B Benchmark complete (topCore=C{top_core}, cs='{cs_spec or 'none'}'): "
                f"All-Core {(ab_sum or {}).get('allCoreDeltaPct', 0.0):+.2f}%, "
                f"Clock {(ab_sum or {}).get('effMhzDelta', 0.0):+.0f} MHz, "
                f"Temp {(ab_sum or {}).get('tempDeltaC', 0.0):+.1f}C{pk_log}"
            )
            self._maybe_auto_sync_telemetry("A/B Bench")
            return {
                "ok": True,
                "abSummary": ab_sum,
                "stock": self.state["baseline"],
                "tuned": self.state["finalBench"],
            }
        except Exception as exc:
            write_bench_ab_status(
                self.data_root,
                {
                    "active": False,
                    "state": "failed",
                    "message": f"A/B Benchmark failed: {exc}",
                    "expiresEpoch": time.time() + 15.0,
                },
            )
            return {"ok": False, "error": "BENCH_AB_FAILED", "message": str(exc)}
        finally:
            self.run_lock.release()

    # ------------------------------------------------------------------
    # Full 8-Phase Tuning State Machine
    # ------------------------------------------------------------------

    def run_boot_auto_resume(self, delay_sec: float = 5.0) -> Optional[Dict[str, Any]]:
        """Automatically resume an interrupted RUNNING tune after a visible, cancellable
        countdown on boot (Monitor TUI + Phone Web UI both display live remaining seconds)."""
        existing = self.load_state()
        marker = read_precommit_slot(self.precommit_file)
        if not existing:
            return None
        st_val = str(existing.get("status", ""))
        should_resume = (st_val == "RUNNING") or (marker is not None and st_val in ("RUNNING", "PAUSED"))
        if not should_resume:
            return None

        if not self.run_lock.acquire():
            return None
        pin_to_housekeeping_cpu()
        self._clear_stale_control_cmd()
        try:
            try:
                self.backend.reset_co()
            except Exception:
                pass
            wait_s = max(0.0, float(delay_sec))
            deadline = time.monotonic() + wait_s
            prof_name = str(existing.get("profileName") or self.profile_name)
            phase_name = str(existing.get("currentPhase") or "")
            pct_val = float((existing.get("progress") or {}).get("percentComplete", 0.0))
            self.log(f"Boot auto-resume armed for {prof_name} ({phase_name}, {pct_val:.1f}%) in {wait_s:.1f}s...")

            while True:
                rem = max(0.0, deadline - time.monotonic())
                write_auto_resume_status(
                    self.data_root,
                    {
                        "active": True,
                        "remainingSec": round(rem, 1),
                        "totalDelaySec": wait_s,
                        "expiresEpoch": time.time() + rem,
                        "profileName": prof_name,
                        "currentPhase": phase_name,
                        "percentComplete": pct_val,
                        "crashMarkerPresent": marker is not None,
                    },
                )
                cmd = read_control_command(self.data_root)
                if cmd and str(cmd.get("action", "")).lower() in ("pause", "stop", "abort"):
                    act = str(cmd.get("action", "")).lower()
                    clear_control_commands(self.data_root)
                    clear_auto_resume_status(self.data_root)
                    self.state = existing
                    try:
                        self.backend.reset_co()
                        self.backend.reset_cs()
                    except Exception:
                        pass
                    self.state["status"] = "ABORTED_USER" if act == "abort" else "PAUSED"
                    prog = self.state.setdefault("progress", {})
                    if act == "abort":
                        self.state["abortCategory"] = "USER_ABORT"
                        self.state["abortReason"] = "Auto-resume aborted by user."
                        prog["estimatedRemainingMin"] = 0.0
                        prog["etaText"] = "Aborted"
                    prog["activeStageLabel"] = (
                        "Auto-resume cancelled by user (SMU held at safe CO=0)"
                    )
                    self.save_state()
                    self.log(f"Boot auto-resume cancelled by user ({act}); holding safe CO=0.")
                    return self.state
                if rem <= 0.0:
                    break
                time.sleep(min(0.2, rem))

            clear_auto_resume_status(self.data_root)
            self.log("Boot auto-resume countdown complete — resuming interrupted run automatically.")
            return self._run_locked(fresh=False)
        finally:
            clear_auto_resume_status(self.data_root)
            self.run_lock.release()

    def _maybe_auto_sync_telemetry(self, context_label: str = "Phase 7") -> Optional[Dict[str, Any]]:
        """Auto-upload opt-in anonymous Silicon Lottery stats when network/Wi-Fi is reachable."""
        if not self.state or str(self.state.get("status") or "") != "COMPLETED":
            return None
        if bool(self.state.get("simulated", False)):
            return None
        consent = get_telemetry_consent(self.data_root)
        if not consent.get("optedIn"):
            return None
        endpoint = self.telemetry_endpoint_url or DEFAULT_TELEMETRY_ENDPOINT
        if not self.telemetry_endpoint_url:
            if not get_primary_lan_ip(force_refresh=True):
                self.log(f"{context_label}: Silicon Lottery opted in, but network is offline — keeping offline AM5 prior until Wi-Fi/LAN connects.")
                return None
        res = submit_anonymous_telemetry(
            self.state,
            self.data_root,
            endpoint_url=endpoint,
            persist_exports=True,
        )
        if res.get("ok") and isinstance(res.get("siliconLottery"), dict):
            sl = res["siliconLottery"]
            self.save_state()
            self.log(
                f"{context_label}: Live Silicon Lottery synced -> {sl.get('tier', '')} "
                f"(Top {sl.get('topPercent', '')}%, {sl.get('percentile', '')}th pct, "
                f"n={sl.get('sampleSize', 0)}, cohort={sl.get('cohortLabel', '')})."
            )
        elif res.get("reason") not in ("OPTED_OUT", "SIMULATED_RUN"):
            self.log(f"{context_label}: Silicon Lottery live sync deferred ({res.get('reason')}: {res.get('detail', '')}).")
        return res

    def _apply_seed_profile_to_fresh_state(self, hw_info: Dict[str, Any]) -> None:
        """Apply Progressive Profile Deepening (skip Phases 0-3) or Multi-BCLK V/F Shift Seeding
        from a matching completed .uvprofile.json on USB."""
        if not self.seed_profile_id or self.seed_mode == "none":
            return
        matches = scan_matching_usb_profiles(self.data_root, hw_info=hw_info, live_bclk_mhz=self.bclk_mhz)
        chosen = next((m for m in matches if m["id"] == self.seed_profile_id), None)
        if chosen is None:
            self.log(f"Seed profile '{self.seed_profile_id}' not found or CPU mismatch — running unseeded fresh run.")
            return

        prof_path = os.path.join(self.data_root, "profiles", chosen["filename"])
        try:
            with open(prof_path, "r", encoding="utf-8") as f:
                prof_doc = json.load(f)
        except Exception as exc:
            self.log(f"Could not read seed profile '{chosen['filename']}': {exc}")
            return
        prof_state = prof_doc.get("state") if isinstance(prof_doc, dict) else None
        if not isinstance(prof_state, dict) or not isinstance(prof_state.get("cores"), dict):
            return

        seed_prof_name = str(prof_doc.get("tuningProfile") or prof_state.get("profileName") or "Express")
        seed_bclk = float(prof_doc.get("bclkMhz") or prof_state.get("bclkMhz") or 100.0)
        bclk_diff = abs(self.bclk_mhz - seed_bclk)
        same_bclk = bclk_diff <= 0.5

        req_mode = self.seed_mode if self.seed_mode in ("deepen", "bclk_shift") else "auto"
        if req_mode == "deepen":
            eff_mode = "deepen" if same_bclk else "bclk_shift"
        elif req_mode == "bclk_shift":
            eff_mode = "bclk_shift"
        else:
            deeper = PROFILE_DEPTH.get(self.profile_name, 0) > PROFILE_DEPTH.get(seed_prof_name, 0)
            eff_mode = "deepen" if (same_bclk and deeper) else ("bclk_shift" if not same_bclk else "deepen")

        live_cores = self.state.get("cores") or {}
        seed_cores = prof_state.get("cores") or {}

        if eff_mode == "deepen":
            for cid, c in live_cores.items():
                sc = seed_cores.get(cid)
                if not isinstance(sc, dict):
                    continue
                rough = sc.get("roughLimit")
                knee = sc.get("perfKnee")
                prev_comb = sc.get("combinedLimit")
                prev_deep = sc.get("deepIsolatedLimit")
                prev_fin = sc.get("finalRecommendedCo")
                cands = [int(v) for v in (rough, knee, prev_comb, prev_deep) if v is not None]
                seed_co = max(cands) if cands else (int(prev_fin) if prev_fin is not None else 0)
                seed_co = max(self.co_min, min(self.co_max, seed_co))

                c["roughLimit"] = int(rough) if rough is not None else seed_co
                c["perfKnee"] = int(knee) if knee is not None else seed_co
                c["deepIsolatedLimit"] = seed_co
                c["combinedCandidate"] = seed_co
                c["combinedLimit"] = None
                c["discoveredFinalCo"] = None
                c["finalRecommendedCo"] = None
                if prev_fin is not None:
                    c["previousProfileFinalCo"] = int(prev_fin)
                if isinstance(sc.get("perfCurve"), list) and sc["perfCurve"]:
                    c["perfCurve"] = list(sc["perfCurve"])
                if sc.get("baselineIpcMilli") is not None:
                    c["baselineIpcMilli"] = sc["baselineIpcMilli"]
                if sc.get("baselineStretchPpm") is not None:
                    c["baselineStretchPpm"] = sc["baselineStretchPpm"]
                if isinstance(sc.get("failedOffsets"), list):
                    c["failedOffsets"] = sorted({int(x) for x in sc["failedOffsets"] if x is not None})
                c["phase2Done"] = True
                c["phase3Done"] = True
                c["phase4Done"] = False

            prev_base = prof_state.get("baseline")
            if isinstance(prev_base, dict) and prev_base.get("ramGatePassed", True):
                self.state["baseline"] = dict(prev_base)
                self.state["baseline"]["ramGatePassed"] = True
            else:
                self.state["baseline"] = {"ramGatePassed": True, "inheritedFromProfile": seed_prof_name}

            self.state["upgradedFromProfile"] = seed_prof_name
            self.state["seedInfo"] = {
                "mode": "deepen",
                "sourceProfileId": chosen["id"],
                "sourceProfileName": seed_prof_name,
                "sourceBclkMhz": round(seed_bclk, 3),
                "liveBclkMhz": round(self.bclk_mhz, 3),
                "skippedPhases": [
                    "Phase0_Baseline",
                    "Phase1_PboEnvelope",
                    "Phase2_BinarySearch",
                    "Phase3_ClockStretchMap",
                ],
            }
            self.state["currentPhase"] = "Phase4_DeepIsolated"
            rem_s = self._estimate_remaining_seconds("Phase4_DeepIsolated")
            self.state["progress"] = {
                "phaseIndex": 4,
                "totalPhases": len(PHASE_ORDER),
                "percentComplete": 52.0,
                "estimatedRemainingMin": round(rem_s / 60.0, 1),
                "etaText": format_estimate_badge(rem_s / 60.0) if rem_s >= 45.0 else "< 1m",
                "elapsedSeconds": 0.0,
                "activeStageLabel": f"Phase 4: Deepening {seed_prof_name} -> {self.profile_name} (Phases 0-3 preserved)",
            }
            self.log(
                f"Progressive Deepening ({seed_prof_name} -> {self.profile_name} @ {self.bclk_mhz:.2f} MHz): "
                f"seeded {len(live_cores)} cores from '{chosen['id']}' and skipping Phases 0-3 directly into Phase 4!"
            )
        else:
            vf_shift = int(round(vf_demand_basis_co(self.bclk_mhz) - vf_demand_basis_co(seed_bclk)))
            for cid, c in live_cores.items():
                sc = seed_cores.get(cid)
                if not isinstance(sc, dict):
                    continue
                ref_co = None
                for key in ("combinedLimit", "deepIsolatedLimit", "perfKnee", "roughLimit", "finalRecommendedCo"):
                    if sc.get(key) is not None:
                        ref_co = int(sc[key])
                        break
                if ref_co is None:
                    ref_co = 0
                shifted = max(self.co_min, min(0, ref_co + vf_shift))
                c["phase2SeedCo"] = shifted
                if sc.get("finalRecommendedCo") is not None:
                    c["previousProfileFinalCo"] = int(sc["finalRecommendedCo"])

            self.state["seedInfo"] = {
                "mode": "bclk_shift",
                "sourceProfileId": chosen["id"],
                "sourceProfileName": seed_prof_name,
                "sourceBclkMhz": round(seed_bclk, 3),
                "liveBclkMhz": round(self.bclk_mhz, 3),
                "vfShiftCo": vf_shift,
            }
            self.log(
                f"Multi-BCLK V/F Shift Seeding ({seed_bclk:.2f} -> {self.bclk_mhz:.2f} MHz, shift {vf_shift:+d} CO): "
                f"seeded Phase 2 start points from '{chosen['id']}' (clamped to [{self.co_min}, 0])."
            )

    def run(self, fresh: bool = False) -> Dict[str, Any]:
        if not self.run_lock.acquire():
            raise RuntimeError("Another Undervolty orchestrator instance is already running.")
        try:
            return self._run_locked(fresh=fresh)
        finally:
            self.run_lock.release()

    def _run_locked(self, fresh: bool = False) -> Dict[str, Any]:
        pin_to_housekeeping_cpu()
        self._clear_stale_control_cmd()
        clear_auto_resume_status(self.data_root)
        clear_bench_ab_status(self.data_root)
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
                prev_el = resolve_state_elapsed_seconds(existing, live_running=False)
                pre_marker = read_precommit_slot(self.precommit_file)
                if pre_marker is not None:
                    mk_dt = parse_iso_utc_timestamp(pre_marker.get("writtenUtc"))
                    if mk_dt is not None:
                        reboot_delta = (dt.datetime.now(dt.timezone.utc) - mk_dt).total_seconds()
                        prev_el += min(180.0, max(0.0, reboot_delta))
                    else:
                        prev_el += 45.0
                self._base_elapsed_sec = max(0.0, prev_el)
                self._session_start_mono = time.monotonic()
                self.state["attemptStartedUtc"] = utc_now_iso()
                self.state["elapsedSeconds"] = round(self._base_elapsed_sec, 1)
                saved_prof = self.state.get("profileName")
                if saved_prof in PROFILES:
                    self.profile_name = saved_prof
                    self.prof = dict(PROFILES[saved_prof])
                if isinstance(hw_info.get("platform"), dict):
                    self.state.setdefault("hardware", {})["platform"] = dict(hw_info["platform"])
                self.log(f"Resuming existing run (profile={self.profile_name}, phase={self.state.get('currentPhase')})")
                self._sync_backend_topology()
                self._recover_from_precommit_crash()
                if self.state.get("bootloopTripped"):
                    self._abort_run(
                        "ABORTED_BASELINE_UNSTABLE",
                        "BOOTLOOP_GUARD",
                        str(self.state["bootloopTripped"]),
                    )
            else:
                self.clear_precommit(unlink=True)
                self._base_elapsed_sec = 0.0
                self._session_start_mono = time.monotonic()
                self.state = self._init_fresh_state(hw_info)
                self._apply_seed_profile_to_fresh_state(hw_info)
                self._sync_backend_topology()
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
                # Never leave aggressive test CO/CS active or stale pre-commit marker on non-RUNNING exit
                if self.state.get("status") != "RUNNING":
                    self.clear_precommit(unlink=True)
                    self.backend.reset_co()
                    self.backend.reset_cs()
            except Exception:
                pass
            if self.watchdog:
                self.watchdog.disarm()

    def _phase0_baseline(self) -> None:
        self._set_progress("Phase0_Baseline", 4.0, "Phase 0: Pre-Flight DDR5/EXPO Gate & Stock Baseline (CO=0)")
        self.check_control_commands()
        self.backend.reset_co()
        self.backend.reset_cs()

        max_t = self._effective_max_temp()
        ram_sec = float(self.prof["ramGateSec"])
        self.write_precommit("Phase0_Baseline", None, 0, "baseline_ram_gate")
        r1 = self.backend.run_workload("baseline_ycruncher_vt3", [], -1, ram_sec, max_t, self.watchdog)
        r2 = (
            self.backend.run_workload("baseline_mprime_blend", [], -1, ram_sec, max_t, self.watchdog)
            if r1["passed"]
            else {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
        )
        self.clear_precommit()

        if not r1["passed"] or not r2["passed"]:
            failed_res = r1 if not r1["passed"] else r2
            reason = failed_res["reason"]
            if reason == "THERMAL_LIMIT":
                peak_t = float(failed_res.get("peakTempC") or 0.0)
                self._abort_run(
                    "ABORTED_THERMAL_LIMIT",
                    "THERMAL_LIMIT",
                    f"Sustained thermal emergency (peak {peak_t:.1f}C; TjMax {max_t:.1f}C) "
                    "during stock CO=0 baseline. Check cooler/pump PWM in BIOS.",
                )
            else:
                self._abort_run(
                    "ABORTED_BASELINE_UNSTABLE",
                    "BASELINE_RAM_UNSTABLE",
                    f"Stock CO=0 RAM/EXPO/IMC gate failed ({reason}). Stabilize DDR5/EXPO in BIOS before undervolting.",
                )

        dur = float(self.prof["benchSec"])
        top_core = select_top_boost_core(self.state)
        top_cppc_b0 = int(((self.state.get("cores") or {}).get(str(top_core)) or {}).get("cppcPerfRank", 0))
        top_ccd_b0 = int(((self.state.get("cores") or {}).get(str(top_core)) or {}).get("ccd", 0))
        tied_top_b0 = {
            int(k) for k, co_obj in (self.state.get("cores") or {}).items()
            if int(k) != top_core
            and int((co_obj or {}).get("ccd", 0)) == top_ccd_b0
            and int((co_obj or {}).get("cppcPerfRank", 0)) >= max(1, top_cppc_b0 - 2)
        }
        self._thermal_settle(3.0)
        # Run cool Single-Core baselines FIRST (starting with top_core and any tied-#1 CPPC sibling) BEFORE All-Core heat soak!
        core_keys = sorted(
            self.state["cores"].keys(),
            key=lambda k: (0 if int(k) == top_core else (1 if int(k) in tied_top_b0 else 2), int(k)),
        )
        per_core: Dict[str, Any] = {}
        for k in core_keys:
            self.check_control_commands()
            ik = int(k)
            pc_dur = dur if (ik == top_core or ik in tied_top_b0) else max(0.25, dur * 0.5)
            per_core[k] = self.backend.bench(core=ik, all_cores=False, duration_sec=pc_dur, watchdog=self.watchdog)
            per_core[k]["core"] = ik
        self._thermal_settle(1.5)
        all_core = self.backend.bench(all_cores=True, duration_sec=dur, watchdog=self.watchdog)

        single_core = dict(per_core.get(str(top_core)) or {})
        single_core["core"] = top_core
        self.state["baseline"] = {
            "ramGatePassed": True,
            "allCoreBench": all_core,
            "singleCoreBench": single_core,
            "perCoreBench": per_core,
            "topBoostCore": top_core,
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
        pref_map = get_ccd_preferred_cores(cores, top_per_ccd=2)
        core_ids = sorted(cores.keys(), key=lambda k: (-int(cores[k].get("cppcPerfRank", 0)), int(k)))

        for pos, cid in enumerate(core_ids):
            c = cores[cid]
            if c.get("phase2Done"):
                continue
            core_idx = int(cid)
            os_cpus = list(c.get("osThreads") or [core_idx])
            is_pref = bool(pref_map.get(core_idx, {}).get("isPreferred", False))
            pct = 18.0 + (22.0 * pos / max(1, len(core_ids)))
            pref_tag = " [CPPC Preferred]" if is_pref else ""
            self._set_progress(
                "Phase2_BinarySearch",
                pct,
                f"Phase 2: Binary searching Core {core_idx} (CPPC {c.get('cppcPerfRank', 0)}{pref_tag})",
            )

            # Capture or reuse checkpointed CO=0 baseline stretch & IPC ratio (median of 3x250us samples)
            cached_ipc = c.get("baselineIpcMilli")
            cached_sppm = c.get("baselineStretchPpm")
            if cached_ipc is not None and float(cached_ipc) > 0.0 and cached_sppm is not None and int(cached_sppm) > 0:
                baseline_ipc = float(cached_ipc)
                baseline_sppm = int(cached_sppm)
            else:
                self.backend.isolate_co(core_idx, 0)
                base_ipcs: List[float] = []
                base_sppms: List[int] = []
                for _ in range(3):
                    base_st = self.backend.stretch(core_idx, window_us=250)
                    if base_st.get("ok"):
                        iv = float(base_st.get("ipcMilli") or 0.0)
                        if iv > 0.0:
                            base_ipcs.append(iv)
                        if base_st.get("stretchPpm"):
                            base_sppms.append(int(base_st["stretchPpm"]))
                baseline_ipc = sorted(base_ipcs)[len(base_ipcs) // 2] if base_ipcs else 0.0
                baseline_sppm = sorted(base_sppms)[len(base_sppms) // 2] if base_sppms else 1_000_000
                if baseline_ipc > 0.0:
                    c["baselineIpcMilli"] = round(baseline_ipc, 2)
                if base_sppms:
                    c["baselineStretchPpm"] = baseline_sppm
                    c["lastStretchPpm"] = baseline_sppm
                self.save_state()

            # CRITICAL: CO offsets are negative, so the highest (least-negative) failed offset
            # is max(failed_set), NOT min(failed_set) — never re-probe at or below worst_fail!
            failed_set = set(int(x) for x in c.get("failedOffsets", []))
            worst_fail: Optional[int] = max(failed_set) if failed_set else None
            crash_ceil_raw = c.get("phase2CrashCeil")
            crash_ceil: Optional[int] = int(crash_ceil_raw) if crash_ceil_raw is not None else None
            if crash_ceil is not None and crash_ceil > self.co_max:
                self._abort_run(
                    "ABORTED_BASELINE_UNSTABLE",
                    "CORE_FREQUENCY_CEILING",
                    f"Core {core_idx} hard-crashed at CO=+{self.co_max} ceiling.",
                )

            eff_min = max(self.co_min, crash_ceil) if crash_ceil is not None else self.co_min
            saved_best_raw = c.get("phase2BestPass")
            best_pass: Optional[int] = None
            if saved_best_raw is not None:
                sb_val = int(saved_best_raw)
                if (worst_fail is None or sb_val > worst_fail) and (crash_ceil is None or sb_val >= crash_ceil):
                    best_pass = sb_val

            def _checkpoint_p2_pass(val: int) -> None:
                c["phase2BestPass"] = int(val)
                self.save_state()

            # If a hard crash raised phase2CrashCeil above any prior best_pass, probe crash_ceil directly
            # instead of restarting from CO=0!
            skip_neg_walk = False
            thermal_hit = False
            if best_pass is None and crash_ceil is not None and crash_ceil < 0:
                if (worst_fail is None or crash_ceil > worst_fail) and crash_ceil not in failed_set:
                    self.check_control_commands()
                    ok_cc, reason_cc = self._probe_isolated_core(
                        "Phase2_BinarySearch", core_idx, os_cpus, crash_ceil, stress_sec, max_t,
                        baseline_ipc=baseline_ipc, baseline_sppm=baseline_sppm,
                    )
                    if ok_cc:
                        best_pass = crash_ceil
                        _checkpoint_p2_pass(best_pass)
                        skip_neg_walk = True
                    else:
                        worst_fail = crash_ceil if worst_fail is None else max(worst_fail, crash_ceil)
                        if reason_cc == "THERMAL_LIMIT":
                            best_pass = 0
                            thermal_hit = True
                            skip_neg_walk = True

            # If Multi-BCLK V/F shift seeding supplied a conservative Phase 2 starting CO, probe it first!
            seed_p2_raw = c.get("phase2SeedCo")
            if best_pass is None and crash_ceil is None and seed_p2_raw is not None:
                seed_p2 = max(eff_min, min(0, int(seed_p2_raw)))
                if seed_p2 < 0 and (worst_fail is None or seed_p2 > worst_fail) and seed_p2 not in failed_set:
                    self.check_control_commands()
                    ok_sd, reason_sd = self._probe_isolated_core(
                        "Phase2_BinarySearch", core_idx, os_cpus, seed_p2, stress_sec, max_t,
                        baseline_ipc=baseline_ipc, baseline_sppm=baseline_sppm,
                    )
                    if ok_sd:
                        best_pass = seed_p2
                        _checkpoint_p2_pass(best_pass)
                    else:
                        worst_fail = seed_p2 if worst_fail is None else max(worst_fail, seed_p2)
                        if reason_sd == "THERMAL_LIMIT":
                            best_pass = 0
                            thermal_hit = True
                            skip_neg_walk = True

            if not skip_neg_walk:
                if self.profile_name == "SelfTest":
                    if best_pass is not None:
                        probe = max(eff_min, best_pass - max(step * 2, 10))
                    elif worst_fail is not None:
                        probe = min(self.co_max, max(eff_min, worst_fail + 4))
                    else:
                        probe = max(eff_min, -10 if (is_pref or int(c.get("cppcPerfRank", 0)) >= 200) else -15)
                    while probe < 0 and probe >= eff_min:
                        self.check_control_commands()
                        if best_pass is not None and probe >= best_pass:
                            break
                        if worst_fail is not None and probe <= worst_fail:
                            break
                        ok, reason = self._probe_isolated_core(
                            "Phase2_BinarySearch", core_idx, os_cpus, probe, stress_sec, max_t,
                            baseline_ipc=baseline_ipc, baseline_sppm=baseline_sppm,
                        )
                        if ok:
                            best_pass = probe
                            _checkpoint_p2_pass(best_pass)
                            if probe <= eff_min:
                                break
                            probe = max(eff_min, probe - max(step * 2, 10))
                        else:
                            worst_fail = probe if worst_fail is None else max(worst_fail, probe)
                            if reason == "THERMAL_LIMIT":
                                if best_pass is None:
                                    best_pass = 0
                                thermal_hit = True
                                break
                            break
                else:
                    # CPPC-aware decelerating negative schedule (-3/-2 for top-2 preferred per CCD,
                    # -5/-3/-2 for non-preferred) resuming cleanly from checkpointed phase2BestPass!
                    current_anchor = best_pass if best_pass is not None else 0
                    while True:
                        self.check_control_commands()
                        next_probe = get_phase2_next_negative_probe(
                            current_anchor,
                            is_preferred=is_pref,
                            co_min=eff_min,
                            profile_name=self.profile_name,
                            bin_step=step,
                        )
                        if next_probe is None:
                            break
                        if worst_fail is not None and next_probe <= worst_fail:
                            break
                        if next_probe < eff_min:
                            break
                        ok, reason = self._probe_isolated_core(
                            "Phase2_BinarySearch", core_idx, os_cpus, next_probe, stress_sec, max_t,
                            baseline_ipc=baseline_ipc, baseline_sppm=baseline_sppm,
                        )
                        if ok:
                            best_pass = next_probe
                            current_anchor = next_probe
                            _checkpoint_p2_pass(best_pass)
                        else:
                            worst_fail = next_probe if worst_fail is None else max(worst_fail, next_probe)
                            if reason == "THERMAL_LIMIT":
                                if best_pass is None:
                                    best_pass = 0
                                thermal_hit = True
                                break
                            break

            # Verify CO=0 if initial negative probe failed (or no negative step could run);
            # never re-probe 0 or co_max if they already hard-crashed on a prior boot or violate crash_ceil!
            if best_pass is None:
                failed_now = set(int(x) for x in c.get("failedOffsets", []))
                ok0 = False
                if 0 not in failed_now and (crash_ceil is None or 0 >= crash_ceil):
                    ok0, _ = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, 0, stress_sec, max_t)
                if ok0:
                    best_pass = 0
                    _checkpoint_p2_pass(best_pass)
                else:
                    ok_pos = False
                    if self.co_max not in failed_now and not any(f >= self.co_max for f in failed_now):
                        ok_pos, _ = self._probe_isolated_core("Phase2_BinarySearch", core_idx, os_cpus, self.co_max, stress_sec, max_t)
                    if ok_pos:
                        best_pass = self.co_max
                        _checkpoint_p2_pass(best_pass)
                    else:
                        self._abort_run(
                            "ABORTED_BASELINE_UNSTABLE",
                            "CORE_FREQUENCY_CEILING",
                            f"Core {core_idx} unstable even at CO=+{self.co_max}.",
                        )

            # Binary refine between max(worst_fail + 1, eff_min) and best_pass (inclusive), honoring phase2CrashCeil!
            if (not thermal_hit) and worst_fail is not None and best_pass > max(worst_fail + step, eff_min):
                lo = max(worst_fail + 1, eff_min)
                hi = best_pass
                while (hi - lo) >= step:
                    self.check_control_commands()
                    raw_mid = (lo + hi) // 2
                    # Floor-snap to step granularity (avoids Python round-half-to-even snapping onto hi)
                    mid = (raw_mid // step) * step
                    if mid <= worst_fail or mid < eff_min:
                        mid = raw_mid
                    if mid >= hi or mid <= worst_fail or mid < eff_min:
                        break
                    ok, ref_reason = self._probe_isolated_core(
                        "Phase2_BinarySearch", core_idx, os_cpus, mid, stress_sec, max_t,
                        baseline_ipc=baseline_ipc, baseline_sppm=baseline_sppm,
                    )
                    if ok:
                        best_pass = mid
                        hi = mid
                        _checkpoint_p2_pass(best_pass)
                    else:
                        worst_fail = mid
                        if ref_reason == "THERMAL_LIMIT":
                            break
                        lo = max(mid + 1, eff_min)

            if crash_ceil is not None and best_pass < crash_ceil:
                best_pass = min(self.co_max, crash_ceil)
            c["phase2BestPass"] = best_pass
            c["roughLimit"] = best_pass
            c["phase2Done"] = True
            self.backend.reset_co()
            self.save_state()

        self._set_progress("Phase3_ClockStretchMap", 40.0, "Phase 3: Ring-0 Warm-Boost Clock-Stretch & Perf Knee Mapping")

    def _probe_isolated_core(
        self, phase: str, core_idx: int, os_cpus: List[int],
        offset: int, stress_sec: float, max_temp_c: float,
        baseline_ipc: float = 0.0, baseline_sppm: int = 1_000_000,
    ) -> Tuple[bool, str]:
        p2_yc = self._phase2_ycruncher_workload()
        self.write_precommit(phase, core_idx, offset, "isolated_probe")
        with self.backend.c0_warm_handoff(os_cpus) as c0_scope:
            self.backend.isolate_co(core_idx, offset)
            r_heavy = self.backend.run_workload(p2_yc, os_cpus, core_idx, stress_sec, max_temp_c, self.watchdog)
            if not r_heavy["passed"]:
                self._record_soft_fail(core_idx, offset, phase, r_heavy)
                self.backend.reset_co()
                self.clear_precommit()
                return False, r_heavy["reason"]
            c0_scope.pause()
            try:
                r_pulse = self.backend.run_workload("mwaitx_pulse", os_cpus, core_idx, max(0.3, stress_sec * 0.5), max_temp_c, self.watchdog)
            finally:
                c0_scope.resume()
            if not r_pulse["passed"]:
                self._record_soft_fail(core_idx, offset, phase, r_pulse)
                self.backend.reset_co()
                self.clear_precommit()
                return False, r_pulse["reason"]
            if offset < 0:
                rel_floor_ppm = min(self.stretch_min_ppm, max(0, int(baseline_sppm) - 3500))
                c0_scope.pause()
                try:
                    st = self.backend.stretch(core_idx, window_us=250)
                    sppm = int(st.get("stretchPpm") or 1_000_000) if st.get("ok") else 1_000_000
                    ipc_milli = float(st.get("ipcMilli") or 0.0) if st.get("ok") else 0.0
                    ipc_drop_pct = (
                        ((baseline_ipc - ipc_milli) / baseline_ipc * 100.0)
                        if (st.get("ok") and baseline_ipc > 0.0 and ipc_milli > 0.0)
                        else 0.0
                    )
                    tripped = bool(st.get("ok")) and (
                        sppm < rel_floor_ppm or (
                            baseline_ipc > 0.0 and ipc_milli > 0.0 and ipc_drop_pct >= 0.8
                        )
                    )
                    # Confirm on a 2nd 250us window so a single transient SMI never falsely aborts Phase 2
                    if tripped:
                        st2 = self.backend.stretch(core_idx, window_us=250)
                        if st2.get("ok"):
                            sppm = int(st2.get("stretchPpm") or 1_000_000)
                            ipc_milli = float(st2.get("ipcMilli") or 0.0)
                            ipc_drop_pct = (
                                ((baseline_ipc - ipc_milli) / baseline_ipc * 100.0)
                                if (baseline_ipc > 0.0 and ipc_milli > 0.0)
                                else 0.0
                            )
                            st = st2
                            tripped = sppm < rel_floor_ppm or (
                                baseline_ipc > 0.0 and ipc_milli > 0.0 and ipc_drop_pct >= 0.8
                            )
                finally:
                    c0_scope.resume()
                if st.get("ok"):
                    c = self.state["cores"][str(core_idx)]
                    c["lastStretchPpm"] = sppm
                    if st.get("effectiveMhz"):
                        c["lastEffectiveMhz"] = round(float(st["effectiveMhz"]), 1)
                    if tripped:
                        self._record_soft_fail(core_idx, offset, phase, {
                            "workload": "ring0_micro_stretch",
                            "reason": "MICRO_STRETCH",
                            "smcaNewErrors": 0,
                            "stretchPpm": sppm,
                            "ipcMilli": ipc_milli,
                            "ipcDropPct": round(ipc_drop_pct, 3),
                        })
                        self.backend.reset_co()
                        self.clear_precommit()
                        return False, "MICRO_STRETCH"
            self.backend.reset_co()
        self.clear_precommit()
        return True, "OK"

    def _record_soft_fail(self, core_idx: int, offset: int, phase: str, res: Dict[str, Any]) -> None:
        c = self.state["cores"][str(core_idx)]
        c["softErrors"] = int(c.get("softErrors", 0)) + 1
        if int(res.get("smcaNewErrors", 0)) > 0:
            c["smcaErrors"] = int(c.get("smcaErrors", 0)) + int(res["smcaNewErrors"])
        if offset not in c.get("failedOffsets", []):
            c.setdefault("failedOffsets", []).append(offset)
        ev_sf: Dict[str, Any] = {
            "timestampUtc": utc_now_iso(),
            "type": "SMCA_ERROR" if res.get("reason") == "SMCA_ERROR" else "SOFT_ERROR",
            "phase": phase,
            "core": core_idx,
            "offset": offset,
            "workload": res.get("workload", ""),
            "reason": res.get("reason", "ERROR"),
        }
        f_sub = str(res.get("failedSubtest") or "").strip()
        if f_sub:
            ev_sf["failedSubtest"] = f_sub
        self.state.setdefault("crashHistory", []).append(ev_sf)

    def _phase3_clock_stretch(self) -> None:
        cores = self.state["cores"]
        bench_sec = max(0.25, float(self.prof["benchSec"]) * 0.5)
        core_ids = sorted(cores.keys(), key=int)

        for pos, cid in enumerate(core_ids):
            c = cores[cid]
            if c.get("phase3Done"):
                continue
            core_idx = int(cid)
            os_cpus = list(c.get("osThreads") or [core_idx])
            rough = int(c.get("roughLimit") if c.get("roughLimit") is not None else 0)
            pct = 40.0 + (12.0 * pos / max(1, len(core_ids)))
            self._set_progress("Phase3_ClockStretchMap", pct, f"Phase 3: Ring-0 Micro-Stretch Map Core {core_idx} (0 -> {rough})")

            curve: List[Dict[str, Any]] = []
            peak_ops = 0.0
            peak_eff_mhz = 0.0
            base_sppm = 1_000_000
            best_no_stretch_co = rough if rough > 0 else 0
            stretch_confirmed = False

            # Sample from 0 down to rough in steps of 5 (plus exact rough);
            # if rough > 0 (core failed stock CO=0 in Phase 2), sample ONLY [rough] so we never touch unstable CO=0!
            if rough > 0:
                points = [rough]
            else:
                points = list(range(0, rough - 1, -5)) if rough < 0 else [0]
                if rough not in points:
                    points.append(rough)

            with self.backend.c0_warm_handoff(os_cpus) as c0_scope:
                for pt_idx, co in enumerate(points):
                    self.check_control_commands()
                    self.backend.isolate_co(core_idx, co)
                    c0_scope.pause()
                    try:
                        b = self.backend.bench(core=core_idx, all_cores=False, duration_sec=bench_sec)
                        # Prefer sustained FMA benchmark clock & stretch sample; only fall back to
                        # standalone stretch() if bench did not return a valid sample.
                        if b.get("stretchValid") or b.get("stretchPpm") is not None:
                            sppm = int(b.get("stretchPpm") or int(float(b.get("stretchRatio") or 1.0) * 1_000_000))
                            eff_mhz = float(b.get("effectiveMhz") or 0.0)
                            rep_mhz = float(b.get("reportedMhz") or 0.0)
                            pk_eff_mhz = float(b.get("peakEffectiveMhz") or eff_mhz)
                        else:
                            st = self.backend.stretch(core=core_idx, window_us=250)
                            sppm = int(st.get("stretchPpm") or int(float(b.get("stretchRatio") or 1.0) * 1_000_000))
                            eff_mhz = float(st.get("effectiveMhz") or b.get("effectiveMhz") or 0.0)
                            rep_mhz = float(st.get("reportedMhz") or b.get("reportedMhz") or 0.0)
                            pk_eff_mhz = eff_mhz
                        ops = float(b.get("scoreOpsPerSec") or 0.0)
                        if ops > peak_ops:
                            peak_ops = ops
                        if eff_mhz > peak_eff_mhz:
                            peak_eff_mhz = eff_mhz
                        if pt_idx == 0:
                            base_sppm = sppm
                            stretched = False
                        else:
                            ops_drop_pct = ((peak_ops - ops) / peak_ops * 100.0) if peak_ops > 0 else 0.0
                            eff_drop_pct = ((peak_eff_mhz - eff_mhz) / peak_eff_mhz * 100.0) if (peak_eff_mhz > 0 and eff_mhz > 0) else 0.0
                            rel_floor_ppm = min(self.stretch_min_ppm, max(0, base_sppm - 3500))
                            # Confirm transient stretch or effectiveMhz dip via Ring-0 stretch():
                            # - Always improve sppm if st_conf is cleaner;
                            # - Recover eff_mhz ONLY upward (never clamp eff_mhz downward to a 2-CCD 5700 MHz ceiling)
                            #   and cap at peak_eff_mhz so a short 250us burst NEVER ratchets peak_eff_mhz above FMA!
                            if ops_drop_pct < 1.5 and (sppm < rel_floor_ppm or eff_drop_pct >= 1.0):
                                st_conf = self.backend.stretch(core=core_idx, window_us=250)
                                if st_conf.get("ok") and st_conf.get("stretchPpm") is not None:
                                    sppm_conf = int(st_conf["stretchPpm"])
                                    eff_conf = float(st_conf.get("effectiveMhz") or 0.0)
                                    if sppm_conf > sppm:
                                        sppm = sppm_conf
                                    if eff_conf > eff_mhz and sppm_conf >= sppm:
                                        eff_mhz = min(peak_eff_mhz, eff_conf) if peak_eff_mhz > 0.0 else eff_conf
                                        eff_drop_pct = ((peak_eff_mhz - eff_mhz) / peak_eff_mhz * 100.0) if (peak_eff_mhz > 0 and eff_mhz > 0) else 0.0
                            stretched = (sppm < rel_floor_ppm) or (ops_drop_pct >= 1.5) or (eff_drop_pct >= 1.0)
                    finally:
                        c0_scope.resume()
                    curve.append({
                        "co": co,
                        "opsPerSec": round(ops, 1),
                        "scoreOpsPerSec": round(ops, 1),
                        "effectiveMhz": round(eff_mhz, 1),
                        "reportedMhz": round(rep_mhz, 1),
                        "peakEffectiveMhz": round(pk_eff_mhz, 1),
                        "stretchPpm": sppm,
                        "stretchRatio": round(sppm / 1_000_000.0, 6),
                        "stretched": stretched,
                    })
                    if stretched:
                        stretch_confirmed = True
                    elif not stretch_confirmed:
                        best_no_stretch_co = co
                        c["lastStretchPpm"] = sppm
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
            failed_set = set(int(x) for x in c.get("failedOffsets", []))

            passed_deep = False
            last_fail_reason = "ERROR"
            if any(f >= self.co_max for f in failed_set) or cand > self.co_max:
                last_fail_reason = "HARD_CRASH_AT_CO_MAX"
                cand = self.co_max + 1
            elif failed_set and cand <= max(failed_set):
                cand = min(self.co_max, max(failed_set) + 2)

            while cand <= self.co_max:
                self.check_control_commands()
                pct = 52.0 + (22.0 * pos / max(1, len(core_ids)))
                self._set_progress("Phase4_DeepIsolated", pct, f"Phase 4: Deep Gauntlet Core {core_idx} @ CO={cand}")
                all_passed = True
                with self.backend.c0_warm_handoff(os_cpus) as c0_scope:
                    self.backend.isolate_co(core_idx, cand)
                    for wname, wdur in gauntlet:
                        self.check_control_commands()
                        self.write_precommit("Phase4_DeepIsolated", core_idx, cand, wname)
                        if wname in ("mwaitx_pulse", "cstate_pulse"):
                            c0_scope.pause()
                            try:
                                res = self.backend.run_workload(wname, os_cpus, core_idx, wdur, max_t, self.watchdog)
                            finally:
                                c0_scope.resume()
                        else:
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
                    self._abort_run(
                        "ABORTED_THERMAL_LIMIT",
                        "THERMAL_LIMIT",
                        f"Thermal cap ({max_t:.1f}C) exceeded on Core {core_idx} in Phase 4.",
                    )
                if cand >= self.co_max:
                    break
                cand = min(self.co_max, cand + 2)

            if not passed_deep:
                self._abort_run(
                    "ABORTED_BASELINE_UNSTABLE",
                    "CORE_FREQUENCY_CEILING",
                    f"Core {core_idx} failed deep gauntlet even at CO=+{self.co_max} ({last_fail_reason}).",
                )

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

        def _sync_p5_limits() -> None:
            for cid_s, c_obj in cores.items():
                c_obj["combinedLimit"] = co_map[int(cid_s)]

        def _backoff_p5_single_core(target_core: int, fail_res: Dict[str, Any], step: int = 2) -> None:
            failed_off = co_map[target_core]
            self._record_soft_fail(target_core, failed_off, "Phase5_CombinedValidation", fail_res)
            new_v = min(self.co_max, failed_off + step)
            co_map[target_core] = new_v
            cores[str(target_core)]["combinedLimit"] = new_v
            self.log(
                f"Phase 5 isolated Core {target_core} failure ({fail_res.get('reason', 'ERROR')}) -> "
                f"backed off ONLY Core {target_core} ({failed_off} -> {new_v}); other {len(co_map) - 1} cores preserved."
            )
            self.save_state()

        def _backoff_p5_group(target_cores: Sequence[int], workload_name: str, reason: str, step: int = 2, failed_subtest: str = "") -> None:
            grp = [int(k) for k in target_cores if int(k) in co_map]
            if not grp:
                grp = sorted(co_map.keys())
            min_v = min(co_map[k] for k in grp)
            grp_fp = format_co_map_fingerprint(co_map)
            ev_grp: Dict[str, Any] = {
                "timestampUtc": utc_now_iso(),
                "type": "SMCA_ERROR" if reason == "SMCA_ERROR" else "SOFT_ERROR",
                "phase": "Phase5_CombinedValidation",
                "core": None,
                "offset": min_v,
                "workload": workload_name,
                "reason": reason,
                "subsetCores": list(grp) if len(grp) < len(co_map) else None,
            }
            if failed_subtest:
                ev_grp["failedSubtest"] = failed_subtest
            if grp_fp:
                ev_grp["coFingerprint"] = grp_fp
            self.state.setdefault("crashHistory", []).append(ev_grp)
            # Back off ONLY cores sitting at the deepest min_v tier (never double-penalize already-isolated cores at min_v+2!)
            for k in grp:
                if co_map[k] == min_v:
                    co_map[k] = min(self.co_max, co_map[k] + step)
                    cores[str(k)]["combinedLimit"] = co_map[k]
            self.save_state()

        # Resolve any pending post-hard-crash bisect before entering Phase 5 attempts!
        pending = self.state.get("pendingBisect")
        if isinstance(pending, dict) and pending.get("phase") == "Phase5_CombinedValidation":
            pb_map_raw = pending.get("coMap") if isinstance(pending.get("coMap"), dict) else {}
            for cid_s in cores:
                idx_p = int(cid_s)
                if cid_s in pb_map_raw:
                    co_map[idx_p] = int(pb_map_raw[cid_s])
                elif idx_p in pb_map_raw:
                    co_map[idx_p] = int(pb_map_raw[idx_p])
            pb_cands = [int(x) for x in (pending.get("candidates") or sorted(co_map.keys())) if int(x) in co_map]
            pb_wl = str(pending.get("workload") or "combined_all_core")
            pb_narrow = bool(pending.get("narrowedFromCrash", False))
            bres = self._bisect_failing_core(
                phase="Phase5_CombinedValidation",
                candidates=pb_cands,
                co_map=co_map,
                failed_workload=pb_wl,
                max_t=max_t,
                cs_spec="",
                narrowed_initial=pb_narrow,
            )
            self.state.pop("pendingBisect", None)
            if bres.get("reason") == "THERMAL_LIMIT":
                self._abort_run(
                    "ABORTED_THERMAL_LIMIT",
                    "THERMAL_LIMIT",
                    f"Thermal cap ({max_t:.1f}C) exceeded during Phase 5 bisect.",
                )
            culprit = bres.get("culpritCore")
            narrowed = bres.get("narrowedCores") or []
            if culprit is not None and int(culprit) in co_map:
                c_idx_pb = int(culprit)
                pb_failed_off = co_map[c_idx_pb]
                self._mark_bisect_resolved_crashes("Phase5_CombinedValidation", c_idx_pb)
                _backoff_p5_single_core(c_idx_pb, bres.get("res") or {"workload": pb_wl, "reason": "HARD_CRASH_BISECT"}, step=2)
                if pb_failed_off >= self.co_max:
                    self.state["phase5Exhausted"] = True
            elif narrowed:
                _backoff_p5_group(narrowed, pb_wl, "HARD_CRASH_BISECT_SUBSET", step=2)
            else:
                # True all-core shared-rail crash (neither CCD0 nor CCD1 failed alone) -> back off deepest tier +2
                min_v = min(co_map.values())
                for k in co_map:
                    if co_map[k] == min_v:
                        co_map[k] = min(self.co_max, co_map[k] + 2)
                _sync_p5_limits()
                self.save_state()

        combined_tests = [
            ("ycruncher_kizuna", comb_sec),
            ("mprime_blend", comb_sec),
            ("cliff_drop", max(0.4, comb_sec * 0.4)),
        ]

        # Build CCD0 vs CCD1 subsets (or two halves on >=4C Single-CCD)
        ccd_groups = self._ccd_core_groups()
        if len(ccd_groups) >= 2:
            # Order highest-CPPC CCD first (CCD1 before CCD0 on 9950X3D)
            def _ccd_rank(grp: List[int]) -> Tuple[int, int]:
                return (-max(int((cores.get(str(c)) or {}).get("cppcPerfRank", 0)) for c in grp), grp[0])
            p5_subsets = sorted(ccd_groups, key=_ccd_rank)
        elif len(co_map) >= 4:
            all_sorted = sorted(co_map.keys())
            mid_s = len(all_sorted) // 2
            p5_subsets = [all_sorted[:mid_s], all_sorted[mid_s:]]
        else:
            p5_subsets = []

        sub_sec = 0.2 if self.profile_name == "SelfTest" else max(10.0, min(35.0, comb_sec * 0.25))
        rot_sec = 0.15 if self.profile_name == "SelfTest" else max(8.0, min(30.0, comb_sec * 0.15))

        combined_passed = bool(self.state.get("phase5CombinedDone")) and (not self.state.get("phase5Exhausted"))
        last_comb_reason = "HARD_CRASH_AT_CO_MAX" if self.state.get("phase5Exhausted") else "ERROR"
        max_comb_attempts = 0 if (combined_passed or self.state.get("phase5Exhausted")) else max(24, len(cores) * 3)
        raw_ks = self.state.get("phase5KillerStage")
        killer_stage: Optional[str] = str(raw_ks) if raw_ks in ("all_core", "ccd_subset", "rotate") else None
        raw_kc = self.state.get("phase5KillerCore")
        killer_core: Optional[int] = int(raw_kc) if (raw_kc is not None and int(raw_kc) in co_map) else None
        raw_ksub = self.state.get("phase5KillerSubset")
        killer_subset: Optional[List[int]] = (
            [int(x) for x in raw_ksub if int(x) in co_map]
            if isinstance(raw_ksub, list) and raw_ksub
            else None
        )

        for _attempt in range(max_comb_attempts):
            self.check_control_commands()

            base_stages = ["all_core"] + (["ccd_subset"] if p5_subsets else []) + (["rotate"] if len(co_map) > 1 else [])
            if killer_stage in base_stages:
                stage_order = [killer_stage] + [s for s in base_stages if s != killer_stage]
            else:
                stage_order = base_stages

            min_co_p5 = min(co_map.values()) if co_map else None
            p5_fp = format_co_map_fingerprint(co_map)
            self.backend.set_co_map(co_map)

            failed_res: Optional[Dict[str, Any]] = None
            failed_stage_name = "all_core"
            failed_scope_cores: List[int] = sorted(co_map.keys())
            failed_direct_core: Optional[int] = None

            for stage in stage_order:
                self.check_control_commands()
                if stage == "all_core":
                    self._set_progress("Phase5_CombinedValidation", 78.0, "Phase 5: Combined All-Core + Synchronized Cliff-Drop Sweep")
                    for wname, wdur in combined_tests:
                        self.check_control_commands()
                        self.write_precommit(
                            "Phase5_CombinedValidation",
                            None,
                            min_co_p5,
                            "combined_all_core",
                            {"coMap": co_map, "coFingerprint": p5_fp, "bisectWorkload": wname},
                        )
                        res = self.backend.run_workload(wname, [], -1, wdur, max_t, self.watchdog)
                        if not res["passed"]:
                            failed_res = res
                            failed_stage_name = "all_core"
                            failed_scope_cores = sorted(co_map.keys())
                            break
                    self.clear_precommit()
                elif stage == "ccd_subset":
                    ordered_subs = list(p5_subsets)
                    if killer_subset in ordered_subs:
                        ordered_subs = [killer_subset] + [s for s in ordered_subs if s != killer_subset]
                    for sub in ordered_subs:
                        self.check_control_commands()
                        sub_tag = ",".join(str(x) for x in sub)
                        ccd_lbl = f"CCD{cores[str(sub[0])].get('ccd', 0)}" if len(ccd_groups) >= 2 else f"Subset[{sub_tag}]"
                        self._set_progress(
                            "Phase5_CombinedValidation",
                            79.5,
                            f"Phase 5: {ccd_lbl} Subset Sweep ({sub_tag}) — All {len(co_map)} COs Active",
                        )
                        self.write_precommit(
                            "Phase5_CombinedValidation",
                            None,
                            min(co_map[k] for k in sub),
                            "subset_ycruncher_kizuna",
                            {
                                "coMap": co_map,
                                "coFingerprint": f"{p5_fp}|sub={sub_tag}",
                                "subsetCores": list(sub),
                                "bisectWorkload": "subset_ycruncher_kizuna",
                            },
                        )
                        sub_cpus = self._os_cpus_for_cores(sub)
                        res = self.backend.run_workload("subset_ycruncher_kizuna", sub_cpus, -1, sub_sec, max_t, self.watchdog)
                        self.clear_precommit()
                        if not res["passed"]:
                            failed_res = res
                            failed_stage_name = "ccd_subset"
                            failed_scope_cores = list(sub)
                            killer_subset = list(sub)
                            break
                elif stage == "rotate":
                    rot_order = sorted(co_map.keys(), key=lambda idx_k: (-int((cores.get(str(idx_k)) or {}).get("cppcPerfRank", 0)), idx_k))
                    if killer_core in rot_order:
                        rot_order = [killer_core] + [k for k in rot_order if k != killer_core]
                    for rpos, k in enumerate(rot_order):
                        self.check_control_commands()
                        self._set_progress(
                            "Phase5_CombinedValidation",
                            80.5 + (1.5 * rpos / max(1, len(rot_order))),
                            f"Phase 5: Per-Core Rotation Core {k} ({rpos + 1}/{len(rot_order)}, All {len(co_map)} COs Active)",
                        )
                        self.write_precommit(
                            "Phase5_CombinedValidation",
                            k,
                            co_map[k],
                            "combined_rotate",
                            {"coMap": co_map, "coFingerprint": f"{p5_fp}|rot={k}"},
                        )
                        os_cpus_k = self._os_cpus_for_cores([k])
                        res = self.backend.run_workload("mprime_sse_huge", os_cpus_k, k, rot_sec, max_t, self.watchdog)
                        self.clear_precommit()
                        if not res["passed"]:
                            failed_res = res
                            failed_stage_name = "rotate"
                            failed_scope_cores = [k]
                            failed_direct_core = k
                            break

                if failed_res is not None:
                    break

            if failed_res is None:
                combined_passed = True
                break

            last_comb_reason = str(failed_res.get("reason") or "ERROR")
            if last_comb_reason == "THERMAL_LIMIT":
                self._abort_run(
                    "ABORTED_THERMAL_LIMIT",
                    "THERMAL_LIMIT",
                    f"Thermal cap ({max_t:.1f}C) exceeded during Phase 5 Combined Validation.",
                )

            killer_stage = failed_stage_name
            self.state["phase5KillerStage"] = killer_stage
            if killer_subset is not None:
                self.state["phase5KillerSubset"] = list(killer_subset)
            prev_all_max_p5 = all(v >= self.co_max for v in co_map.values())
            hit_core_ceiling_p5 = False
            hint = failed_res.get("failingCoreHint")
            if hint is None and failed_direct_core is not None:
                hint = failed_direct_core

            if hint is not None and int(hint) in co_map:
                h_idx = int(hint)
                killer_core = h_idx
                self.state["phase5KillerCore"] = h_idx
                hit_core_ceiling_p5 = (co_map[h_idx] >= self.co_max)
                _backoff_p5_single_core(h_idx, failed_res, step=2)
            else:
                # Narrow starting candidate pool using SMCA/mprime attributedCores / attributedCcd or failed subset
                init_cands = list(failed_scope_cores)
                attr_cores = [int(x) for x in (failed_res.get("attributedCores") or []) if int(x) in co_map]
                attr_ccd = failed_res.get("attributedCcd")
                narrowed_init = (failed_stage_name == "ccd_subset")
                if len(attr_cores) >= 1 and len(attr_cores) < len(init_cands):
                    init_cands = sorted(attr_cores)
                    narrowed_init = True
                elif attr_ccd is not None:
                    ccd_cands = [k for k in init_cands if int(cores[str(k)].get("ccd", 0)) == int(attr_ccd)]
                    if ccd_cands and len(ccd_cands) < len(init_cands):
                        init_cands = ccd_cands
                        narrowed_init = True

                f_sub_p5 = str(failed_res.get("failedSubtest") or "").strip()
                bres = self._bisect_failing_core(
                    phase="Phase5_CombinedValidation",
                    candidates=init_cands,
                    co_map=co_map,
                    failed_workload=str(failed_res.get("workload") or "combined_all_core"),
                    max_t=max_t,
                    cs_spec="",
                    narrowed_initial=narrowed_init,
                    failed_subtest=f_sub_p5,
                )
                if bres.get("reason") == "THERMAL_LIMIT":
                    self._abort_run(
                        "ABORTED_THERMAL_LIMIT",
                        "THERMAL_LIMIT",
                        f"Thermal cap ({max_t:.1f}C) exceeded during Phase 5 bisect.",
                    )
                culprit = bres.get("culpritCore")
                narrowed = bres.get("narrowedCores") or []
                if culprit is not None and int(culprit) in co_map:
                    c_idx_p5 = int(culprit)
                    killer_core = c_idx_p5
                    self.state["phase5KillerCore"] = c_idx_p5
                    hit_core_ceiling_p5 = (co_map[c_idx_p5] >= self.co_max)
                    _backoff_p5_single_core(c_idx_p5, failed_res, step=2)
                elif narrowed:
                    hit_core_ceiling_p5 = all(co_map[int(k)] >= self.co_max for k in narrowed if int(k) in co_map)
                    _backoff_p5_group(narrowed, str(failed_res.get("workload") or "combined_all_core"), last_comb_reason, step=2, failed_subtest=f_sub_p5)
                else:
                    _backoff_p5_group(sorted(co_map.keys()), str(failed_res.get("workload") or "combined_all_core"), last_comb_reason, step=2, failed_subtest=f_sub_p5)

            if prev_all_max_p5 or hit_core_ceiling_p5:
                break

        if not combined_passed:
            self._abort_run(
                "ABORTED_BASELINE_UNSTABLE",
                "COMBINED_INSTABILITY",
                f"Combined all-core validation failed to stabilize ({last_comb_reason}).",
            )

        self.state["phase5CombinedDone"] = True
        self.state.pop("phase5KillerStage", None)
        self.state.pop("phase5KillerCore", None)
        self.state.pop("phase5KillerSubset", None)
        _sync_p5_limits()
        self.save_state()

        # Zen 5 Automated Curve Shaper Polish:
        # Band 0 (Med Freq) + Band 1 (High Freq) + Band 2 (Max Freq), Low Temp always 0.
        # Runs strictly on top of buffered finalRecommendedCo (matching Phase 6 & BIOS) so
        # Dual-CCD -40 Med-Freq headroom is computed against real final COs (e.g. -34, NOT -36)!
        cs = self.state["curveShaper"]
        if cs.get("supported") and not cs.get("done"):
            self._set_progress("Phase5_CombinedValidation", 83.0, "Phase 5b: Zen 5 Curve Shaper (Med/High/Max Freq Polish)")
            buf_cs = int(self.state.get("safetyBufferCo", self.prof["safetyBufferCo"]))
            cs_co_map: Dict[int, int] = {}
            for cid_s in cores:
                idx_c = int(cid_s)
                comb_v = int(co_map[idx_c])
                cs_co_map[idx_c] = min(0, comb_v + buf_cs) if comb_v <= 0 else min(self.co_max, comb_v + buf_cs)

            self.backend.reset_cs()
            self.backend.set_co_map(cs_co_map)
            cs_sec = float(self.prof["csProbeSec"])
            med_cliff_sec = 0.2 if self.profile_name == "SelfTest" else min(8.0, max(4.0, cs_sec * 0.2))

            hw = self.state.get("hardware") or {}
            pbo_env = self.state.get("pboEnvelope") or {}
            ccds = int(hw.get("ccds") or (2 if len(cores) > 8 else 1))
            fmax_mhz = int(pbo_env.get("fmaxMhz") or hw.get("initialFmaxMhz") or 0)
            buf_meta = resolve_recommended_safety_buffer(
                base_buffer=int(self.prof["safetyBufferCo"]),
                profile_name="Standard",  # check hardware +200 MHz dual-CCD status regardless of SelfTest
                cpu_name=str(hw.get("cpuName", "")),
                ccds=ccds,
                physical_cores=len(cores),
                fmax_mhz=fmax_mhz,
                is_x3d=bool(hw.get("isX3d", False)),
                arch_gen=str(hw.get("archGeneration", "Zen5")),
            )
            is_pbo200_dual_ccd = bool(buf_meta["isDualCcd"] and buf_meta["isPbo200Boost"])
            pref_map = get_ccd_preferred_cores(cores, top_per_ccd=2)
            pref_set = {idx for idx, info in pref_map.items() if info.get("isPreferred")}

            caps = compute_curve_shaper_caps(
                cores=cores,
                co_map=cs_co_map,
                safety_buffer=buf_cs,
                ccds=ccds,
                is_pbo200_dual_ccd=is_pbo200_dual_ccd,
                preferred_cores=pref_set,
                crash_history=self.state.get("crashHistory", []),
                is_pbo_boost_active=bool(buf_meta["isPbo200Boost"]),
            )
            cap_med = int(caps["headroomCapMed"])
            cap_high = int(caps["headroomCapHigh"])
            cap_max = int(caps["headroomCapMax"])
            any_band_probed = False

            # Pick highest-CPPC boost core (CCD1 on Dual-CCD X3D!) + Core 0 for Max-freq transient probe
            ranked_ids = sorted(cores.keys(), key=lambda k: (-int(cores[k].get("cppcPerfRank", 0)), int(k)))
            max_probe_cores = [int(ranked_ids[0])]
            if 0 not in max_probe_cores:
                max_probe_cores.append(0)

            # Band 0: Medium Frequency (y-cruncher + short cliff_drop transition check)
            med_raw = 0
            if cap_med <= -6:
                for val in (-3, -6, -9, -12):
                    if val < cap_med:
                        break
                    self.check_control_commands()
                    any_band_probed = True
                    spec = f"med:0,{val},{val}"
                    self.write_precommit(
                        "Phase5_CombinedValidation", None, val, "curve_shaper_med",
                        {"curveShaperTier": "med", "coMap": cs_co_map},
                    )
                    self.backend.set_cs(spec)
                    r = self.backend.run_workload("ycruncher_kizuna", [], -1, cs_sec, max_t, self.watchdog)
                    if r["passed"]:
                        r_cliff = self.backend.run_workload("cliff_drop", [], -1, med_cliff_sec, max_t, self.watchdog)
                        if not r_cliff["passed"]:
                            r = r_cliff
                    self.clear_precommit()
                    if r["passed"]:
                        med_raw = val
                    else:
                        break
            med_final = min(0, med_raw + 3) if med_raw < 0 else 0
            # Persist verified Band 0 before probing Band 1/2 so a High/Max hard crash never erases Med!
            cs["medFreqRaw"] = med_raw
            cs["medFreqFinal"] = med_final
            if med_final < 0:
                cs["probeVerified"] = True
                cs["tuned"] = True
                cs["spec"] = f"med:0,{med_final},{med_final}"
                self.save_state()
            self.backend.reset_cs()

            # Band 1: High Frequency (clamped by per-core ceiling invariant, stacked on locked Med)
            hi_raw = 0
            if cap_high <= -6:
                for val in (-3, -6, -9, -12, -15):
                    if val < cap_high:
                        break
                    self.check_control_commands()
                    any_band_probed = True
                    parts = ([f"med:0,{med_final},{med_final}"] if med_final < 0 else []) + [f"high:0,{val},{val}"]
                    spec = ";".join(parts)
                    self.write_precommit(
                        "Phase5_CombinedValidation", None, val, "curve_shaper_high",
                        {"curveShaperTier": "high", "coMap": cs_co_map, "medFreqRaw": med_raw, "medFreqFinal": med_final},
                    )
                    self.backend.set_cs(spec)
                    r = self.backend.run_workload("ycruncher_kizuna", [], -1, cs_sec, max_t, self.watchdog)
                    self.clear_precommit()
                    if r["passed"]:
                        hi_raw = val
                    else:
                        break
            hi_final = min(0, hi_raw + 3) if hi_raw < 0 else 0
            self.backend.reset_cs()

            # Band 2: Max Frequency (clamped by per-core ceiling invariant & +200 MHz dual-CCD boost ceiling)
            mx_raw = 0
            if cap_max <= -6:
                for val in (-3, -6, -9, -12):
                    if val < cap_max:
                        break
                    self.check_control_commands()
                    any_band_probed = True
                    parts = []
                    if med_final < 0:
                        parts.append(f"med:0,{med_final},{med_final}")
                    if hi_final < 0:
                        parts.append(f"high:0,{hi_final},{hi_final}")
                    parts.append(f"max:0,{val},{val}")
                    spec = ";".join(parts)
                    self.write_precommit(
                        "Phase5_CombinedValidation", None, val, "curve_shaper_max",
                        {"curveShaperTier": "max", "coMap": cs_co_map, "medFreqRaw": med_raw, "medFreqFinal": med_final},
                    )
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
            if med_final < 0:
                spec_parts.append(f"med:0,{med_final},{med_final}")
            if hi_final < 0:
                spec_parts.append(f"high:0,{hi_final},{hi_final}")
            if mx_final < 0:
                spec_parts.append(f"max:0,{mx_final},{mx_final}")
            final_spec = ";".join(spec_parts)

            if final_spec:
                skip_reason = ""
            elif not any_band_probed:
                lim_tag = f", limitingCore=C{caps['limitingCore']}" if caps["limitingCore"] is not None else ""
                skip_reason = (
                    f"Skipped probing — zero headroom after per-core/floor caps "
                    f"(Med={cap_med}, High={cap_high}, Max={cap_max}{lim_tag})"
                )
            else:
                skip_reason = (
                    f"Probed bands yielded 0 after +3 safety backoff "
                    f"(MedRaw={med_raw}, HighRaw={hi_raw}, MaxRaw={mx_raw})"
                )

            cs.update({
                "probeVerified": bool(any_band_probed),
                "done": True,
                "tuned": bool(final_spec),
                "skippedReason": skip_reason,
                "spec": final_spec,
                "medFreqRaw": med_raw,
                "medFreqFinal": med_final,
                "headroomCapMed": cap_med,
                "headroomCapHigh": cap_high,
                "headroomCapMax": cap_max,
                "headroomCapHighMax": int(caps["headroomCapHighMax"]),
                "limitingCore": caps["limitingCore"],
                "highFreqRaw": hi_raw,
                "highFreqFinal": hi_final,
                "maxFreqRaw": mx_raw,
                "maxFreqFinal": mx_final,
            })
            self.backend.reset_cs()
            if final_spec:
                self.backend.set_cs(final_spec)
            self.save_state()

        self._set_progress("Phase6_LongSoak", 86.0, "Phase 6: Thermal Cycling + MWAITX Pulse Stability Soak")

    def _phase6_soak(self) -> None:
        buf = int(self.state.get("safetyBufferCo", 2))
        cores = self.state["cores"]
        soak = self.state.setdefault("soak", {"cleanSecondsElapsed": 0.0, "adjustments": 0, "done": False})
        preserve_soak_floor = bool(soak.get("initialized")) or int(soak.get("adjustments", 0)) > 0
        co_map: Dict[int, int] = {}
        for cid, c in cores.items():
            idx = int(cid)
            comb = int(c.get("combinedLimit") if c.get("combinedLimit") is not None else 0)
            # Never push a stock-stable (<= 0) core into positive overvolt (+1..+3) when adding safety margin!
            init_fin = min(0, comb + buf) if comb <= 0 else min(self.co_max, comb + buf)
            existing_fin = c.get("finalRecommendedCo")
            if existing_fin is None:
                existing_fin = c.get("discoveredFinalCo")
            if preserve_soak_floor and existing_fin is not None:
                fin = min(self.co_max, max(int(existing_fin), init_fin))
            else:
                fin = init_fin
            c["discoveredFinalCo"] = fin
            c["finalRecommendedCo"] = fin
            co_map[idx] = fin
        soak["initialized"] = True

        target_sec = float(self.prof["soakTotalSec"])
        elapsed = float(soak.get("cleanSecondsElapsed", 0.0))
        max_t = self._effective_max_temp()
        cs_spec = self.state.get("curveShaper", {}).get("spec", "")
        core_order = sorted(co_map.keys())
        max_soak_adjustments = max(16, len(core_order) * 4)

        def _sync_p6_map_to_state() -> None:
            for cid_s, c_obj in cores.items():
                new_v = co_map[int(cid_s)]
                self._sync_core_combined_floor(c_obj, new_v, buf)
                c_obj["discoveredFinalCo"] = new_v
                c_obj["finalRecommendedCo"] = new_v

        # Resolve any pending post-hard-crash bisect before resuming soak blocks!
        pending_p6 = self.state.get("pendingBisect")
        if isinstance(pending_p6, dict) and pending_p6.get("phase") == "Phase6_LongSoak":
            pb_map_raw = pending_p6.get("coMap") if isinstance(pending_p6.get("coMap"), dict) else {}
            for cid_s in cores:
                idx_p = int(cid_s)
                if cid_s in pb_map_raw:
                    co_map[idx_p] = max(co_map[idx_p], int(pb_map_raw[cid_s]))
                elif idx_p in pb_map_raw:
                    co_map[idx_p] = max(co_map[idx_p], int(pb_map_raw[idx_p]))
            pb_cands = [int(x) for x in (pending_p6.get("candidates") or sorted(co_map.keys())) if int(x) in co_map]
            pb_wl = str(pending_p6.get("workload") or "soak_block")
            pb_cs = str(pending_p6.get("csSpec") or cs_spec)
            pb_narrow = bool(pending_p6.get("narrowedFromCrash", False))
            bres6 = self._bisect_failing_core(
                phase="Phase6_LongSoak",
                candidates=pb_cands,
                co_map=co_map,
                failed_workload=pb_wl,
                max_t=max_t,
                cs_spec=pb_cs,
                narrowed_initial=pb_narrow,
            )
            self.state.pop("pendingBisect", None)
            if bres6.get("reason") == "THERMAL_LIMIT":
                self._abort_run(
                    "ABORTED_THERMAL_LIMIT",
                    "THERMAL_LIMIT",
                    f"Thermal cap ({max_t:.1f}C) exceeded during Phase 6 bisect.",
                )
            prev_all_max_pb = all(v >= self.co_max for v in co_map.values())
            hit_core_ceiling_pb = False
            soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
            culprit6 = bres6.get("culpritCore")
            narrowed6 = bres6.get("narrowedCores") or []
            if culprit6 is not None and int(culprit6) in co_map:
                c_idx6 = int(culprit6)
                failed_off6 = co_map[c_idx6]
                hit_core_ceiling_pb = (failed_off6 >= self.co_max)
                self._mark_bisect_resolved_crashes("Phase6_LongSoak", c_idx6)
                self._record_soft_fail(c_idx6, failed_off6, "Phase6_LongSoak", bres6.get("res") or {"workload": pb_wl, "reason": "HARD_CRASH_BISECT"})
                co_map[c_idx6] = min(self.co_max, failed_off6 + 1)
                self.log(f"Phase 6 bisect isolated Core {c_idx6} ({failed_off6} -> {co_map[c_idx6]}); other {len(co_map) - 1} cores preserved.")
            elif narrowed6:
                hit_core_ceiling_pb = all(co_map[int(k)] >= self.co_max for k in narrowed6 if int(k) in co_map)
                for k in narrowed6:
                    if int(k) in co_map:
                        co_map[int(k)] = min(self.co_max, co_map[int(k)] + 1)
                self.log(f"Phase 6 bisect narrowed failure to subset {narrowed6}; backed off +1 on subset only.")
            else:
                for k in co_map:
                    co_map[k] = min(self.co_max, co_map[k] + 1)
                self.log("Phase 6 bisect did not isolate a single core (shared-rail failure); backed off all cores +1.")
            _sync_p6_map_to_state()
            elapsed = 0.0
            soak["cleanSecondsElapsed"] = 0.0
            self.save_state()
            if prev_all_max_pb or hit_core_ceiling_pb or int(soak["adjustments"]) >= max_soak_adjustments:
                soak["exhausted"] = True

        if soak.get("exhausted"):
            self._abort_run(
                "ABORTED_BASELINE_UNSTABLE",
                "SOAK_INSTABILITY",
                f"Phase 6 soak exhausted CO ceiling (+{self.co_max}) after repeated hard crashes.",
            )

        ccd_groups_p6 = self._ccd_core_groups()
        if len(ccd_groups_p6) >= 2:
            soak_subsets = sorted(
                ccd_groups_p6,
                key=lambda g: (-max(int((cores.get(str(c)) or {}).get("cppcPerfRank", 0)) for c in g), g[0]),
            )
        elif len(core_order) >= 4:
            mid6 = len(core_order) // 2
            soak_subsets = [core_order[:mid6], core_order[mid6:]]
        else:
            soak_subsets = []

        applied_co_map: Optional[Dict[int, int]] = None
        applied_cs_spec: Optional[str] = None
        block_cap = float(
            self.prof.get("soakBlockSec")
            or (0.3 if self.profile_name == "SelfTest" else (20.0 if self.profile_name == "Express" else (45.0 if self.profile_name == "Standard" else 60.0)))
        )

        while elapsed < target_sec:
            self.check_control_commands()
            pct = 86.0 + (10.0 * min(1.0, elapsed / max(0.1, target_sec)))
            cycle_idx = int(soak.get("cycleIdx", 0))
            pulse_core = core_order[cycle_idx % len(core_order)] if core_order else 0
            mode = cycle_idx % 4
            if mode == 1 and not soak_subsets:
                mode = 0

            cs_spec = self.state.get("curveShaper", {}).get("spec", "")
            # Apply SMU CO map & Curve Shaper ONLY on entry or after a backoff (zero redundant 3.8 GHz soft-clamps!)
            if applied_co_map != co_map:
                self.backend.set_co_map(co_map)
                applied_co_map = dict(co_map)
            if applied_cs_spec != cs_spec:
                if cs_spec:
                    self.backend.set_cs(cs_spec)
                else:
                    self.backend.reset_cs()
                applied_cs_spec = cs_spec

            block = min(block_cap, max(0.25, target_sec - elapsed))
            t0 = time.monotonic()
            min_co_p6 = min(co_map.values()) if co_map else None
            p6_fp = format_co_map_fingerprint(co_map, cs_spec=cs_spec)
            os_cpus_p = self._os_cpus_for_cores([pulse_core]) if str(pulse_core) in cores else [pulse_core]

            failed_sub_p6: Optional[List[int]] = None
            direct_fail_core_p6: Optional[int] = None

            if mode == 0:
                self._set_progress("Phase6_LongSoak", pct, f"Phase 6: Soak All-Core + MWAITX Pulse C{pulse_core} ({elapsed:.0f}s/{target_sec:.0f}s)")
                self.write_precommit(
                    "Phase6_LongSoak",
                    None,
                    min_co_p6,
                    "soak_block",
                    {"coMap": co_map, "coFingerprint": p6_fp, "csSpec": cs_spec, "pulseCore": pulse_core, "bisectWorkload": "ycruncher_kagari"},
                )
                r1 = self.backend.run_workload("ycruncher_kagari", [], -1, block * 0.5, max_t, self.watchdog)
                if r1["passed"]:
                    self.write_precommit(
                        "Phase6_LongSoak",
                        pulse_core,
                        co_map[pulse_core],
                        "soak_mwaitx_pulse",
                        {"coMap": co_map, "coFingerprint": f"{p6_fp}|pulse={pulse_core}", "csSpec": cs_spec, "pulseCore": pulse_core},
                    )
                    r2 = self.backend.run_workload("mwaitx_pulse", os_cpus_p, pulse_core, block * 0.5, max_t, self.watchdog)
                    if not r2["passed"]:
                        direct_fail_core_p6 = pulse_core
                else:
                    r2 = {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
            elif mode == 1:
                sub_p6 = soak_subsets[(cycle_idx // 4) % len(soak_subsets)]
                sub_tag6 = ",".join(str(x) for x in sub_p6)
                ccd_lbl6 = f"CCD{cores[str(sub_p6[0])].get('ccd', 0)}" if len(ccd_groups_p6) >= 2 else f"Subset[{sub_tag6}]"
                self._set_progress("Phase6_LongSoak", pct, f"Phase 6: Soak {ccd_lbl6} AVX-512 + Pulse C{pulse_core} ({elapsed:.0f}s/{target_sec:.0f}s)")
                self.write_precommit(
                    "Phase6_LongSoak",
                    None,
                    min(co_map[k] for k in sub_p6),
                    "subset_ycruncher_kizuna",
                    {
                        "coMap": co_map,
                        "coFingerprint": f"{p6_fp}|sub={sub_tag6}",
                        "csSpec": cs_spec,
                        "subsetCores": list(sub_p6),
                        "bisectWorkload": "subset_ycruncher_kizuna",
                    },
                )
                r1 = self.backend.run_workload("subset_ycruncher_kizuna", self._os_cpus_for_cores(sub_p6), -1, block * 0.5, max_t, self.watchdog)
                if not r1["passed"]:
                    failed_sub_p6 = list(sub_p6)
                    r2 = {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
                else:
                    self.write_precommit(
                        "Phase6_LongSoak",
                        pulse_core,
                        co_map[pulse_core],
                        "soak_mwaitx_pulse",
                        {"coMap": co_map, "coFingerprint": f"{p6_fp}|pulse={pulse_core}", "csSpec": cs_spec, "pulseCore": pulse_core},
                    )
                    r2 = self.backend.run_workload("mwaitx_pulse", os_cpus_p, pulse_core, block * 0.5, max_t, self.watchdog)
                    if not r2["passed"]:
                        direct_fail_core_p6 = pulse_core
            elif mode == 2:
                self._set_progress("Phase6_LongSoak", pct, f"Phase 6: Soak All-Core Prime95 + Pulse C{pulse_core} ({elapsed:.0f}s/{target_sec:.0f}s)")
                self.write_precommit(
                    "Phase6_LongSoak",
                    None,
                    min_co_p6,
                    "soak_mprime_blend",
                    {"coMap": co_map, "coFingerprint": f"{p6_fp}|mprime", "csSpec": cs_spec, "pulseCore": pulse_core, "bisectWorkload": "mprime_blend"},
                )
                r1 = self.backend.run_workload("mprime_blend", [], -1, block * 0.5, max_t, self.watchdog)
                if r1["passed"]:
                    self.write_precommit(
                        "Phase6_LongSoak",
                        pulse_core,
                        co_map[pulse_core],
                        "soak_mwaitx_pulse",
                        {"coMap": co_map, "coFingerprint": f"{p6_fp}|pulse={pulse_core}", "csSpec": cs_spec, "pulseCore": pulse_core},
                    )
                    r2 = self.backend.run_workload("mwaitx_pulse", os_cpus_p, pulse_core, block * 0.5, max_t, self.watchdog)
                    if not r2["passed"]:
                        direct_fail_core_p6 = pulse_core
                else:
                    r2 = {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
            else:
                self._set_progress("Phase6_LongSoak", pct, f"Phase 6: Soak Rotating Core {pulse_core} SSE + Cliff-Drop ({elapsed:.0f}s/{target_sec:.0f}s)")
                self.write_precommit(
                    "Phase6_LongSoak",
                    pulse_core,
                    co_map[pulse_core],
                    "soak_rotate_sse",
                    {"coMap": co_map, "coFingerprint": f"{p6_fp}|rot={pulse_core}", "csSpec": cs_spec, "pulseCore": pulse_core},
                )
                r1 = self.backend.run_workload("mprime_sse_huge", os_cpus_p, pulse_core, block * 0.5, max_t, self.watchdog)
                if not r1["passed"]:
                    direct_fail_core_p6 = pulse_core
                    r2 = {"passed": True, "skipped": True, "reason": "SKIPPED_AFTER_PREV_FAILURE"}
                else:
                    self.write_precommit(
                        "Phase6_LongSoak",
                        None,
                        min_co_p6,
                        "soak_cliff_drop",
                        {"coMap": co_map, "coFingerprint": f"{p6_fp}|cliff", "csSpec": cs_spec, "bisectWorkload": "cliff_drop"},
                    )
                    r2 = self.backend.run_workload("cliff_drop", [], -1, block * 0.5, max_t, self.watchdog)
            self.clear_precommit()

            if r1["passed"] and r2["passed"]:
                elapsed += max(block, time.monotonic() - t0)
                soak["cleanSecondsElapsed"] = round(elapsed, 2)
                soak["cycleIdx"] = cycle_idx + 1
            else:
                bad_r = r1 if not r1["passed"] else r2
                bad_reason = str(bad_r.get("reason") or "ERROR")
                if bad_reason == "THERMAL_LIMIT":
                    self._abort_run(
                        "ABORTED_THERMAL_LIMIT",
                        "THERMAL_LIMIT",
                        f"Thermal cap ({max_t:.1f}C) exceeded during Phase 6 Soak.",
                    )

                # Reset active Curve Shaper to 0 first before relaxing verified per-core CO offsets!
                if self._reset_phase6_curve_shaper_first(bad_reason, error_type=bad_reason):
                    applied_cs_spec = ""
                    elapsed = 0.0
                    self.save_state()
                    if int(soak["adjustments"]) >= max_soak_adjustments:
                        self._abort_run(
                            "ABORTED_BASELINE_UNSTABLE",
                            "SOAK_INSTABILITY",
                            f"Phase 6 soak exceeded adjustment limit ({soak['adjustments']}) due to {bad_reason}.",
                        )
                    continue

                applied_co_map = None
                applied_cs_spec = None
                soak["adjustments"] = int(soak.get("adjustments", 0)) + 1
                hint = bad_r.get("failingCoreHint")
                if hint is None and direct_fail_core_p6 is not None:
                    hint = direct_fail_core_p6
                prev_all_max = all(v >= self.co_max for v in co_map.values())
                hit_core_ceiling_p6 = False

                if hint is not None and int(hint) in co_map:
                    hint_idx = int(hint)
                    failed_off = co_map[hint_idx]
                    hit_core_ceiling_p6 = (failed_off >= self.co_max)
                    self._record_soft_fail(hint_idx, failed_off, "Phase6_LongSoak", bad_r)
                    co_map[hint_idx] = min(self.co_max, failed_off + 1)
                    self.log(f"Phase 6 attributed failure to Core {hint_idx} ({failed_off} -> {co_map[hint_idx]}); other {len(co_map) - 1} cores preserved.")
                elif len(co_map) > 1:
                    # Unattributed multi-core Phase 6 failure -> bisect CCD0/CCD1 -> 4 -> 2 -> 1 core!
                    init_cands6 = list(failed_sub_p6) if failed_sub_p6 else sorted(co_map.keys())
                    narrow_init6 = bool(failed_sub_p6)
                    attr_cores6 = [int(x) for x in (bad_r.get("attributedCores") or []) if int(x) in co_map]
                    attr_ccd6 = bad_r.get("attributedCcd")
                    if len(attr_cores6) >= 1 and len(attr_cores6) < len(init_cands6):
                        init_cands6 = sorted(attr_cores6)
                        narrow_init6 = True
                    elif attr_ccd6 is not None:
                        ccd_cands6 = [k for k in init_cands6 if int(cores[str(k)].get("ccd", 0)) == int(attr_ccd6)]
                        if ccd_cands6 and len(ccd_cands6) < len(init_cands6):
                            init_cands6 = ccd_cands6
                            narrow_init6 = True

                    bres_s6 = self._bisect_failing_core(
                        phase="Phase6_LongSoak",
                        candidates=init_cands6,
                        co_map=co_map,
                        failed_workload=str(bad_r.get("workload") or "soak_block"),
                        max_t=max_t,
                        cs_spec=cs_spec,
                        narrowed_initial=narrow_init6,
                        failed_subtest=str(bad_r.get("failedSubtest") or ""),
                    )
                    if bres_s6.get("reason") == "THERMAL_LIMIT":
                        self._abort_run(
                            "ABORTED_THERMAL_LIMIT",
                            "THERMAL_LIMIT",
                            f"Thermal cap ({max_t:.1f}C) exceeded during Phase 6 bisect.",
                        )
                    culprit_s6 = bres_s6.get("culpritCore")
                    narrowed_s6 = bres_s6.get("narrowedCores") or []
                    if culprit_s6 is not None and int(culprit_s6) in co_map:
                        c_idx_s6 = int(culprit_s6)
                        failed_off_s6 = co_map[c_idx_s6]
                        hit_core_ceiling_p6 = (failed_off_s6 >= self.co_max)
                        self._record_soft_fail(c_idx_s6, failed_off_s6, "Phase6_LongSoak", bad_r)
                        co_map[c_idx_s6] = min(self.co_max, failed_off_s6 + 1)
                        self.log(f"Phase 6 bisect isolated Core {c_idx_s6} ({failed_off_s6} -> {co_map[c_idx_s6]}); other {len(co_map) - 1} cores preserved.")
                    elif narrowed_s6:
                        hit_core_ceiling_p6 = all(co_map[int(k)] >= self.co_max for k in narrowed_s6 if int(k) in co_map)
                        ev_sub6: Dict[str, Any] = {
                            "timestampUtc": utc_now_iso(),
                            "type": "SMCA_ERROR" if bad_reason == "SMCA_ERROR" else "SOFT_ERROR",
                            "phase": "Phase6_LongSoak",
                            "core": None,
                            "offset": min(co_map[int(k)] for k in narrowed_s6),
                            "workload": str(bad_r.get("workload") or "soak_block"),
                            "reason": bad_reason,
                            "subsetCores": list(narrowed_s6),
                        }
                        if str(bad_r.get("failedSubtest") or "").strip():
                            ev_sub6["failedSubtest"] = str(bad_r["failedSubtest"]).strip()
                        if p6_fp:
                            ev_sub6["coFingerprint"] = p6_fp
                        self.state.setdefault("crashHistory", []).append(ev_sub6)
                        for k in narrowed_s6:
                            co_map[int(k)] = min(self.co_max, co_map[int(k)] + 1)
                    else:
                        ev_soft: Dict[str, Any] = {
                            "timestampUtc": utc_now_iso(),
                            "type": "SMCA_ERROR" if bad_reason == "SMCA_ERROR" else "SOFT_ERROR",
                            "phase": "Phase6_LongSoak",
                            "core": None,
                            "offset": min_co_p6,
                            "workload": str(bad_r.get("workload") or "soak_block"),
                            "reason": bad_reason,
                        }
                        if str(bad_r.get("failedSubtest") or "").strip():
                            ev_soft["failedSubtest"] = str(bad_r["failedSubtest"]).strip()
                        if p6_fp:
                            ev_soft["coFingerprint"] = p6_fp
                        self.state.setdefault("crashHistory", []).append(ev_soft)
                        for k in co_map:
                            co_map[k] = min(self.co_max, co_map[k] + 1)
                else:
                    for k in co_map:
                        co_map[k] = min(self.co_max, co_map[k] + 1)
                _sync_p6_map_to_state()
                elapsed = 0.0
                soak["cleanSecondsElapsed"] = 0.0
                self.save_state()

                if prev_all_max or hit_core_ceiling_p6 or int(soak["adjustments"]) >= max_soak_adjustments:
                    self._abort_run(
                        "ABORTED_BASELINE_UNSTABLE",
                        "SOAK_INSTABILITY",
                        f"Phase 6 soak exceeded adjustment limit ({soak['adjustments']}) due to {bad_reason}.",
                    )
                continue
            self.save_state()

        soak["done"] = True
        self._set_progress("Phase7_FinalBenchmarkAndReport", 96.0, "Phase 7: Final A/B Benchmark & Exporting USB Artifacts")

    def _phase7_final_benchmark_and_export(self) -> None:
        clear_bench_ab_status(self.data_root)
        cores = self.state["cores"]
        co_map = {int(cid): int(c["finalRecommendedCo"]) for cid, c in cores.items()}
        cs_obj = self.state.get("curveShaper") or {}
        cs_spec = normalize_curve_shaper_spec(str(cs_obj.get("spec") or "")) if cs_obj.get("tuned") else ""
        top_core = select_top_boost_core(self.state)
        peak_cand_cores = select_peak_boost_candidate_cores(self.state, top_core=top_core)
        peak_cand_set = set(peak_cand_cores)

        self.backend.set_co_map(co_map)
        if cs_spec:
            self.backend.set_cs(cs_spec)
        else:
            self.backend.reset_cs()

        dur = float(self.prof["benchSec"])
        self._thermal_settle(3.0)

        # Run cool Single-Core final benchmarks FIRST (top_core + tied-#1 CPPC & deepest-CO candidates while coolest) BEFORE All-Core!
        def _p7_core_order(k: str) -> Tuple[int, int]:
            ik = int(k)
            if ik == top_core:
                return (0, ik)
            if ik in peak_cand_set:
                return (1, peak_cand_cores.index(ik))
            return (2, ik)

        per_core: Dict[str, Any] = {}
        for cid in sorted(cores.keys(), key=_p7_core_order):
            self.check_control_commands()
            ic = int(cid)
            pc_dur = dur if (ic == top_core or ic in peak_cand_set) else max(0.25, dur * 0.5)
            b_res = self.backend.bench(core=ic, all_cores=False, duration_sec=pc_dur, watchdog=self.watchdog)
            b_res["core"] = ic
            per_core[cid] = b_res
            self._update_core_clock_telemetry(cores[cid], b_res)

        self._thermal_settle(1.5)
        all_core = self.backend.bench(all_cores=True, duration_sec=dur, watchdog=self.watchdog)

        single_core = dict(per_core.get(str(top_core)) or {})
        single_core["core"] = top_core
        fin_bench: Dict[str, Any] = {
            "allCoreBench": all_core,
            "singleCoreBench": single_core,
            "perCoreBench": per_core,
            "topBoostCore": top_core,
            "appliedCurveShaperSpec": cs_spec,
            "benchmarkedUtc": utc_now_iso(),
        }
        best_p7_pk_core: Optional[int] = None
        best_p7_pk_mhz = -1.0
        for pc_idx in peak_cand_cores:
            entry_pc = per_core.get(str(pc_idx))
            if isinstance(entry_pc, dict):
                m_pc = max(float(entry_pc.get("peakEffectiveMhz") or 0.0), float(entry_pc.get("effectiveMhz") or 0.0))
                if m_pc > best_p7_pk_mhz:
                    best_p7_pk_mhz = m_pc
                    best_p7_pk_core = pc_idx
        if best_p7_pk_core is not None and str(best_p7_pk_core) in per_core:
            fin_bench["peakBoostCore"] = best_p7_pk_core
            fin_bench["peakBoostBench"] = dict(per_core[str(best_p7_pk_core)])
        self.state["finalBench"] = fin_bench
        self.state["status"] = "COMPLETED"
        self.state["completedUtc"] = utc_now_iso()
        ab_sum = compute_ab_summary(self.state)
        self.state["abSummary"] = ab_sum
        self.state["phase7AbSummary"] = dict(ab_sum) if isinstance(ab_sum, dict) else None
        final_elapsed = self._current_elapsed_sec()
        self.state["elapsedSeconds"] = final_elapsed
        self.state["progress"] = {
            "phaseIndex": 7,
            "totalPhases": 8,
            "percentComplete": 100.0,
            "estimatedRemainingMin": 0.0,
            "etaText": "Completed",
            "elapsedSeconds": final_elapsed,
            "activeStageLabel": "Completed — Verified Profile Exported to USB!",
        }

        self.backend.reset_co()
        self.backend.reset_cs()

        exports = export_all_usb_artifacts(self.data_root, self.state)
        self.state["exports"] = exports
        self.save_state()
        self._maybe_auto_sync_telemetry("Phase 7")
        if isinstance(ab_sum, dict):
            pk_part = (
                f", Peak 1T {ab_sum.get('peakSingleCoreMhz', 0.0):.1f} MHz (C{ab_sum.get('peakSingleCoreIndex', top_core)})"
                if ab_sum.get("peakSingleCoreMhz", 0.0) > 0.0
                else ""
            )
            sc_part = (
                f", 1T(C{ab_sum.get('singleCoreIndex', top_core)}) {ab_sum.get('singleCoreDeltaPct', 0.0):+.2f}% "
                f"({ab_sum.get('singleEffMhzDelta', 0.0):+.0f} MHz)"
                if ab_sum.get("hasSingleCore")
                else ""
            )
            self.log(
                f"Phase 7 A/B Summary: All-Core {ab_sum.get('allCoreDeltaPct', 0.0):+.2f}%, "
                f"Clock {ab_sum.get('effMhzDelta', 0.0):+.0f} MHz, "
                f"Temp {ab_sum.get('tempDeltaC', 0.0):+.1f}C{sc_part}{pk_part}"
            )
        self.log(f"COMPLETED tuning run! Profile exported to {exports.get('profilePath', '')}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Undervolty USB AM5 Tuning Orchestrator")
    parser.add_argument("--data-root", default="/mnt/usb/undervolty", help="Writable USB persistence path")
    parser.add_argument("--profile", default="Standard", choices=list(PROFILES.keys()))
    parser.add_argument("--fresh", action="store_true")
    parser.add_argument("--boot-auto-resume", action="store_true", help="Auto-resume an interrupted RUNNING tune after --delay-sec")
    parser.add_argument("--delay-sec", type=float, default=5.0, help="Countdown seconds before boot auto-resume (default 5.0)")
    parser.add_argument("--ram-gate-only", action="store_true")
    parser.add_argument("--benchmark-ab-only", action="store_true")
    parser.add_argument("--simulate", action="store_true", help="Use in-process Python hardware simulator")
    parser.add_argument("--sim-inject-crash", action="store_true", help="Inject simulated hard crash on Core 3")
    parser.add_argument("--no-watchdog", action="store_true")
    parser.add_argument("--hwctl", default="/usr/local/bin/uv-hwctl")
    parser.add_argument("--bclk-mhz", type=float, default=100.0)
    parser.add_argument("--seed-profile-id", default="", help="Optional completed USB profile ID for deepening or BCLK shift seeding")
    parser.add_argument("--seed-mode", default="", choices=["", "auto", "deepen", "bclk_shift", "none"], help="Seeding strategy: auto, deepen, bclk_shift, or none")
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
        seed_profile_id=args.seed_profile_id,
        seed_mode=args.seed_mode,
    )

    if args.ram_gate_only:
        res = orch.run_ram_gate_only()
        print(json.dumps(res, indent=2))
        return 0 if res.get("ok") else 1

    if args.benchmark_ab_only:
        res = orch.run_benchmark_ab_only()
        print(json.dumps(res, indent=2))
        return 0 if res.get("ok") else 1

    if args.boot_auto_resume:
        st_auto = orch.run_boot_auto_resume(delay_sec=args.delay_sec)
        if st_auto is None:
            print(json.dumps({"ok": True, "autoResumed": False, "status": "IDLE"}))
            return 0
        print(json.dumps({"ok": st_auto.get("status") in ("COMPLETED", "PAUSED"), "autoResumed": True, "status": st_auto.get("status")}, indent=2))
        return 0 if st_auto.get("status") in ("COMPLETED", "PAUSED") else 1

    st = orch.run(fresh=args.fresh)
    print(json.dumps({"ok": st.get("status") == "COMPLETED", "status": st.get("status"), "exports": st.get("exports", {})}, indent=2))
    return 0 if st.get("status") in ("COMPLETED", "PAUSED") else 1


if __name__ == "__main__":
    sys.exit(main())

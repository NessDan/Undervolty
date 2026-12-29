#!/usr/bin/env python3
"""Undervolty USB <-> Windows Undervolty Profile Exporter, Offline UV1 Transfer Codec,
Opt-In 8-Char Cloud Transfer Code Uploader, and Offline BIOS Reports.

100% schema-compatible with:
  - scripts/lib/ProfileVault.ps1 (UV1:... raw-deflate Base64URL, .uvprofile.json v1, state.json v2)
  - cloud/undervolty-telemetry/src/index.mjs (POST /api/v1/vault/share)
  - cloud/undervolty-telemetry/src/biosPage.mjs (GET /b?...)
"""

from __future__ import annotations

import base64
import copy
import ctypes
import datetime as dt
import html
import json
import math
import os
import re
import time
import urllib.error
import urllib.request
import zlib
from typing import Any, Dict, List, Optional, Tuple

from undervolty_qr import build_bios_cheat_url, encode_qr, render_svg

DEFAULT_CLOUD_ORIGIN = "https://undervolty-api.undervolty.workers.dev"
PRECOMMIT_SLOT_BYTES = 2048
_LIBC_SYNCFS: Any = None
_LIBC_SYNCFS_LOADED = False


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def parse_iso_utc_timestamp(iso_str: Any) -> Optional[dt.datetime]:
    """Parse an ISO-8601 UTC timestamp string safely into an aware UTC datetime."""
    if not iso_str or not isinstance(iso_str, str):
        return None
    s = iso_str.strip()
    if not s:
        return None
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(s)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc)
    except ValueError:
        return None


def resolve_state_elapsed_seconds(state: Optional[Dict[str, Any]], live_running: bool = False) -> float:
    """Resolve cumulative active/wall-clock elapsed seconds for a USB tuning state."""
    if not isinstance(state, dict):
        return 0.0
    stored = state.get("elapsedSeconds")
    base_sec = 0.0
    if stored is not None:
        try:
            base_sec = max(0.0, float(stored))
        except (TypeError, ValueError):
            base_sec = 0.0

    started_dt = parse_iso_utc_timestamp(state.get("startedUtc"))
    completed_dt = parse_iso_utc_timestamp(state.get("completedUtc"))
    updated_dt = parse_iso_utc_timestamp(state.get("updatedUtc"))
    now_dt = dt.datetime.now(dt.timezone.utc)

    if live_running and base_sec > 0.0 and updated_dt is not None:
        delta = (now_dt - updated_dt).total_seconds()
        if 0.0 < delta <= 3600.0:
            return round(base_sec + delta, 1)
        return round(base_sec, 1)

    if base_sec > 0.0:
        return round(base_sec, 1)

    if started_dt is not None:
        if live_running:
            return round(max(0.0, (now_dt - started_dt).total_seconds()), 1)
        end_dt = completed_dt or updated_dt
        if end_dt is not None:
            return round(max(0.0, (end_dt - started_dt).total_seconds()), 1)
    return 0.0


def format_elapsed_human(seconds: float) -> str:
    """Format elapsed seconds compactly: '42s', '24m 10s', '1h 05m', '2d 03h'."""
    sec = max(0.0, float(seconds or 0.0))
    total_int = int(round(sec))
    if total_int < 60:
        return f"{total_int}s"
    if total_int < 3600:
        mins, rem_s = divmod(total_int, 60)
        return f"{mins}m {rem_s:02d}s" if mins < 10 and rem_s > 0 else f"{mins}m"
    if total_int < 86400:
        hrs = total_int // 3600
        mins = (total_int % 3600) // 60
        return f"{hrs}h {mins:02d}m"
    days = total_int // 86400
    hrs = (total_int % 86400) // 3600
    return f"{days}d {hrs:02d}h"


def summarize_crash_counts(state: Optional[Dict[str, Any]]) -> Dict[str, int]:
    """Break down total hard crashes into single-core attributed vs all-core combined/soak crashes."""
    if not isinstance(state, dict):
        return {"totalHardCrashes": 0, "perCoreHardCrashes": 0, "allCoreHardCrashes": 0}
    cores_map = state.get("cores") or {}
    per_core_sum = sum(
        int((c or {}).get("hardCrashes") or 0)
        for c in cores_map.values()
        if isinstance(c, dict)
    )
    hist = state.get("crashHistory") or []
    hist_hard_total = 0
    all_core_hard = 0
    for e in hist:
        if not isinstance(e, dict):
            continue
        if str(e.get("type") or "").upper() == "HARD_CRASH":
            hist_hard_total += 1
            if e.get("core") is None:
                all_core_hard += 1
    total_hard = max(hist_hard_total, per_core_sum + all_core_hard)
    return {
        "totalHardCrashes": total_hard,
        "perCoreHardCrashes": per_core_sum,
        "allCoreHardCrashes": all_core_hard,
    }


def sanitize_slug(text: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")
    s = s[:63].strip("-")
    if not s or not re.match(r"^[a-z0-9][a-z0-9\-]{0,62}$", s):
        return "undervolty-usb-tune"
    return s


def sanitize_no_paths(text: str, max_len: int = 240) -> str:
    s = re.sub(r"[\x00-\x1f\x7f]", " ", str(text or "")).strip()
    s = re.sub(r"[A-Za-z]:[\\/][^\s\"'<>|]+", "[path]", s)
    s = re.sub(r"\\\\[^\s\"'<>|]+", "[path]", s)
    s = re.sub(r"/(?:Users|home)/[^\s\"'<>|]+", "[path]", s)
    return s[:max_len].strip()


def normalize_curve_shaper_spec(spec: str) -> str:
    parts: List[str] = []
    for seg in (spec or "").strip().split(";"):
        m = re.match(r"^(min|low|med|high|max)\s*:\s*(-?\d+)\s*,\s*(-?\d+)\s*,\s*(-?\d+)$", seg.strip(), re.I)
        if not m:
            continue
        t = m.group(1).lower()
        lo = max(-30, min(30, int(m.group(2))))
        md = max(-30, min(30, int(m.group(3))))
        hi = max(-30, min(30, int(m.group(4))))
        if lo or md or hi:
            parts.append(f"{t}:{lo},{md},{hi}")
    return ";".join(parts)


def get_vendor_bios_guide(mb_vendor: str = "", mb_name: str = "") -> Dict[str, str]:
    v = (mb_vendor or "").upper()
    m = (mb_name or "").upper()
    if "ASUS" in v or any(k in m for k in ("ROG", "TUF", "STRIX", "CROSSHAIR", "PROART", "PRIME")):
        return {
            "vendor": "ASUS",
            "entryKey": "Del or F2 -> F7 (Advanced Mode)",
            "pboPath": "Ai Tweaker -> Precision Boost Overdrive",
            "coPath": "Ai Tweaker -> Precision Boost Overdrive -> Curve Optimizer",
            "csPath": "Ai Tweaker -> Precision Boost Overdrive -> Curve Shaper",
            "saveKey": "F10",
        }
    if "MSI" in v or "MICRO-STAR" in v or any(k in m for k in ("TOMAHAWK", "CARBON", "MORTAR", "GODLIKE", "MAG", "MPG", "MEG")):
        return {
            "vendor": "MSI",
            "entryKey": "Del -> F7 (Advanced Mode)",
            "pboPath": "OC -> Advanced CPU Configuration -> AMD Overclocking -> Precision Boost Overdrive",
            "coPath": "OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Optimizer",
            "csPath": "OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO -> Curve Shaper",
            "saveKey": "F10",
        }
    if "GIGABYTE" in v or "AORUS" in m or "AERO" in m or "EAGLE" in m:
        return {
            "vendor": "Gigabyte",
            "entryKey": "Del -> F2 (Advanced Mode)",
            "pboPath": "Tweaker -> Advanced CPU Settings -> AMD Overclocking -> Precision Boost Overdrive",
            "coPath": "Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Optimizer",
            "csPath": "Tweaker -> Advanced CPU Settings -> AMD Overclocking -> PBO -> Curve Shaper",
            "saveKey": "F10",
        }
    if "ASROCK" in v or any(k in m for k in ("TAICHI", "STEEL LEGEND", "PHANTOM GAMING", "RIPTIDE", "NOVA")):
        return {
            "vendor": "ASRock",
            "entryKey": "F2 or Del -> F6 (Advanced Mode)",
            "pboPath": "OC Tweaker -> AMD Overclocking -> Precision Boost Overdrive",
            "coPath": "OC Tweaker -> AMD Overclocking -> PBO -> Curve Optimizer",
            "csPath": "OC Tweaker -> AMD Overclocking -> PBO -> Curve Shaper",
            "saveKey": "F10",
        }
    return {
        "vendor": "Generic AM5",
        "entryKey": "Del or F2 -> Advanced Mode",
        "pboPath": "Advanced -> AMD Overclocking -> Precision Boost Overdrive",
        "coPath": "Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer",
        "csPath": "Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Shaper",
        "saveKey": "F10",
    }


def select_top_boost_core(state: Optional[Dict[str, Any]]) -> int:
    """Return the logical core index of the top CPPC boost core (tie-breaking toward higher CCD, then lower index)."""
    cores = (state or {}).get("cores") if isinstance(state, dict) else None
    if not isinstance(cores, dict) or not cores:
        return 0
    best_key = sorted(
        cores.keys(),
        key=lambda k: (
            -int((cores.get(k) or {}).get("cppcPerfRank") or 0),
            -int((cores.get(k) or {}).get("ccd") or 0),
            int(k),
        ),
    )[0]
    return int(best_key)


def select_peak_boost_candidate_cores(
    state: Optional[Dict[str, Any]],
    top_core: Optional[int] = None,
) -> List[int]:
    """Return up to 2 secondary single-core boost candidates on the top boost CCD:
      1. Any tied-#1 (or within 2 CPPC points) core on top_ccd whose verified CO is strictly deeper
         than top_core's CO (e.g. C9 tied at CPPC 236 with C8 on 9950X3D).
      2. The deepest-tuned core on top_ccd (breaking ties by highest CPPC rank, e.g. C10/C12)."""
    cores = (state or {}).get("cores") if isinstance(state, dict) else None
    if not isinstance(cores, dict) or len(cores) <= 1:
        return []
    top = select_top_boost_core(state) if top_core is None else int(top_core)
    top_obj = cores.get(str(top)) or {}
    top_ccd = int(top_obj.get("ccd", 0))
    top_cppc = int(top_obj.get("cppcPerfRank") or 0)

    def _resolved_co(c_obj: Dict[str, Any]) -> Optional[int]:
        for key in ("finalRecommendedCo", "discoveredFinalCo", "combinedLimit", "deepIsolatedLimit"):
            v = c_obj.get(key)
            if v is not None:
                return int(v)
        return None

    top_co = _resolved_co(top_obj)
    tied_cands: List[Tuple[int, int, int]] = []
    deep_cands: List[Tuple[int, int, int]] = []
    for k, c_obj in cores.items():
        if not isinstance(c_obj, dict):
            continue
        ik = int(k)
        if ik == top or int(c_obj.get("ccd", 0)) != top_ccd:
            continue
        co_v = _resolved_co(c_obj)
        if co_v is None:
            continue
        cppc_v = int(c_obj.get("cppcPerfRank") or 0)
        if top_cppc > 0 and cppc_v >= max(1, top_cppc - 2) and (top_co is None or co_v < top_co):
            tied_cands.append((-cppc_v, co_v, ik))
        if top_co is None or co_v < top_co:
            deep_cands.append((co_v, -cppc_v, ik))

    chosen: List[int] = []
    if tied_cands:
        tied_cands.sort()
        chosen.append(tied_cands[0][2])
    if deep_cands:
        deep_cands.sort()
        best_deep = deep_cands[0][2]
        if best_deep not in chosen:
            chosen.append(best_deep)
    return chosen[:2]


def select_peak_boost_candidate_core(
    state: Optional[Dict[str, Any]],
    top_core: Optional[int] = None,
) -> Optional[int]:
    """Return the primary secondary high-CPPC/deep-CO boost candidate on top_ccd (or None)."""
    cands = select_peak_boost_candidate_cores(state, top_core=top_core)
    return cands[0] if cands else None


def compute_silicon_lottery_estimate(state: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    """Compute deterministic AM5 Silicon Lottery percentile & tier using the exact reference cohort
    priors and normal CDF from cloud/undervolty-telemetry/src/index.mjs."""
    if not isinstance(state, dict):
        return None
    try:
        co_list = extract_final_co_list(state)
    except Exception:
        return None
    if not co_list:
        return None
    hw = state.get("hardware") or {}
    arch_gen = str(hw.get("archGeneration") or "")
    is_zen5 = "zen5" in arch_gen.lower()
    is_x3d = bool(hw.get("isX3d", False)) or ("x3d" in str(hw.get("cpuName") or "").lower())
    if is_zen5 and is_x3d:
        prior_mean, prior_sd, cohort_label = -21.5, 6.0, "Zen 5 X3D Reference Cohort"
    elif is_zen5:
        prior_mean, prior_sd, cohort_label = -23.5, 6.5, "Zen 5 AM5 Reference Cohort"
    elif is_x3d:
        prior_mean, prior_sd, cohort_label = -22.0, 6.0, "Zen 4 X3D Reference Cohort"
    else:
        prior_mean, prior_sd, cohort_label = -24.5, 6.5, "Zen 4 AM5 Reference Cohort"

    avg_co = round(sum(co_list) / len(co_list), 1)
    # More negative CO = stronger silicon => positive z-score
    z = (prior_mean - avg_co) / prior_sd
    cdf = 0.5 * (1.0 + math.erf(z / math.sqrt(2.0)))
    pct = max(1, min(99, int(round(cdf * 100.0))))
    if pct >= 92:
        tier = "Diamond Silicon"
    elif pct >= 75:
        tier = "Gold Silicon"
    elif pct >= 45:
        tier = "Silver Silicon"
    else:
        tier = "Bronze Silicon"

    return {
        "source": "offline-am5-prior",
        "cohort": cohort_label,
        "avgCo": avg_co,
        "percentile": pct,
        "topPercent": max(1, 100 - pct),
        "tier": tier,
    }


def can_run_ab_benchmark(state: Optional[Dict[str, Any]]) -> Tuple[bool, str]:
    """Return (True, '') when state has verified/discovered per-core CO values safe to A/B benchmark."""
    if not isinstance(state, dict) or not state.get("cores"):
        return False, "No tuning data yet — complete a tuning run first."
    status = str(state.get("status") or "IDLE")
    if status.startswith("ABORTED"):
        return False, "Last run aborted — complete a valid tune before running A/B Benchmark."
    try:
        extract_final_co_list(state)
    except ValueError:
        return False, "Per-core CO discovery is incomplete — finish or pause after all cores are discovered."
    return True, ""


def extract_final_co_list(state: Dict[str, Any]) -> List[int]:
    hw = state.get("hardware") or {}
    cores = state.get("cores") or {}
    phys = int(hw.get("physicalCores") or len(cores))
    buf = int(state.get("safetyBufferCo", 2))
    co_max = int(hw.get("coMax", 5))
    out: List[int] = []
    for i in range(phys):
        c = cores.get(str(i))
        if not isinstance(c, dict):
            raise ValueError(f"Missing core {i} in state")
        val = c.get("finalRecommendedCo")
        if val is None:
            val = c.get("discoveredFinalCo")
        if val is None and c.get("combinedLimit") is not None:
            val = min(co_max, int(c["combinedLimit"]) + buf)
        if val is None and c.get("deepIsolatedLimit") is not None:
            val = min(co_max, int(c["deepIsolatedLimit"]) + buf)
        if val is None:
            raise ValueError(f"Core {i} has no verified CO offset")
        out.append(max(-50, min(30, int(val))))
    return out


def encode_uv1_transfer_code(
    state: Dict[str, Any],
    name: str = "",
    notes: str = "",
) -> str:
    """Encode state into exact Windows Undervolty UV1:<base64url(raw_deflate(json))> format."""
    status = str(state.get("status", ""))
    if status.startswith("ABORTED"):
        raise ValueError(f"Cannot encode aborted state ({status})")

    co_list = extract_final_co_list(state)
    hw = state.get("hardware") or {}
    pbo = state.get("pboEnvelope") or {}
    cs = state.get("curveShaper") or {}

    cpu_name = sanitize_no_paths(hw.get("cpuName") or "AMD Ryzen AM5", 96)
    cpuid = sanitize_no_paths(hw.get("cpuid") or "", 24)
    bclk = round(float(state.get("bclkMhz") or hw.get("bclkMhz") or 100.0), 3)
    tp = sanitize_no_paths(state.get("profileName") or "Standard", 32)
    sb = max(0, min(15, int(state.get("safetyBufferCo", 2))))
    avg_co = round(sum(co_list) / len(co_list), 1)
    clean_name = sanitize_no_paths(name or f"USB {tp} (Avg CO {avg_co:.1f})", 80)
    clean_notes = sanitize_no_paths(notes or state.get("notes") or "Tuned via Undervolty USB Layer-0 Appliance", 240)
    pm = sanitize_no_paths(pbo.get("selectedName") or "BIOS_Current", 40)
    ppt = int(pbo["ppt"]) if pbo.get("ppt") and int(pbo["ppt"]) > 0 else None
    fm = int(pbo["fmaxMhz"]) if pbo.get("fmaxMhz") and int(pbo["fmaxMhz"]) > 0 else (
        int(hw["initialFmaxMhz"]) if hw.get("initialFmaxMhz") and int(hw["initialFmaxMhz"]) > 0 else None
    )
    cs_spec = normalize_curve_shaper_spec(cs.get("spec") or "")
    tc_val = hw.get("effectiveMaxTempC")
    tc_int = int(round(float(tc_val))) if (tc_val is not None and 60.0 <= float(tc_val) <= 105.0) else None

    payload: Dict[str, Any] = {
        "v": 1,
        "n": clean_name,
        "cpu": cpu_name,
        "id": cpuid,
        "pc": len(co_list),
        "b": bclk,
        "tp": tp,
        "sb": sb,
        "pm": pm,
        "ppt": ppt,
        "fm": fm,
        "nt": clean_notes,
        "cs": cs_spec,
        "co": co_list,
    }
    if tc_int is not None:
        payload["tc"] = tc_int
    compact_json = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    # Raw DEFLATE (wbits=-15) matches .NET System.IO.Compression.DeflateStream!
    compressor = zlib.compressobj(level=9, method=zlib.DEFLATED, wbits=-15)
    compressed = compressor.compress(compact_json) + compressor.flush()
    b64url = base64.urlsafe_b64encode(compressed).decode("ascii").rstrip("=")
    return f"UV1:{b64url}"


def decode_uv1_transfer_code(code: str) -> Dict[str, Any]:
    """Decode and validate a UV1:... offline transfer code."""
    s = re.sub(r"\s+", "", (code or "").strip().strip('"').strip("'"))
    if not s.upper().startswith("UV1:"):
        raise ValueError("Missing UV1: prefix")
    b64url = s[4:]
    pad = "=" * ((4 - len(b64url) % 4) % 4)
    raw = base64.urlsafe_b64decode(b64url + pad)
    decompressed = zlib.decompress(raw, wbits=-15, bufsize=65536)
    if len(decompressed) > 65536:
        raise ValueError("Payload exceeds 64 KB safety limit")
    doc = json.loads(decompressed.decode("utf-8"))
    if doc.get("v") != 1 or not isinstance(doc.get("co"), list) or not doc["co"]:
        raise ValueError("Invalid UV1 payload schema")
    return doc


def build_uvprofile_object(
    state: Dict[str, Any],
    name: str = "",
    notes: str = "",
    saved_utc: Optional[str] = None,
    clean_exports: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Build a 100% Windows Undervolty .uvprofile.json (schemaVersion 1) object."""
    co_list = extract_final_co_list(state)
    hw = state.get("hardware") or {}
    pbo = state.get("pboEnvelope") or {}
    cores = state.get("cores") or {}
    fin_bench = state.get("finalBench") or {}
    ac = fin_bench.get("allCoreBench") or {}

    phys = len(co_list)
    avg_co = round(sum(co_list) / phys, 1)
    min_co = min(co_list)
    max_co = max(co_list)
    co_summary = ",".join(f"{i}:{co_list[i]}" for i in range(phys))
    vec_parts = []
    has_cppc = False
    for i in range(phys):
        ce = cores.get(str(i)) or {}
        cppc = int(ce.get("cppcPerfRank") or 0)
        if cppc > 0:
            has_cppc = True
        vec_parts.append(f"{int(ce.get('ccd', 0))}:{int(ce.get('physicalSlot', i))}:{cppc}")
    silicon_vec = ",".join(vec_parts) if has_cppc else ""

    tp = str(state.get("profileName") or "Standard")
    clean_name = sanitize_no_paths(name or f"Undervolty USB: {tp} (Avg CO {avg_co:.1f})", 80)
    clean_notes = sanitize_no_paths(notes or state.get("notes") or "Discovered cleanly in Undervolty USB RAM-boot appliance.", 500)
    bclk = round(float(state.get("bclkMhz") or hw.get("bclkMhz") or 100.0), 3)
    slug = sanitize_slug(clean_name)
    now_iso = saved_utc or utc_now_iso()

    state_snapshot = copy.deepcopy(state)
    state_snapshot["updatedUtc"] = now_iso
    lottery_obj = state_snapshot.get("siliconLottery")
    if not isinstance(lottery_obj, dict) or not lottery_obj.get("tier"):
        est_lot = compute_silicon_lottery_estimate(state_snapshot)
        if est_lot:
            state_snapshot["siliconLottery"] = est_lot
            lottery_obj = est_lot
    if clean_exports is not None:
        state_snapshot["exports"] = {k: v for k, v in clean_exports.items() if k != "exportError"}
    elif isinstance(state_snapshot.get("exports"), dict):
        state_snapshot["exports"].pop("exportError", None)

    return {
        "schemaVersion": 1,
        "id": slug,
        "name": clean_name,
        "notes": clean_notes,
        "bclkMhz": bclk,
        "savedUtc": now_iso,
        "cloudSyncedUtc": None,
        "cpuName": str(hw.get("cpuName") or "AMD Ryzen AM5"),
        "cpuid": str(hw.get("cpuid") or ""),
        "physicalCores": phys,
        "ccds": int(hw.get("ccds") or (2 if phys > 8 else 1)),
        "isX3d": bool(hw.get("isX3d", False)),
        "siliconVector": silicon_vec,
        "tuningProfile": tp,
        "avgCo": avg_co,
        "minCo": min_co,
        "maxCo": max_co,
        "coSummary": co_summary,
        "pboMode": str(pbo.get("selectedName") or "BIOS_Current"),
        "pboPpt": pbo.get("ppt"),
        "pboTdc": pbo.get("tdc"),
        "pboEdc": pbo.get("edc"),
        "fmaxMhz": pbo.get("fmaxMhz") or hw.get("initialFmaxMhz"),
        "allCoreOpsPerSec": ac.get("totalScoreOpsPerSec"),
        "ycMultiSec": (fin_bench.get("ycruncherMulti") or {}).get("computeTimeSec"),
        "peakTempC": ac.get("peakTempC"),
        "lotteryTier": (lottery_obj or {}).get("tier", ""),
        "lotteryPercentile": (lottery_obj or {}).get("percentile"),
        "state": state_snapshot,
    }


def upload_cloud_transfer_code(
    state: Dict[str, Any],
    profile_label: str = "",
    notes: str = "",
    origin: str = DEFAULT_CLOUD_ORIGIN,
    timeout_sec: int = 12,
) -> Dict[str, Any]:
    """Opt-in upload to Cloudflare /api/v1/vault/share -> returns 8-char XXXX-XXXX code."""
    prof = build_uvprofile_object(state, name=profile_label, notes=notes)
    hw = state.get("hardware") or {}
    pbo = state.get("pboEnvelope") or {}
    cs = state.get("curveShaper") or {}
    cores_map = state.get("cores") or {}
    cores_arr = []
    for i in range(prof["physicalCores"]):
        ce = cores_map.get(str(i)) or {}
        fin = int(ce.get("finalRecommendedCo", 0))
        cores_arr.append({
            "logicalCore": i,
            "physicalSlot": int(ce.get("physicalSlot", i)),
            "ccd": int(ce.get("ccd", 0)),
            "cppcPerfRank": int(ce.get("cppcPerfRank", 0)),
            "discoveredFinalCo": int(ce.get("discoveredFinalCo", fin)),
            "userAdjustCo": int(ce.get("userAdjustCo", 0)),
            "finalRecommendedCo": fin,
        })

    body = {
        "profileSlug": prof["id"],
        "profileLabel": prof["name"],
        "notes": prof["notes"],
        "cpuName": prof["cpuName"],
        "cpuid": prof["cpuid"],
        "physicalCores": prof["physicalCores"],
        "ccds": prof["ccds"],
        "isX3d": prof["isX3d"],
        "siliconVector": prof["siliconVector"],
        "tuningProfile": prof["tuningProfile"],
        "avgFinalCo": prof["avgCo"],
        "coSummary": prof["coSummary"],
        "bclkMhz": prof["bclkMhz"],
        "pboMode": prof["pboMode"],
        "pboPpt": prof["pboPpt"],
        "pboTdc": prof["pboTdc"],
        "pboEdc": prof["pboEdc"],
        "pboFmaxMhz": prof["fmaxMhz"],
        "pboScalar": pbo.get("scalar", 1),
        "mbVendor": hw.get("mbVendor") or "",
        "mbName": hw.get("mbName") or "",
        "effectiveMaxTempC": hw.get("effectiveMaxTempC", 90.0),
        "safetyBufferCo": state.get("safetyBufferCo", 2),
        "curveShaperSpec": cs.get("spec") or "",
        "cores": cores_arr,
    }
    raw = json.dumps(body, separators=(",", ":")).encode("utf-8")
    req = urllib.request.Request(
        f"{origin.rstrip('/')}/api/v1/vault/share",
        data=raw,
        headers={"Content-Type": "application/json", "User-Agent": "Undervolty-USB/1.0"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"ok": False, "error": f"HTTP {e.code}", "detail": e.read().decode("utf-8", "replace")[:200]}
    except Exception as e:
        return {"ok": False, "error": "NETWORK_ERROR", "detail": str(e)}


def sync_filesystem_for_path(path: str) -> None:
    """Flush the mounted filesystem (FAT1/FAT2, directory entries, block cache) for path.

    Linux vfat ignores fsync() on directory fds; syncfs(fd) flushes the specific mount
    superblock and issues block-layer SYNCHRONIZE CACHE without stalling unrelated disks.
    """
    global _LIBC_SYNCFS, _LIBC_SYNCFS_LOADED
    if not _LIBC_SYNCFS_LOADED:
        _LIBC_SYNCFS_LOADED = True
        try:
            libc = ctypes.CDLL("libc.so.6", use_errno=True)
            fn = getattr(libc, "syncfs", None)
            if fn is not None:
                fn.argtypes = [ctypes.c_int]
                fn.restype = ctypes.c_int
                _LIBC_SYNCFS = fn
        except Exception:
            _LIBC_SYNCFS = None

    target = os.path.abspath(path)
    if not os.path.exists(target):
        target = os.path.dirname(target)
    synced = False
    if _LIBC_SYNCFS is not None and os.path.exists(target):
        fd = None
        try:
            fd = os.open(target, os.O_RDONLY)
            if _LIBC_SYNCFS(fd) == 0:
                synced = True
        except OSError:
            pass
        finally:
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
    if not synced and hasattr(os, "sync"):
        try:
            os.sync()
        except OSError:
            pass


def save_atomic_fsync(path: str, content: bytes, sync_fs: bool = False) -> None:
    """Write atomically with file + parent-directory fsync (and optional syncfs for USB FAT32)."""
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.write(fd, content)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp, path)
    try:
        dfd = os.open(parent, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass
    if sync_fs:
        sync_filesystem_for_path(parent)


def save_state_dual_fsync(state_file: str, content: bytes, sync_fs: bool = True) -> None:
    """Persist state.json and rolling backup state.bak.json sequentially so at least one
    complete, synced copy survives an unexpected power cut or silicon lockup on FAT32."""
    save_atomic_fsync(state_file, content, sync_fs=sync_fs)
    bak_file = os.path.join(os.path.dirname(os.path.abspath(state_file)), "state.bak.json")
    try:
        save_atomic_fsync(bak_file, content, sync_fs=sync_fs)
    except OSError:
        pass


def load_state_resilient(data_root: str, repair: bool = False) -> Optional[Dict[str, Any]]:
    """Load state.json with automatic fallback (and optional self-heal) from state.bak.json."""
    state_dir = os.path.join(os.path.abspath(data_root), "state")
    primary = os.path.join(state_dir, "state.json")
    backup = os.path.join(state_dir, "state.bak.json")

    def _try_read(p: str) -> Optional[Dict[str, Any]]:
        if not os.path.isfile(p):
            return None
        try:
            with open(p, "r", encoding="utf-8") as f:
                obj = json.load(f)
            if isinstance(obj, dict) and isinstance(obj.get("status"), str):
                return obj
        except Exception:
            return None
        return None

    st = _try_read(primary)
    if st is not None:
        return st

    bak = _try_read(backup)
    if bak is not None:
        if repair:
            try:
                save_atomic_fsync(primary, json.dumps(bak, indent=2).encode("utf-8"), sync_fs=True)
            except OSError:
                pass
        return bak
    return None


def _pad_precommit_bytes(payload: Dict[str, Any], slot_bytes: int = PRECOMMIT_SLOT_BYTES) -> bytes:
    raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if len(raw) + 1 <= slot_bytes:
        return raw + (b" " * (slot_bytes - len(raw) - 1)) + b"\n"
    return raw + b"\n"


def write_precommit_slot(
    path: str,
    marker: Dict[str, Any],
    sync_fs: bool = True,
    settle_sec: float = 0.0,
) -> None:
    """Overwrite a fixed-size 2048-byte pre-commit slot in-place (zero FAT cluster/dir churn)."""
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    payload = dict(marker)
    payload["active"] = True
    data = _pad_precommit_bytes(payload)
    existed = os.path.isfile(path)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o644)
    try:
        cur_size = os.fstat(fd).st_size
        os.lseek(fd, 0, os.SEEK_SET)
        os.write(fd, data)
        if cur_size != len(data):
            os.ftruncate(fd, len(data))
        os.fsync(fd)
    finally:
        os.close(fd)
    if not existed or sync_fs:
        sync_filesystem_for_path(parent)
    if settle_sec > 0.0:
        if hasattr(os, "sync"):
            try:
                os.sync()
            except OSError:
                pass
        time.sleep(settle_sec)


def read_precommit_slot(path: str) -> Optional[Dict[str, Any]]:
    """Read active pre-commit crash marker; returns None if missing, corrupt, or inactive."""
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if not isinstance(obj, dict):
            return None
        if obj.get("active", True) is False:
            return None
        return obj
    except Exception:
        return None


def clear_precommit_slot(path: str, unlink: bool = False) -> None:
    """Deactivate pre-commit slot in-place (zero FAT churn) or unlink on run exit/recovery."""
    if not os.path.exists(path):
        return
    if unlink:
        try:
            os.unlink(path)
        except OSError:
            pass
        return
    data = _pad_precommit_bytes({"active": False})
    try:
        fd = os.open(path, os.O_WRONLY)
        try:
            cur_size = os.fstat(fd).st_size
            os.lseek(fd, 0, os.SEEK_SET)
            os.write(fd, data)
            if cur_size != len(data):
                os.ftruncate(fd, len(data))
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        try:
            os.unlink(path)
        except OSError:
            pass


def export_all_usb_artifacts(
    data_root: str,
    state: Dict[str, Any],
    share_code: str = "",
) -> Dict[str, str]:
    """Export all Windows-compatible profiles, transfer codes, QR codes, and reports to USB."""
    prof_dir = os.path.join(data_root, "profiles")
    exp_dir = os.path.join(data_root, "exports")
    rep_dir = os.path.join(data_root, "reports")
    for d in (prof_dir, exp_dir, rep_dir):
        os.makedirs(d, exist_ok=True)

    outputs: Dict[str, str] = {}
    status = str(state.get("status", ""))
    hw = state.get("hardware") or {}
    pbo = state.get("pboEnvelope") or {}
    cs = state.get("curveShaper") or {}
    guide = get_vendor_bios_guide(hw.get("mbVendor", ""), hw.get("mbName", ""))
    export_now_iso = utc_now_iso()
    state["updatedUtc"] = export_now_iso

    co_list: List[int] = []
    uv1_code = ""
    bios_url = ""
    bios_svg = ""
    prof_preview: Optional[Dict[str, Any]] = None
    prof_path = ""

    if not status.startswith("ABORTED"):
        try:
            co_list = extract_final_co_list(state)
            # Hydrate deterministic offline Silicon Lottery estimate (never overwriting a live cloud response)
            cur_lot = state.get("siliconLottery")
            if not isinstance(cur_lot, dict) or not cur_lot.get("tier"):
                est_lot = compute_silicon_lottery_estimate(state)
                if est_lot:
                    state["siliconLottery"] = est_lot
            prof_preview = build_uvprofile_object(state, saved_utc=export_now_iso)
            base_slug = prof_preview["id"]
            cand_path = os.path.join(prof_dir, f"{base_slug}.uvprofile.json")
            # Avoid silently overwriting a different historical run that shares the same profile + Avg CO
            if os.path.isfile(cand_path):
                try:
                    with open(cand_path, "r", encoding="utf-8") as ef:
                        existing_prof = json.load(ef)
                    ex_co = str((existing_prof or {}).get("coSummary") or "")
                    ex_comp = str((((existing_prof or {}).get("state") or {}).get("completedUtc")) or "")
                    cur_comp = str(state.get("completedUtc") or "")
                    same_run = (ex_co == prof_preview["coSummary"]) and ((not cur_comp) or (not ex_comp) or ex_comp == cur_comp)
                    if not same_run:
                        ts_dt = parse_iso_utc_timestamp(cur_comp) or dt.datetime.now(dt.timezone.utc)
                        ts_tag = ts_dt.strftime("%Y%m%d-%H%M")
                        slug_ts = f"{base_slug}-{ts_tag}"
                        cand_path = os.path.join(prof_dir, f"{slug_ts}.uvprofile.json")
                        prof_preview["id"] = slug_ts
                except Exception:
                    pass
            prof_path = cand_path
            outputs["profilePath"] = prof_path

            uv1_code = encode_uv1_transfer_code(state, name=prof_preview["name"])
            uv1_path = os.path.join(exp_dir, "transfer_code.txt")
            save_atomic_fsync(uv1_path, (uv1_code + "\n").encode("utf-8"))
            outputs["transferCodePath"] = uv1_path
            outputs["uv1Code"] = uv1_code

            bios_url = build_bios_cheat_url(
                core_offsets=co_list,
                mb_vendor=hw.get("mbVendor", ""),
                thermal_cap_c=int(round(float(hw.get("effectiveMaxTempC", 90)))),
                pbo_ppt=pbo.get("ppt"),
                bclk_mhz=state.get("bclkMhz", 100.0),
                cpu_name=hw.get("cpuName", ""),
                curve_shaper_spec=cs.get("spec", ""),
                profile_label=prof_preview["name"],
                share_code=share_code,
            )
            url_path = os.path.join(exp_dir, "bios_qr_url.txt")
            save_atomic_fsync(url_path, (bios_url + "\n").encode("utf-8"))
            outputs["biosQrUrl"] = bios_url

            try:
                bios_svg = render_svg(encode_qr(bios_url), quiet=2, cell_px=5)
            except ValueError:
                # If an extraordinarily long 64C URL exceeds QR V12, trim profile label cleanly
                short_url = build_bios_cheat_url(
                    core_offsets=co_list,
                    mb_vendor=hw.get("mbVendor", ""),
                    thermal_cap_c=int(round(float(hw.get("effectiveMaxTempC", 90)))),
                    pbo_ppt=pbo.get("ppt"),
                    bclk_mhz=state.get("bclkMhz", 100.0),
                    cpu_name=hw.get("cpuName", ""),
                    curve_shaper_spec=cs.get("spec", ""),
                    profile_label="",
                    share_code=share_code,
                )
                bios_svg = render_svg(encode_qr(short_url), quiet=2, cell_px=5)
                bios_url = short_url
                save_atomic_fsync(url_path, (bios_url + "\n").encode("utf-8"))
                outputs["biosQrUrl"] = bios_url
            svg_path = os.path.join(exp_dir, "bios_qr.svg")
            save_atomic_fsync(svg_path, bios_svg.encode("utf-8"))
            outputs["biosQrSvgPath"] = svg_path
        except Exception as exc:
            outputs["exportError"] = str(exc)

    if share_code:
        sc_path = os.path.join(exp_dir, "cloud_transfer_code.txt")
        save_atomic_fsync(sc_path, (share_code + "\n").encode("utf-8"))
        outputs["cloudCodePath"] = sc_path
        outputs["cloudShareCode"] = share_code

    # Markdown report + plain BIOS cheat-sheet + offline HTML dashboard
    md_path = os.path.join(rep_dir, "FINAL_REPORT.md")
    txt_path = os.path.join(rep_dir, "BIOS_CHEAT_SHEET.txt")
    html_path = os.path.join(rep_dir, "dashboard.html")

    ab = _compute_ab_deltas(state)
    elapsed_sec = resolve_state_elapsed_seconds(state, live_running=False)
    run_time_str = format_elapsed_human(elapsed_sec) if elapsed_sec > 0.0 else ""
    csum = summarize_crash_counts(state)
    if csum["allCoreHardCrashes"] > 0:
        crash_desc = (
            f"{csum['totalHardCrashes']} "
            f"({csum['perCoreHardCrashes']} single-core, {csum['allCoreHardCrashes']} all-core combined)"
        )
    else:
        crash_desc = str(csum["totalHardCrashes"])
    sec_num = 1
    md_lines = [
        "# Undervolty USB — Layer-0 AM5 Per-Core Undervolt Report",
        "",
        f"- **Generated (UTC):** {export_now_iso}",
        f"- **Status:** `{status}` | **Profile:** `{state.get('profileName', 'Standard')}` | **Safety Buffer:** `+{state.get('safetyBufferCo', 2)}`",
        f"- **CPU:** {hw.get('cpuName', 'AMD Ryzen AM5')} (`{hw.get('archGeneration', 'AM5')}` / `{hw.get('codeName', '')}`, {hw.get('physicalCores', 0)}C, {hw.get('ccds', 1)} CCD, CPUID `{hw.get('cpuid', '')}`)",
        f"- **Motherboard:** {hw.get('mbVendor', '')} {hw.get('mbName', '')} (BIOS `{hw.get('biosVersion', 'N/A')}` | Guide: **{guide['vendor']}**)",
        f"- **NVMe Protection:** RAM-resident Layer-0 Linux (`0` internal NVMe/Windows drives mounted)",
    ]
    if run_time_str:
        md_lines.append(f"- **Total Run Time:** `{run_time_str}`")
    lot_rep = state.get("siliconLottery") if isinstance(state.get("siliconLottery"), dict) else None
    if lot_rep and lot_rep.get("tier") and lot_rep.get("percentile") is not None:
        md_lines.append(
            f"- **Silicon Lottery Rank:** **{lot_rep['tier']}** (`{lot_rep['percentile']}th` percentile, Top `{max(1, 100 - int(lot_rep['percentile']))}%` — {lot_rep.get('cohort', 'AM5 Reference Cohort')})"
        )
    ab_reason_rep = str(state.get("abortReason") or "").strip()
    ab_cat_rep = str(state.get("abortCategory") or "").strip()
    if status.startswith("ABORTED") and ab_reason_rep:
        md_lines.append(f"- **Abort Reason (`{ab_cat_rep or status}`):** {ab_reason_rep}")
    md_lines.extend([
        f"- **Hard Crashes Recovered:** {crash_desc}",
        "",
        f"## {sec_num}. Per-Core Curve Optimizer Table (Enter in UEFI BIOS)",
        "",
        "| Core | CCD | Slot | CPPC | Rough | Stretch Knee | Deep | Combined | **Final CO** | BIOS Entry | Crashes |",
        "|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|",
    ])
    sec_num += 1
    txt_lines = [
        "==============================================================",
        "  UNDERVOLTY USB — AM5 UEFI BIOS POCKET CHEAT SHEET",
        "==============================================================",
        f"CPU:        {hw.get('cpuName', 'AMD Ryzen AM5')}",
        f"Board:      {guide['vendor']} ({hw.get('mbName', '')})",
        f"BIOS Key:   {guide['entryKey']}",
        f"PBO Path:   {guide['pboPath']}",
        f"CO Path:    {guide['coPath']}",
        f"Save & Exit:{guide['saveKey']}",
    ]
    if run_time_str:
        txt_lines.append(f"Run Time:   {run_time_str}  |  Crashes: {crash_desc}")
    if status.startswith("ABORTED") and ab_reason_rep:
        txt_lines.append(f"ABORTED:    [{ab_cat_rep or status}] {ab_reason_rep}")
    txt_lines.append("--------------------------------------------------------------")
    cores_map = state.get("cores") or {}
    for i in range(int(hw.get("physicalCores", len(cores_map)))):
        c = cores_map.get(str(i)) or {}
        fin = c.get("finalRecommendedCo")
        bios_entry = "Unverified" if fin is None else (f"Negative {abs(int(fin))}" if int(fin) <= 0 else f"Positive {int(fin)}")
        md_lines.append(
            f"| Core {i} | CCD {c.get('ccd', 0)} | {c.get('physicalSlot', i)} | {c.get('cppcPerfRank', 0)} | "
            f"{c.get('roughLimit', '—')} | {c.get('perfKnee', '—')} | {c.get('deepIsolatedLimit', '—')} | "
            f"{c.get('combinedLimit', '—')} | **{fin if fin is not None else '—'}** | {bios_entry} | {c.get('hardCrashes', 0)} |"
        )
        txt_lines.append(f"  Core {i:2d} (CCD {c.get('ccd', 0)}): {bios_entry:<14s}  [CO = {fin}]")

    if cs.get("tuned") and cs.get("spec"):
        md_lines.extend(["", f"## {sec_num}. Zen 5 Curve Shaper", "", f"- **Spec:** `{cs['spec']}`", f"- **BIOS Path:** {guide['csPath']}"])
        sec_num += 1
        txt_lines.extend(["--------------------------------------------------------------", f"Curve Shaper: {cs['spec']}", f"CS Path:      {guide['csPath']}"])

    if ab:
        md_lines.extend([
            "",
            f"## {sec_num}. A/B Benchmark Summary (Stock CO=0 vs Tuned)",
            "",
            f"- **All-Core Throughput:** `{ab['baseAllCoreOps']:.0f}` -> `{ab['finalAllCoreOps']:.0f}` ops/s (**{ab['allCoreDeltaPct']:+.2f}%**)",
            f"- **Avg Effective Clock:** `{ab['baseEffMhz']:.0f} MHz` -> `{ab['finalEffMhz']:.0f} MHz` (**{ab['effMhzDelta']:+.0f} MHz**)",
            f"- **Peak Temperature:** `{ab['baseTempC']:.1f}°C` -> `{ab['finalTempC']:.1f}°C` (**{ab['tempDeltaC']:+.1f}°C**)",
        ])
        sec_num += 1
        if ab.get("hasSingleCore"):
            sc_mhz_part = (
                f" | `{ab['baseSingleEffMhz']:.0f} MHz` -> `{ab['finalSingleEffMhz']:.0f} MHz` (**{ab['singleEffMhzDelta']:+.0f} MHz**)"
                if ab.get("baseSingleEffMhz", 0.0) > 0.0 and ab.get("finalSingleEffMhz", 0.0) > 0.0
                else ""
            )
            md_lines.append(
                f"- **Single-Core (Core {ab['singleCoreIndex']}, CCD {ab['singleCoreCcd']}):** "
                f"`{ab['baseSingleCoreOps']:.0f}` -> `{ab['finalSingleCoreOps']:.0f}` ops/s (**{ab['singleCoreDeltaPct']:+.2f}%**){sc_mhz_part}"
            )
        if ab.get("peakSingleCoreMhz", 0.0) > 0.0:
            pk_delta = (
                f" (`{ab['basePeakSingleCoreMhz']:.1f} MHz` -> `{ab['peakSingleCoreMhz']:.1f} MHz`, **{ab['peakSingleCoreDeltaMhz']:+.1f} MHz**)"
                if ab.get("basePeakSingleCoreMhz", 0.0) > 0.0
                else ""
            )
            md_lines.append(
                f"- **Peak Single-Core Boost (Core {ab['peakSingleCoreIndex']}, CCD {ab['peakSingleCoreCcd']}):** "
                f"`{ab['peakSingleCoreMhz']:.1f} MHz`{pk_delta}"
            )
        if ab.get("curveShaperSpec"):
            md_lines.append(f"- **Curve Shaper Applied:** `{ab['curveShaperSpec']}`")
        if ab.get("loadVidDeltaMv") is not None and ab.get("baseLoadVidV") and ab.get("finalLoadVidV"):
            md_lines.append(
                f"- **All-Core Load VID:** `{ab['baseLoadVidV']:.3f} V` -> `{ab['finalLoadVidV']:.3f} V` (**{ab['loadVidDeltaMv']:+.0f} mV**)"
            )
        txt_lines.extend([
            "--------------------------------------------------------------",
            f"A/B All-Core Gain: {ab['allCoreDeltaPct']:+.2f}%  |  Clock: {ab['effMhzDelta']:+.0f} MHz  |  Temp Delta: {ab['tempDeltaC']:+.1f} C"
            + (f"  |  VID: {ab['loadVidDeltaMv']:+.0f} mV" if ab.get("loadVidDeltaMv") is not None else ""),
        ])
        if ab.get("hasSingleCore"):
            pk_txt = (
                f"  |  Peak Boost: {ab['peakSingleCoreMhz']:.0f} MHz (C{ab['peakSingleCoreIndex']})"
                if ab.get("peakSingleCoreMhz", 0.0) > 0.0
                else ""
            )
            txt_lines.append(
                f"A/B Single-Core (C{ab['singleCoreIndex']}): {ab['singleCoreDeltaPct']:+.2f}%  |  Clock: {ab['singleEffMhzDelta']:+.0f} MHz{pk_txt}"
            )

    if uv1_code:
        md_lines.extend(["", f"## {sec_num}. Transfer to Windows Undervolty or Phone", "", f"- **Offline Transfer Code (`UV1`):** `{uv1_code}`", f"- **Phone BIOS Cheat-Sheet URL:** {bios_url}"])
        sec_num += 1
        txt_lines.extend(["--------------------------------------------------------------", f"UV1 Code:   {uv1_code}", f"Phone BIOS: {bios_url}"])
    if share_code:
        md_lines.append(f"- **Cloud Transfer Code (8-char):** `{share_code}`")
        txt_lines.append(f"Cloud Code: {share_code}")

    save_atomic_fsync(md_path, ("\n".join(md_lines) + "\n").encode("utf-8"))
    save_atomic_fsync(txt_path, ("\n".join(txt_lines) + "\n").encode("utf-8"))
    outputs["markdownReportPath"] = md_path
    outputs["biosTextPath"] = txt_path

    # Self-contained offline HTML dashboard
    rows_html = []
    for i in range(int(hw.get("physicalCores", len(cores_map)))):
        c = cores_map.get(str(i)) or {}
        fin = c.get("finalRecommendedCo")
        bios_entry = "Unverified" if fin is None else (f"Negative {abs(int(fin))}" if int(fin) <= 0 else f"Positive {int(fin)}")
        rows_html.append(
            f"<tr><td>Core {i}</td><td>CCD {c.get('ccd',0)}</td><td>{c.get('cppcPerfRank',0)}</td>"
            f"<td><b>{fin if fin is not None else '—'}</b></td><td>{html.escape(bios_entry)}</td>"
            f"<td>{c.get('hardCrashes',0)}</td></tr>"
        )
    ab_html = ""
    if ab:
        sc_html = ""
        if ab.get("hasSingleCore"):
            sc_mhz_html = (
                f" ({ab['baseSingleEffMhz']:.0f} &rarr; {ab['finalSingleEffMhz']:.0f} MHz, <b>{ab['singleEffMhzDelta']:+.0f} MHz</b>)"
                if ab.get("baseSingleEffMhz", 0.0) > 0.0 and ab.get("finalSingleEffMhz", 0.0) > 0.0
                else ""
            )
            sc_html = (
                f"<p>Single-Core (Core {ab['singleCoreIndex']}, CCD {ab['singleCoreCcd']}): "
                f"<b>{ab['singleCoreDeltaPct']:+.2f}%</b>{sc_mhz_html}</p>"
            )
        pk_html = ""
        if ab.get("peakSingleCoreMhz", 0.0) > 0.0:
            pk_html = (
                f"<p>Peak Single-Core Boost (Core {ab['peakSingleCoreIndex']}, CCD {ab['peakSingleCoreCcd']}): "
                f"<b>{ab['peakSingleCoreMhz']:.1f} MHz</b></p>"
            )
        vid_html = (
            f" | Load VID: <b>{ab['loadVidDeltaMv']:+.0f} mV</b> ({ab['baseLoadVidV']:.3f} &rarr; {ab['finalLoadVidV']:.3f} V)"
            if ab.get("loadVidDeltaMv") is not None and ab.get("baseLoadVidV") and ab.get("finalLoadVidV")
            else ""
        )
        ab_html = (
            f"<div class='card'><h2>A/B Benchmark Summary (Stock CO=0 vs Tuned)</h2>"
            f"<p>All-Core Throughput: <b>{ab['allCoreDeltaPct']:+.2f}%</b> | "
            f"Effective Clock: <b>{ab['effMhzDelta']:+.0f} MHz</b> ({ab['baseEffMhz']:.0f} &rarr; {ab['finalEffMhz']:.0f} MHz) | "
            f"Peak Temp: <b>{ab['tempDeltaC']:+.1f} &deg;C</b> ({ab['baseTempC']:.1f} &rarr; {ab['finalTempC']:.1f} &deg;C){vid_html}</p>"
            f"{sc_html}{pk_html}</div>"
        )
    cs_html = (
        f"<div class='card'><h2>Zen 5 Curve Shaper</h2>"
        f"<p><b>Spec:</b> <code>{html.escape(str(cs['spec']))}</code></p>"
        f"<p><b>BIOS Path:</b> {html.escape(guide['csPath'])}</p></div>"
    ) if (cs.get("tuned") and cs.get("spec") and not status.startswith("ABORTED")) else ""
    lot_html = (
        f" | <b>Silicon Lottery:</b> {html.escape(str(lot_rep['tier']))} ({int(lot_rep['percentile'])}th pct)"
        if (lot_rep and lot_rep.get("tier") and lot_rep.get("percentile") is not None and not status.startswith("ABORTED"))
        else ""
    )
    ab_reason_html = (
        f"<div class='card' style='border-color:#ef4444;background:#2a1215;'>"
        f"<h2 style='color:#fca5a5;'>Run Aborted ({html.escape(ab_cat_rep or status)}) — SMU Reset to Safe CO=0</h2>"
        f"<p style='color:#fecaca;word-break:break-word;'>{html.escape(ab_reason_rep)}</p></div>"
    ) if (status.startswith("ABORTED") and ab_reason_rep) else ""
    qr_html = f"<div class='card'><h2>Phone BIOS Cheat-Sheet QR</h2>{bios_svg}<p><small>{html.escape(bios_url)}</small></p></div>" if bios_svg else ""
    uv1_html = f"<div class='card'><h2>Windows Import Code (UV1)</h2><code>{html.escape(uv1_code)}</code></div>" if uv1_code else ""
    doc_html = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Undervolty USB Report</title>
<style>
body{{font-family:system-ui,-apple-system,sans-serif;background:#0b1020;color:#e8eefc;margin:0;padding:20px;}}
.wrap{{max-width:960px;margin:0 auto;}} .card{{background:#141b33;border:1px solid #26335c;border-radius:12px;padding:16px;margin-bottom:16px;}}
h1,h2{{margin-top:0;color:#7dd3fc;}} table{{width:100%;border-collapse:collapse;}} th,td{{padding:8px 10px;border-bottom:1px solid #26335c;text-align:left;}}
code{{display:block;word-break:break-all;background:#090d1a;padding:10px;border-radius:8px;color:#86efac;}}
</style></head><body><div class="wrap">
<div class="card"><h1>Undervolty USB — AM5 Report</h1>
<p><b>CPU:</b> {html.escape(str(hw.get('cpuName','')))} | <b>Status:</b> {html.escape(status)} | <b>Board:</b> {html.escape(guide['vendor'])} {html.escape(str(hw.get('mbName','')))}{f" | <b>Run Time:</b> {html.escape(run_time_str)}" if run_time_str else ""} | <b>Crashes:</b> {html.escape(crash_desc)}{lot_html}</p>
<p><b>BIOS CO Path:</b> {html.escape(guide['coPath'])}</p></div>
{ab_reason_html}{ab_html}{cs_html}
<div class="card"><h2>Per-Core Curve Optimizer</h2><table><thead><tr><th>Core</th><th>CCD</th><th>CPPC</th><th>Final CO</th><th>BIOS Entry</th><th>Crashes</th></tr></thead>
<tbody>{"".join(rows_html)}</tbody></table></div>
{qr_html}{uv1_html}
</div></body></html>"""
    save_atomic_fsync(html_path, doc_html.encode("utf-8"))
    outputs["htmlReportPath"] = html_path

    # Write .uvprofile.json LAST so embedded state carries fresh updatedUtc and complete clean exports metadata!
    if prof_preview is not None and prof_path and "exportError" not in outputs:
        try:
            prof_final = build_uvprofile_object(
                state,
                saved_utc=export_now_iso,
                clean_exports=outputs,
            )
            prof_final["id"] = prof_preview["id"]
            save_atomic_fsync(prof_path, json.dumps(prof_final, indent=2).encode("utf-8"))

            # Upsert into non-overwriting USB campaign history (UVDATA/undervolty/state/run_history.json)
            if status == "COMPLETED":
                hist_dir = os.path.join(data_root, "state")
                os.makedirs(hist_dir, exist_ok=True)
                hist_path = os.path.join(hist_dir, "run_history.json")
                hist_list: List[Dict[str, Any]] = []
                if os.path.isfile(hist_path):
                    try:
                        with open(hist_path, "r", encoding="utf-8") as hf:
                            raw_h = json.load(hf)
                        if isinstance(raw_h, list):
                            hist_list = [x for x in raw_h if isinstance(x, dict)]
                    except Exception:
                        hist_list = []
                entry_key = (
                    str(prof_final.get("cpuid") or ""),
                    str(state.get("completedUtc") or ""),
                    str(prof_final.get("tuningProfile") or ""),
                    str(prof_final.get("coSummary") or ""),
                )
                hist_entry = {
                    "id": prof_final["id"],
                    "name": prof_final["name"],
                    "completedUtc": str(state.get("completedUtc") or export_now_iso),
                    "updatedUtc": export_now_iso,
                    "cpuName": prof_final["cpuName"],
                    "cpuid": prof_final["cpuid"],
                    "physicalCores": prof_final["physicalCores"],
                    "profileName": prof_final["tuningProfile"],
                    "avgCo": prof_final["avgCo"],
                    "minCo": prof_final["minCo"],
                    "maxCo": prof_final["maxCo"],
                    "coSummary": prof_final["coSummary"],
                    "curveShaperSpec": str(cs.get("spec") or "") if cs.get("tuned") else "",
                    "lotteryTier": prof_final.get("lotteryTier") or "",
                    "lotteryPercentile": prof_final.get("lotteryPercentile"),
                    "allCoreDeltaPct": ab.get("allCoreDeltaPct") if isinstance(ab, dict) else None,
                    "effMhzDelta": ab.get("effMhzDelta") if isinstance(ab, dict) else None,
                    "tempDeltaC": ab.get("tempDeltaC") if isinstance(ab, dict) else None,
                    "peakSingleCoreMhz": ab.get("peakSingleCoreMhz") if isinstance(ab, dict) else None,
                    "profilePath": prof_path,
                }
                replaced = False
                for idx_h, old_h in enumerate(hist_list):
                    old_key = (
                        str(old_h.get("cpuid") or ""),
                        str(old_h.get("completedUtc") or ""),
                        str(old_h.get("profileName") or ""),
                        str(old_h.get("coSummary") or ""),
                    )
                    if old_key == entry_key:
                        hist_list[idx_h] = hist_entry
                        replaced = True
                        break
                if not replaced:
                    hist_list.append(hist_entry)
                save_atomic_fsync(hist_path, json.dumps(hist_list[-100:], indent=2).encode("utf-8"))
                outputs["runHistoryPath"] = hist_path
        except Exception as exc:
            outputs["exportError"] = str(exc)

    return outputs


def compute_ab_summary(state: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    """Compute canonical Stock (CO=0) vs. Tuned all-core + top single-core + peak boost A/B benchmark deltas."""
    if not isinstance(state, dict):
        return None
    base = state.get("baseline") or {}
    fin = state.get("finalBench") or {}
    b_ac = base.get("allCoreBench") or {}
    f_ac = fin.get("allCoreBench") or {}
    b_ops = float(b_ac.get("totalScoreOpsPerSec") or b_ac.get("scoreOpsPerSec") or 0.0)
    f_ops = float(f_ac.get("totalScoreOpsPerSec") or f_ac.get("scoreOpsPerSec") or 0.0)
    if b_ops <= 0.0 or f_ops <= 0.0:
        return None
    b_temp = float(b_ac.get("peakTempC") or 0.0)
    f_temp = float(f_ac.get("peakTempC") or 0.0)
    b_eff = float(b_ac.get("effectiveMhz") or 0.0)
    f_eff = float(f_ac.get("effectiveMhz") or 0.0)

    # Resolve top single-core comparison (preferring explicit singleCoreBench, with legacy perCoreBench fallback)
    cores_map = state.get("cores") or {}
    sc_core = fin.get("topBoostCore")
    if sc_core is None:
        sc_core = (fin.get("singleCoreBench") or {}).get("core")
    if sc_core is None:
        sc_core = select_top_boost_core(state)
    sc_core = int(sc_core)

    b_sc_direct = base.get("singleCoreBench") if isinstance(base.get("singleCoreBench"), dict) else None
    f_sc_direct = fin.get("singleCoreBench") if isinstance(fin.get("singleCoreBench"), dict) else None
    b_pc = base.get("perCoreBench") if isinstance(base.get("perCoreBench"), dict) else {}
    f_pc = fin.get("perCoreBench") if isinstance(fin.get("perCoreBench"), dict) else {}

    b_sc = b_sc_direct if (b_sc_direct and int(b_sc_direct.get("core", sc_core)) == sc_core) else (b_pc.get(str(sc_core)) or b_sc_direct)
    f_sc = f_sc_direct if (f_sc_direct and int(f_sc_direct.get("core", sc_core)) == sc_core) else (f_pc.get(str(sc_core)) or f_sc_direct)

    b_sc_ops = float((b_sc or {}).get("totalScoreOpsPerSec") or (b_sc or {}).get("scoreOpsPerSec") or 0.0)
    f_sc_ops = float((f_sc or {}).get("totalScoreOpsPerSec") or (f_sc or {}).get("scoreOpsPerSec") or 0.0)
    has_sc = bool(b_sc_ops > 0.0 and f_sc_ops > 0.0)
    b_sc_eff = float((b_sc or {}).get("effectiveMhz") or 0.0)
    f_sc_eff = float((f_sc or {}).get("effectiveMhz") or 0.0)
    b_sc_temp = float((b_sc or {}).get("peakTempC") or 0.0)
    f_sc_temp = float((f_sc or {}).get("peakTempC") or 0.0)

    # Scan peak single-core boost across top-CPPC core, peakBoostCore, and all tuned perCoreBench entries
    peak_candidates: Dict[int, Dict[str, Any]] = {}
    for k, entry in f_pc.items():
        if isinstance(entry, dict):
            try:
                peak_candidates[int(k)] = entry
            except (TypeError, ValueError):
                pass
    if isinstance(f_sc_direct, dict):
        peak_candidates[sc_core] = f_sc_direct
    f_pk_direct = fin.get("peakBoostBench") if isinstance(fin.get("peakBoostBench"), dict) else None
    if f_pk_direct is not None and f_pk_direct.get("core") is not None:
        peak_candidates[int(f_pk_direct["core"])] = f_pk_direct

    peak_sc_mhz = 0.0
    peak_sc_rep = 0.0
    peak_sc_core = sc_core
    for cid_p, entry_p in sorted(peak_candidates.items()):
        p_eff = max(
            float(entry_p.get("peakEffectiveMhz") or 0.0),
            float(entry_p.get("effectiveMhz") or 0.0),
        )
        raw_rep = max(
            float(entry_p.get("peakReportedMhz") or 0.0),
            float(entry_p.get("reportedMhz") or 0.0),
        )
        p_rep = raw_rep if raw_rep > 0.0 else p_eff
        if p_eff > peak_sc_mhz:
            peak_sc_mhz = p_eff
            peak_sc_rep = p_rep
            peak_sc_core = cid_p

    b_pk_entry = b_pc.get(str(peak_sc_core))
    if b_pk_entry is None and peak_sc_core == sc_core:
        b_pk_entry = b_sc
    base_peak_sc_mhz = max(
        float((b_pk_entry or {}).get("peakEffectiveMhz") or 0.0),
        float((b_pk_entry or {}).get("effectiveMhz") or 0.0),
    )

    def _valid_vid(obj: Optional[Dict[str, Any]]) -> Optional[float]:
        if not isinstance(obj, dict):
            return None
        v = obj.get("loadVidV")
        if v is None:
            raw_v = obj.get("hwVidRaw")
            if raw_v is not None and 51 <= int(raw_v) <= 281:
                v = 0.245 + int(raw_v) * 0.005
        if v is None:
            return None
        vf = float(v)
        return round(vf, 3) if (0.50 <= vf <= 1.65) else None

    def _valid_temp(obj: Optional[Dict[str, Any]], key: str) -> Optional[float]:
        if not isinstance(obj, dict) or obj.get(key) is None:
            return None
        tf = float(obj[key])
        return round(tf, 1) if (-10.0 <= tf <= 135.0) else None

    b_vid = _valid_vid(b_ac)
    f_vid = _valid_vid(f_ac)
    vid_delta_mv = round((f_vid - b_vid) * 1000.0, 1) if (b_vid is not None and f_vid is not None) else None
    b_ccd0 = _valid_temp(b_ac, "ccd0TempC")
    f_ccd0 = _valid_temp(f_ac, "ccd0TempC")
    b_ccd1 = _valid_temp(b_ac, "ccd1TempC")
    f_ccd1 = _valid_temp(f_ac, "ccd1TempC")

    sc_meta = cores_map.get(str(sc_core)) or {}
    pk_meta = cores_map.get(str(peak_sc_core)) or {}
    cs_obj = state.get("curveShaper") or {}
    cs_spec = str(
        fin.get("appliedCurveShaperSpec")
        or (cs_obj.get("spec") if cs_obj.get("tuned") else "")
        or ""
    ).strip()

    res_ab: Dict[str, Any] = {
        "baseAllCoreOps": round(b_ops, 1),
        "finalAllCoreOps": round(f_ops, 1),
        "allCoreDeltaPct": round(((f_ops - b_ops) / b_ops) * 100.0, 2),
        "baseTempC": round(b_temp, 1),
        "finalTempC": round(f_temp, 1),
        "tempDeltaC": round(f_temp - b_temp, 1),
        "baseEffMhz": round(b_eff, 1),
        "finalEffMhz": round(f_eff, 1),
        "effMhzDelta": round(f_eff - b_eff, 1),
        "hasSingleCore": has_sc,
        "singleCoreIndex": sc_core,
        "singleCoreCcd": int(sc_meta.get("ccd", 0)),
        "singleCoreCppc": int(sc_meta.get("cppcPerfRank", 0)),
        "baseSingleCoreOps": round(b_sc_ops, 1),
        "finalSingleCoreOps": round(f_sc_ops, 1),
        "singleCoreDeltaPct": round(((f_sc_ops - b_sc_ops) / b_sc_ops) * 100.0, 2) if has_sc else 0.0,
        "baseSingleEffMhz": round(b_sc_eff, 1),
        "finalSingleEffMhz": round(f_sc_eff, 1),
        "singleEffMhzDelta": round(f_sc_eff - b_sc_eff, 1) if has_sc else 0.0,
        "baseSingleTempC": round(b_sc_temp, 1),
        "finalSingleTempC": round(f_sc_temp, 1),
        "singleTempDeltaC": round(f_sc_temp - b_sc_temp, 1) if has_sc else 0.0,
        "peakSingleCoreMhz": round(peak_sc_mhz, 1),
        "peakSingleCoreReportedMhz": round(peak_sc_rep, 1),
        "peakSingleCoreIndex": peak_sc_core,
        "peakSingleCoreCcd": int(pk_meta.get("ccd", 0)),
        "basePeakSingleCoreMhz": round(base_peak_sc_mhz, 1),
        "peakSingleCoreDeltaMhz": round(peak_sc_mhz - base_peak_sc_mhz, 1) if (peak_sc_mhz > 0.0 and base_peak_sc_mhz > 0.0) else 0.0,
        "curveShaperSpec": cs_spec,
        "benchmarkedUtc": str(fin.get("benchmarkedUtc") or state.get("completedUtc") or ""),
    }
    if b_vid is not None:
        res_ab["baseLoadVidV"] = b_vid
    if f_vid is not None:
        res_ab["finalLoadVidV"] = f_vid
    if vid_delta_mv is not None:
        res_ab["loadVidDeltaMv"] = vid_delta_mv
    if b_ccd0 is not None:
        res_ab["baseCcd0TempC"] = b_ccd0
    if f_ccd0 is not None:
        res_ab["finalCcd0TempC"] = f_ccd0
    if b_ccd1 is not None:
        res_ab["baseCcd1TempC"] = b_ccd1
    if f_ccd1 is not None:
        res_ab["finalCcd1TempC"] = f_ccd1
    return res_ab


def _compute_ab_deltas(state: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    return compute_ab_summary(state)

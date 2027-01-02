#!/usr/bin/env python3
"""Undervolty USB — Linux GPU Hardware Control, Telemetry, XID Fault Monitor & .uvgpu.json Bridge.

Zero external Python dependencies (pure stdlib + ctypes + /sys/bus/pci/devices + /dev/kmsg).
Supports:
  - Discrete NVIDIA (0x10de, including Blackwell RTX 5080 0x2c02) and AMD (0x1002) PCI enumeration.
  - Full NVIDIA NVML live control & telemetry via ctypes libnvidia-ml.so.1:
      * Official Blackwell ABI nvmlClockOffset_v1_t (24 bytes, version = 0x01000018,
        type=0 Graphics / type=2 Memory, pstate=0) via nvmlDeviceGetClockOffsets /
        nvmlDeviceSetClockOffsets (with legacy GPC/MEM offset fallback).
      * Locked clocks (nvmlDeviceSetGpuLockedClocks / nvmlDeviceResetGpuLockedClocks),
        power limit control (nvmlDeviceSetPowerManagementLimit), persistence mode,
        live clocks, power draw, temperature, fan, P-state, utilization & throttle reasons.
      * Clean NVML session refresh & bounded post-fault driver recovery.
  - Full AMD amdgpu sysfs native control & telemetry (pp_od_clk_voltage OD_SCLK,
    OD_VDDGFX_OFFSET, hwmon power1_cap / in0_input core mV / temp1_input / power1_average).
  - Linux kernel XID / amdgpu GPU-reset detector (Linux equivalent of Windows Display Event 4101).
  - Goal Preset math (SweetSpot / Quiet / MaxFps), Tune Profiles (Quick / Standard / Overnight /
    SelfTest), Stock-vs-Tuned Delta computation, and 100% schemaVersion 1 .uvgpu.json export
    compatible with Windows UndervoltyApp & GpuTuner.ps1.
"""

from __future__ import annotations

import ctypes
import glob
import json
import os
import re
import subprocess
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

from undervolty_transfer import (
    sanitize_no_paths,
    sanitize_slug,
    save_atomic_fsync,
    utc_now_iso,
)

# Empirical NVIDIA NVML constants (verified live on Blackwell RTX 5080 10DE:2C02)
NVML_SUCCESS = 0
NVML_ERROR_INVALID_ARGUMENT = 2
NVML_ERROR_NOT_SUPPORTED = 3
NVML_ERROR_NO_PERMISSION = 4
NVML_ERROR_GPU_IS_LOST = 15
NVML_CLOCK_GRAPHICS = 0
NVML_CLOCK_SM = 1
NVML_CLOCK_MEM = 2
NVML_PSTATE_0 = 0
NVML_TEMPERATURE_GPU = 0
MIN_IDLE_LOCKED_CLOCK_MHZ = 210

PCI_VENDOR_NVIDIA = "10de"
PCI_VENDOR_AMD = "1002"

GPU_RUNTIME_MOUNT = "/opt/undervolty/gpu-runtime"
DEFAULT_GPUSTRESS_BIN = "/usr/local/bin/uv-gpustress"

KNOWN_NVIDIA_PCI_NAMES: Dict[str, Tuple[str, str]] = {
    "2b85": ("NVIDIA GeForce RTX 5090", "Blackwell"),
    "2c02": ("NVIDIA GeForce RTX 5080", "Blackwell"),
    "2c05": ("NVIDIA GeForce RTX 5070 Ti", "Blackwell"),
    "2f04": ("NVIDIA GeForce RTX 5070", "Blackwell"),
    "2684": ("NVIDIA GeForce RTX 4090", "Ada Lovelace"),
    "2702": ("NVIDIA GeForce RTX 4080 SUPER", "Ada Lovelace"),
    "2704": ("NVIDIA GeForce RTX 4080", "Ada Lovelace"),
    "2705": ("NVIDIA GeForce RTX 4070 Ti SUPER", "Ada Lovelace"),
    "2782": ("NVIDIA GeForce RTX 4070 Ti", "Ada Lovelace"),
    "2783": ("NVIDIA GeForce RTX 4070 SUPER", "Ada Lovelace"),
    "2786": ("NVIDIA GeForce RTX 4070", "Ada Lovelace"),
    "2204": ("NVIDIA GeForce RTX 3090", "Ampere"),
    "2206": ("NVIDIA GeForce RTX 3080", "Ampere"),
}

KNOWN_AMD_PCI_NAMES: Dict[str, Tuple[str, str]] = {
    "7550": ("AMD Radeon RX 9070 / 9070 XT", "RDNA 4"),
    "744c": ("AMD Radeon RX 7900 XTX / XT", "RDNA 3"),
    "747e": ("AMD Radeon RX 7800 XT", "RDNA 3"),
    "7480": ("AMD Radeon RX 7600", "RDNA 3"),
    "73bf": ("AMD Radeon RX 6800 / 6900 XT", "RDNA 2"),
    "164e": ("AMD Raphael AM5 Integrated Graphics", "RDNA 2 iGPU"),
    "13c0": ("AMD Granite Ridge AM5 Integrated Graphics", "RDNA 2 iGPU"),
    "15bf": ("AMD Phoenix AM5 Integrated Graphics", "RDNA 3 iGPU"),
    "15c8": ("AMD Phoenix2 AM5 Integrated Graphics", "RDNA 3 iGPU"),
}

KNOWN_AMD_IGPU_IDS = {"164e", "13c0", "15bf", "15c8"}

# NVIDIA Xid codes indicating GPU engine fault, memory page fault, ECC DBE, or bus loss
NVIDIA_FAULT_XIDS = {13, 31, 32, 43, 45, 48, 61, 62, 63, 64, 69, 79, 94, 95, 119, 120}
NVIDIA_FATAL_BUS_XIDS = {79, 119, 120}

_RE_DMESG_TS = re.compile(r"^\[\s*(\d+\.\d+)\]\s*(.*)$")
_RE_KMSG_LINE = re.compile(r"^\d+,\d+,(\d+),[^;]*;(.*)$")
_RE_NVRM_XID = re.compile(r"NVRM:\s*Xid\s*\([^)]*\):\s*(\d+)\b", re.I)
_RE_AMDGPU_RESET = re.compile(r"amdgpu[^:]*:.*\b(GPU reset|ring\s+\S+\s+timeout|failed to recover)\b", re.I)


class NvmlClockOffsetV1(ctypes.Structure):
    """Official versioned nvmlClockOffset_v1_t C struct (24 bytes, version = 0x01000018)."""

    _fields_ = [
        ("version", ctypes.c_uint32),
        ("type", ctypes.c_uint32),
        ("pstate", ctypes.c_uint32),
        ("clockOffsetMHz", ctypes.c_int32),
        ("minClockOffsetMHz", ctypes.c_int32),
        ("maxClockOffsetMHz", ctypes.c_int32),
    ]


class NvmlUtilization(ctypes.Structure):
    _fields_ = [
        ("gpu", ctypes.c_uint32),
        ("memory", ctypes.c_uint32),
    ]


class NvmlPciInfoV3(ctypes.Structure):
    _fields_ = [
        ("busIdLegacy", ctypes.c_char * 16),
        ("domain", ctypes.c_uint32),
        ("bus", ctypes.c_uint32),
        ("device", ctypes.c_uint32),
        ("pciDeviceId", ctypes.c_uint32),
        ("pciSubSystemId", ctypes.c_uint32),
        ("busId", ctypes.c_char * 32),
    ]


NVML_CLOCK_OFFSET_V1_SIZE = ctypes.sizeof(NvmlClockOffsetV1)
NVML_CLOCK_OFFSET_V1_VERSION = (1 << 24) | NVML_CLOCK_OFFSET_V1_SIZE  # 0x01000018


# ============================================================================
# Goal Presets, Tune Profiles & Metric Deltas (Exact Parity with GpuModels.cs)
# ============================================================================

GPU_GOAL_PRESETS = ("SweetSpot", "Quiet", "MaxFps")
GPU_TUNE_PROFILES = ("Quick", "Standard", "Overnight", "SelfTest")


def normalize_gpu_goal_preset(value: Any) -> str:
    v = str(value or "").strip().lower()
    if not v:
        return "SweetSpot"
    if "quiet" in v or "efficien" in v:
        return "Quiet"
    if ("max" in v and "fps" in v) or "overclock" in v or v == "maxfps":
        return "MaxFps"
    return "SweetSpot"


def get_gpu_goal_display_name(preset: Any) -> str:
    norm = normalize_gpu_goal_preset(preset)
    if norm == "Quiet":
        return "Quiet / Max Efficiency"
    if norm == "MaxFps":
        return "Max FPS Overclock"
    return "Sweet-Spot Undervolt"


def normalize_gpu_tune_profile(value: Any) -> str:
    v = str(value or "").strip().lower()
    if v == "quick":
        return "Quick"
    if v == "overnight":
        return "Overnight"
    if v == "selftest":
        return "SelfTest"
    return "Standard"


def round_to_15mhz(mhz: float) -> int:
    return max(300, int(round(float(mhz) / 15.0)) * 15)


def compute_gpu_preset_targets(
    preset: str,
    caps: Optional[Dict[str, Any]],
    stock_sustained_mhz: int,
) -> Tuple[Optional[int], Optional[float], Optional[float]]:
    """Compute (targetMaxLockedMhz, targetPowerWatts, targetPowerPct) matching Windows GpuGoalPreset."""
    norm = normalize_gpu_goal_preset(preset)
    c = caps if isinstance(caps, dict) else {}
    max_core = c.get("maxCoreClockMhz")
    if stock_sustained_mhz and int(stock_sustained_mhz) > 0:
        ref_clock = int(stock_sustained_mhz)
    elif max_core and int(max_core) > 0:
        ref_clock = round_to_15mhz(float(max_core) * 0.91)
    else:
        ref_clock = 2820

    def_w = float(c.get("powerLimitDefaultWatts") or 0.0)
    if def_w <= 0.0:
        def_w = 360.0
    pwr_range = c.get("powerLimitRangeWatts")
    if isinstance(pwr_range, (list, tuple)) and len(pwr_range) == 2 and pwr_range[0] and pwr_range[1]:
        min_w = float(pwr_range[0])
        max_w = float(pwr_range[1])
    else:
        min_w = round(def_w * 0.65, 1)
        max_w = def_w

    if norm == "Quiet":
        quiet_cap = max(1500, round_to_15mhz(ref_clock * 0.90))
        quiet_w = max(min_w, min(def_w, round(def_w * 0.80, 1)))
        quiet_pct = round((quiet_w / def_w) * 100.0, 1) if def_w > 0 else 80.0
        return quiet_cap, quiet_w, quiet_pct

    if norm == "MaxFps":
        max_pct = round((max_w / def_w) * 100.0, 1) if def_w > 0 else 100.0
        return None, round(max_w, 1), max_pct

    return round_to_15mhz(ref_clock), round(def_w, 1), 100.0


def compute_gpu_delta_summary(
    stock: Optional[Dict[str, Any]],
    tuned: Optional[Dict[str, Any]],
) -> Dict[str, Any]:
    """Compute Stock-vs-Tuned GPU deltas matching Windows GpuDeltaSummary.Compute."""
    out = {
        "voltageDeltaMv": 0.0,
        "powerDeltaWatts": 0.0,
        "powerDeltaPct": 0.0,
        "tempDeltaC": 0.0,
        "perfDeltaPct": 0.0,
        "clockDeltaMhz": 0,
        "vramBandwidthDeltaPct": 0.0,
    }
    if not isinstance(stock, dict) or not isinstance(tuned, dict):
        return out

    s_mv = float(stock.get("voltageMv") or 0.0)
    t_mv = float(tuned.get("voltageMv") or 0.0)
    if s_mv > 0.0 and t_mv > 0.0:
        out["voltageDeltaMv"] = round(t_mv - s_mv, 1)

    s_w = float(stock.get("powerWatts") or 0.0)
    t_w = float(tuned.get("powerWatts") or 0.0)
    out["powerDeltaWatts"] = round(t_w - s_w, 1)
    if s_w > 0.1:
        out["powerDeltaPct"] = round(((t_w - s_w) / s_w) * 100.0, 1)

    s_t = float(stock.get("tempC") or 0.0)
    t_t = float(tuned.get("tempC") or 0.0)
    out["tempDeltaC"] = round(t_t - s_t, 1)

    out["clockDeltaMhz"] = int(round(float(tuned.get("coreClockMhz") or 0))) - int(round(float(stock.get("coreClockMhz") or 0)))

    perf_sum = 0.0
    perf_w = 0
    s_gf = float(stock.get("computeGflops") or 0.0)
    t_gf = float(tuned.get("computeGflops") or 0.0)
    if s_gf > 0.1 and t_gf > 0.1:
        perf_sum += ((t_gf - s_gf) / s_gf) * 100.0
        perf_w += 1
    s_fps = float(stock.get("renderScoreFps") or 0.0)
    t_fps = float(tuned.get("renderScoreFps") or 0.0)
    if s_fps > 0.1 and t_fps > 0.1:
        perf_sum += ((t_fps - s_fps) / s_fps) * 100.0
        perf_w += 1
    if perf_w > 0:
        out["perfDeltaPct"] = round(perf_sum / perf_w, 2)

    s_bw = float(stock.get("vramBandwidthGbs") or 0.0)
    t_bw = float(tuned.get("vramBandwidthGbs") or 0.0)
    if s_bw > 0.1 and t_bw > 0.1:
        out["vramBandwidthDeltaPct"] = round(((t_bw - s_bw) / s_bw) * 100.0, 2)
    return out


# ============================================================================
# Linux Kernel XID / GPU Reset Detector (Linux Equivalent of Display Event 4101)
# ============================================================================

def get_kernel_uptime_sec() -> float:
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as f:
            parts = f.read().strip().split()
            if parts:
                return float(parts[0])
    except Exception:
        pass
    return time.monotonic()


def _read_dmesg_lines() -> List[str]:
    try:
        cp = subprocess.run(["dmesg"], capture_output=True, text=True, timeout=3, check=False)
        if cp.returncode == 0 and cp.stdout:
            return cp.stdout.splitlines()
    except Exception:
        pass
    return []


def check_kernel_gpu_faults_since(
    since_uptime_sec: float,
    dmesg_lines: Optional[List[str]] = None,
) -> Tuple[bool, bool, str]:
    """Inspect Linux kernel ring buffer since since_uptime_sec for NVIDIA NVRM Xid or amdgpu GPU resets.

    Returns (fault_detected, fatal_bus_drop, detail_message).
    """
    lines = dmesg_lines if dmesg_lines is not None else _read_dmesg_lines()
    for raw in lines:
        ts_sec: Optional[float] = None
        msg = raw
        m_dm = _RE_DMESG_TS.match(raw)
        if m_dm:
            try:
                ts_sec = float(m_dm.group(1))
                msg = m_dm.group(2)
            except ValueError:
                ts_sec = None
        else:
            m_km = _RE_KMSG_LINE.match(raw)
            if m_km:
                try:
                    ts_sec = float(m_km.group(1)) / 1_000_000.0
                    msg = m_km.group(2)
                except ValueError:
                    ts_sec = None

        if ts_sec is not None and ts_sec + 0.05 < since_uptime_sec:
            continue

        m_xid = _RE_NVRM_XID.search(msg)
        if m_xid:
            xid = int(m_xid.group(1))
            if xid in NVIDIA_FAULT_XIDS:
                fatal = xid in NVIDIA_FATAL_BUS_XIDS
                clean = sanitize_no_paths(msg.strip(), 180)
                return True, fatal, f"Linux NVIDIA Xid {xid} detected: {clean}"

        m_amd = _RE_AMDGPU_RESET.search(msg)
        if m_amd:
            clean = sanitize_no_paths(msg.strip(), 180)
            return True, False, f"Linux amdgpu fault detected: {clean}"

    return False, False, ""


# ============================================================================
# PCI Enumeration & AMD amdgpu Sysfs Backend
# ============================================================================

def _read_sysfs_str(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def _read_sysfs_int(path: str) -> Optional[int]:
    s = _read_sysfs_str(path)
    if not s:
        return None
    try:
        return int(s, 0)
    except ValueError:
        return None


def _normalize_hex4(raw: str) -> str:
    s = (raw or "").strip().lower()
    if s.startswith("0x"):
        s = s[2:]
    if not s or not re.fullmatch(r"[0-9a-f]{1,4}", s):
        return ""
    return s.zfill(4)


def lookup_gpu_friendly_name(vendor_hex: str, device_hex: str) -> Tuple[str, str, str, bool]:
    """Return (vendor_label, gpu_name, arch_name, is_discrete) for a PCI vendor/device pair."""
    v = _normalize_hex4(vendor_hex)
    d = _normalize_hex4(device_hex)
    if v == PCI_VENDOR_NVIDIA:
        if d in KNOWN_NVIDIA_PCI_NAMES:
            name, arch = KNOWN_NVIDIA_PCI_NAMES[d]
            return "NVIDIA", name, arch, True
        return "NVIDIA", f"NVIDIA GPU (PCI {v}:{d})", "NVIDIA", True
    if v == PCI_VENDOR_AMD:
        is_igpu = d in KNOWN_AMD_IGPU_IDS
        if d in KNOWN_AMD_PCI_NAMES:
            name, arch = KNOWN_AMD_PCI_NAMES[d]
            return "AMD", name, arch, (not is_igpu)
        return "AMD", f"AMD Radeon GPU (PCI {v}:{d})", "AMD", (not is_igpu)
    return "Unknown", f"PCI GPU ({v}:{d})", "", True


def enumerate_pci_gpus(pci_root: str = "/sys/bus/pci/devices") -> List[Dict[str, Any]]:
    """Enumerate NVIDIA (0x10de) and AMD (0x1002) PCI display controllers and active kernel drivers."""
    gpus: List[Dict[str, Any]] = []
    if not os.path.isdir(pci_root):
        return gpus

    for entry in sorted(os.listdir(pci_root)):
        dev_dir = os.path.join(pci_root, entry)
        if not os.path.isdir(dev_dir):
            continue
        cls_raw = _read_sysfs_str(os.path.join(dev_dir, "class"))
        if not cls_raw:
            continue
        try:
            cls_val = int(cls_raw, 16)
        except ValueError:
            continue
        if ((cls_val >> 16) & 0xFF) != 0x03:
            continue

        vendor_hex = _normalize_hex4(_read_sysfs_str(os.path.join(dev_dir, "vendor")))
        device_hex = _normalize_hex4(_read_sysfs_str(os.path.join(dev_dir, "device")))
        if vendor_hex not in (PCI_VENDOR_NVIDIA, PCI_VENDOR_AMD) or not device_hex:
            continue

        driver_link = os.path.join(dev_dir, "driver")
        active_driver = "unbound"
        if os.path.islink(driver_link):
            try:
                active_driver = os.path.basename(os.readlink(driver_link)) or "unbound"
            except OSError:
                active_driver = "unbound"
        elif os.path.isdir(driver_link):
            active_driver = os.path.basename(os.path.realpath(driver_link)) or "unbound"

        vendor_label, gpu_name, arch_name, is_discrete = lookup_gpu_friendly_name(vendor_hex, device_hex)
        gpus.append({
            "pciAddress": entry,
            "pciVendorId": vendor_hex,
            "pciDeviceHex": device_hex,
            "pciDeviceId": f"{vendor_hex}:{device_hex}",
            "pciClass": f"0x{cls_val:06x}",
            "gpuVendor": vendor_label,
            "gpuName": gpu_name,
            "archName": arch_name,
            "isDiscrete": is_discrete,
            "activeDriver": active_driver,
            "sysfsPath": dev_dir,
        })

    gpus.sort(key=lambda g: (0 if g["isDiscrete"] else 1, g["pciAddress"]))
    return gpus


def parse_amdgpu_pp_od_clk_voltage(text: str) -> Dict[str, Any]:
    """Parse Linux amdgpu sysfs pp_od_clk_voltage output (OD_SCLK, OD_MCLK, OD_VDDGFX_OFFSET, OD_RANGE)."""
    section = ""
    sclk: Dict[int, int] = {}
    mclk: Dict[int, int] = {}
    vddgfx_offset_mv: Optional[int] = None
    ranges: Dict[str, List[int]] = {}

    for raw_line in (text or "").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        upper = line.upper()
        if upper.startswith("OD_SCLK"):
            section = "OD_SCLK"
            continue
        if upper.startswith("OD_MCLK"):
            section = "OD_MCLK"
            continue
        if upper.startswith("OD_VDDGFX_OFFSET"):
            section = "OD_VDDGFX_OFFSET"
            m_inline = re.search(r"(-?\d+)\s*mv", line, re.I)
            if m_inline:
                vddgfx_offset_mv = int(m_inline.group(1))
            continue
        if upper.startswith("OD_RANGE"):
            section = "OD_RANGE"
            continue
        if upper.startswith("OD_"):
            section = upper.rstrip(":")
            continue

        if section == "OD_SCLK":
            m = re.match(r"^(\d+)\s*:\s*(\d+)\s*mhz", line, re.I)
            if m:
                sclk[int(m.group(1))] = int(m.group(2))
        elif section == "OD_MCLK":
            m = re.match(r"^(\d+)\s*:\s*(\d+)\s*mhz", line, re.I)
            if m:
                mclk[int(m.group(1))] = int(m.group(2))
        elif section == "OD_VDDGFX_OFFSET":
            m = re.search(r"(-?\d+)\s*mv", line, re.I)
            if m:
                vddgfx_offset_mv = int(m.group(1))
        elif section == "OD_RANGE":
            m = re.match(r"^([A-Z0-9_]+)\s*:\s*(-?\d+)\s*(?:mhz|mv)\s+(-?\d+)\s*(?:mhz|mv)", line, re.I)
            if m:
                ranges[m.group(1).upper()] = [int(m.group(2)), int(m.group(3))]

    sclk_min = sclk.get(0)
    sclk_max = sclk.get(1) if 1 in sclk else (max(sclk.values()) if sclk else None)
    mclk_max = mclk.get(1) if 1 in mclk else (max(mclk.values()) if mclk else None)
    return {
        "sclkStates": sclk,
        "mclkStates": mclk,
        "sclkMinMhz": sclk_min,
        "sclkMaxMhz": sclk_max,
        "mclkMaxMhz": mclk_max,
        "vddgfxOffsetMv": vddgfx_offset_mv,
        "ranges": ranges,
        "sclkRangeMhz": ranges.get("SCLK"),
        "mclkRangeMhz": ranges.get("MCLK"),
        "vddgfxOffsetRangeMv": ranges.get("VDDGFX_OFFSET"),
    }


def build_amdgpu_pp_od_commands(
    vddgfx_offset_mv: Optional[int] = None,
    max_sclk_mhz: Optional[int] = None,
    power_limit_watts: Optional[int] = None,
    reset: bool = False,
) -> Dict[str, Any]:
    """Build exact sysfs write sequences for amdgpu pp_od_clk_voltage and hwmon power1_cap."""
    if reset:
        return {"ppOdWrites": ["r", "c"], "power1CapUw": None}
    writes: List[str] = []
    if max_sclk_mhz is not None and int(max_sclk_mhz) > 0:
        writes.append(f"s 1 {int(max_sclk_mhz)}")
    if vddgfx_offset_mv is not None:
        mv = max(-250, min(50, int(vddgfx_offset_mv)))
        writes.append(f"vo {mv}")
    if writes:
        writes.append("c")
    cap_uw = (max(25, min(650, int(power_limit_watts))) * 1_000_000) if (power_limit_watts is not None and int(power_limit_watts) > 0) else None
    return {"ppOdWrites": writes, "power1CapUw": cap_uw}


def _parse_amdgpu_active_dpm_mhz(text: str) -> Optional[int]:
    for line in (text or "").splitlines():
        if "*" in line:
            m = re.search(r"(\d+)\s*mhz", line, re.I)
            if m:
                return int(m.group(1))
    return None


def probe_amdgpu_sysfs(dev_dir: str) -> Dict[str, Any]:
    """Inspect an amdgpu PCI device directory for pp_od_clk_voltage and hwmon power/temp/voltage telemetry."""
    pp_od_path = os.path.join(dev_dir, "pp_od_clk_voltage")
    pp_od_present = os.path.isfile(pp_od_path)
    pp_od_writable = bool(pp_od_present and os.access(pp_od_path, os.W_OK))
    parsed = parse_amdgpu_pp_od_clk_voltage(_read_sysfs_str(pp_od_path)) if pp_od_present else {}

    cur_sclk = _parse_amdgpu_active_dpm_mhz(_read_sysfs_str(os.path.join(dev_dir, "pp_dpm_sclk")))
    cur_mclk = _parse_amdgpu_active_dpm_mhz(_read_sysfs_str(os.path.join(dev_dir, "pp_dpm_mclk")))
    gpu_busy = _read_sysfs_int(os.path.join(dev_dir, "gpu_busy_percent"))

    hwmon_dirs = sorted(glob.glob(os.path.join(dev_dir, "hwmon", "hwmon*")))
    hwmon_dir = hwmon_dirs[0] if hwmon_dirs else ""
    power_w: Optional[float] = None
    power_cap_w: Optional[int] = None
    power_min_w: Optional[int] = None
    power_max_w: Optional[int] = None
    power_def_w: Optional[int] = None
    temp_c: Optional[float] = None
    voltage_mv: Optional[float] = None
    fan_pct: Optional[int] = None

    if hwmon_dir:
        raw_avg = _read_sysfs_int(os.path.join(hwmon_dir, "power1_average"))
        if raw_avg is None:
            raw_avg = _read_sysfs_int(os.path.join(hwmon_dir, "power1_input"))
        if raw_avg is not None and raw_avg > 0:
            power_w = round(raw_avg / 1_000_000.0, 1)
        raw_cap = _read_sysfs_int(os.path.join(hwmon_dir, "power1_cap"))
        if raw_cap is not None and raw_cap > 0:
            power_cap_w = int(round(raw_cap / 1_000_000.0))
        raw_min = _read_sysfs_int(os.path.join(hwmon_dir, "power1_cap_min"))
        if raw_min is not None and raw_min > 0:
            power_min_w = int(round(raw_min / 1_000_000.0))
        raw_max = _read_sysfs_int(os.path.join(hwmon_dir, "power1_cap_max"))
        if raw_max is not None and raw_max > 0:
            power_max_w = int(round(raw_max / 1_000_000.0))
        raw_def = _read_sysfs_int(os.path.join(hwmon_dir, "power1_cap_default"))
        if raw_def is not None and raw_def > 0:
            power_def_w = int(round(raw_def / 1_000_000.0))
        raw_t = _read_sysfs_int(os.path.join(hwmon_dir, "temp1_input"))
        if raw_t is not None and raw_t > 0:
            temp_c = round(raw_t / 1000.0, 1)
        raw_mv = _read_sysfs_int(os.path.join(hwmon_dir, "in0_input"))
        if raw_mv is not None and raw_mv > 0:
            voltage_mv = round(float(raw_mv), 1)
        raw_pwm = _read_sysfs_int(os.path.join(hwmon_dir, "pwm1"))
        if raw_pwm is not None and 0 <= raw_pwm <= 255:
            fan_pct = int(round((raw_pwm / 255.0) * 100.0))

    return {
        "ppOdAvailable": pp_od_present,
        "ppOdWritable": pp_od_writable,
        "vfUndervoltSupported": bool(pp_od_present),
        "method": "amdgpu_pp_od" if pp_od_present else "probe_only",
        "currentCoreClockMhz": cur_sclk or parsed.get("sclkMaxMhz"),
        "maxCoreClockMhz": parsed.get("sclkMaxMhz"),
        "currentMemClockMhz": cur_mclk or parsed.get("mclkMaxMhz"),
        "sclkMaxMhz": parsed.get("sclkMaxMhz"),
        "sclkRangeMhz": parsed.get("sclkRangeMhz"),
        "vddgfxOffsetMv": parsed.get("vddgfxOffsetMv"),
        "vddgfxOffsetRangeMv": parsed.get("vddgfxOffsetRangeMv"),
        "coreVoltageMv": voltage_mv,
        "powerDrawWatts": power_w,
        "powerLimitWatts": power_cap_w,
        "powerLimitDefaultWatts": power_def_w,
        "powerLimitRangeWatts": [power_min_w, power_max_w] if (power_min_w is not None and power_max_w is not None) else None,
        "tempC": temp_c,
        "fanSpeedPct": fan_pct,
        "gpuUtilizationPct": gpu_busy,
        "hwmonDir": hwmon_dir,
    }


class AmdGpuBackend:
    """Live Linux amdgpu sysfs control & telemetry backend (pp_od_clk_voltage + hwmon)."""

    is_simulated = False

    def __init__(self, dev_dir: str, gpu_meta: Optional[Dict[str, Any]] = None) -> None:
        self.dev_dir = dev_dir
        self.gpu_meta = dict(gpu_meta) if isinstance(gpu_meta, dict) else {}

    def probe_capabilities(self) -> Dict[str, Any]:
        p = probe_amdgpu_sysfs(self.dev_dir)
        sclk_rng = p.get("sclkRangeMhz")
        v_rng = p.get("vddgfxOffsetRangeMv") or [-200, 0]
        # Map coreClockOffsetMhz -> negative voltage offset (-offset / 3) for unified sweep if needed
        return {
            "ok": True,
            "detected": True,
            "gpuVendor": "AMD",
            "gpuName": self.gpu_meta.get("gpuName") or "AMD Radeon GPU",
            "pciDeviceId": self.gpu_meta.get("pciDeviceId") or "",
            "driverVersion": "amdgpu",
            "nvmlAvailable": False,
            "vfUndervoltSupported": bool(p.get("ppOdWritable")),
            "liveTuningAvailable": bool(p.get("ppOdWritable")),
            "method": "amdgpu_pp_od" if p.get("ppOdWritable") else "probe_only",
            "currentCoreClockMhz": p.get("currentCoreClockMhz"),
            "maxCoreClockMhz": p.get("maxCoreClockMhz"),
            "currentMemClockMhz": p.get("currentMemClockMhz"),
            "coreVoltageMv": p.get("coreVoltageMv"),
            "tempC": p.get("tempC"),
            "powerDrawWatts": p.get("powerDrawWatts"),
            "powerLimitWatts": p.get("powerLimitWatts"),
            "powerLimitDefaultWatts": p.get("powerLimitDefaultWatts"),
            "powerLimitRangeWatts": p.get("powerLimitRangeWatts"),
            "fanSpeedPct": p.get("fanSpeedPct"),
            "gpuUtilizationPct": p.get("gpuUtilizationPct"),
            "coreOffsetRangeMhz": [0, abs(int(v_rng[0])) * 3] if v_rng else [0, 300],
            "memOffsetRangeMhz": [0, 0],
            "sclkRangeMhz": sclk_rng,
            "vddgfxOffsetRangeMv": v_rng,
            "error": "" if p.get("ppOdWritable") else "amdgpu pp_od_clk_voltage not writable (boot with amdgpu.ppfeaturemask=0xffffffff).",
        }

    def apply_settings(self, settings: Dict[str, Any]) -> Tuple[bool, str]:
        pp_od_path = os.path.join(self.dev_dir, "pp_od_clk_voltage")
        if not os.path.isfile(pp_od_path):
            return False, "pp_od_clk_voltage not available"
        target_mv = settings.get("targetVoltageMv")
        if target_mv is None:
            core_off = int(settings.get("coreClockOffsetMhz") or 0)
            target_mv = -min(200, max(0, int(round(core_off / 3.0)))) if core_off > 0 else 0
        cmds = build_amdgpu_pp_od_commands(
            vddgfx_offset_mv=int(target_mv),
            max_sclk_mhz=settings.get("maxLockedClockMhz"),
            power_limit_watts=settings.get("powerLimitWatts"),
            reset=False,
        )
        try:
            for line in cmds["ppOdWrites"]:
                with open(pp_od_path, "w", encoding="utf-8") as f:
                    f.write(line + "\n")
            if cmds["power1CapUw"] is not None:
                hwm = sorted(glob.glob(os.path.join(self.dev_dir, "hwmon", "hwmon*")))
                if hwm:
                    cap_p = os.path.join(hwm[0], "power1_cap")
                    if os.path.isfile(cap_p):
                        with open(cap_p, "w", encoding="utf-8") as f:
                            f.write(str(int(cmds["power1CapUw"])) + "\n")
            return True, ""
        except OSError as exc:
            return False, str(exc)

    def reset_to_stock(self) -> Tuple[bool, str]:
        pp_od_path = os.path.join(self.dev_dir, "pp_od_clk_voltage")
        try:
            if os.path.isfile(pp_od_path):
                for line in ("r", "c"):
                    with open(pp_od_path, "w", encoding="utf-8") as f:
                        f.write(line + "\n")
            hwm = sorted(glob.glob(os.path.join(self.dev_dir, "hwmon", "hwmon*")))
            if hwm:
                def_uw = _read_sysfs_int(os.path.join(hwm[0], "power1_cap_default"))
                cap_p = os.path.join(hwm[0], "power1_cap")
                if def_uw and os.path.isfile(cap_p):
                    with open(cap_p, "w", encoding="utf-8") as f:
                        f.write(str(int(def_uw)) + "\n")
            return True, ""
        except OSError as exc:
            return False, str(exc)

    def wait_for_driver_recovery(self, timeout_sec: float = 15.0) -> Tuple[bool, str]:
        t0 = time.monotonic()
        while (time.monotonic() - t0) < timeout_sec:
            p = probe_amdgpu_sysfs(self.dev_dir)
            if p.get("ppOdAvailable"):
                return True, "amdgpu sysfs responsive."
            time.sleep(0.5)
        return False, "amdgpu sysfs did not recover before timeout."

    def check_gpu_fault_since(self, since_uptime_sec: float) -> Tuple[bool, bool, str]:
        return check_kernel_gpu_faults_since(since_uptime_sec)


# ============================================================================
# NVIDIA NVML Live Backend (libnvidia-ml.so.1 + Blackwell NvmlClockOffsetV1)
# ============================================================================

def _configure_cfunc(fn: Any, argtypes: Optional[List[Any]] = None, restype: Any = ctypes.c_int) -> Any:
    """Attach ctypes argtypes/restype only on real C function pointers (allows pure-Python mocks)."""
    if isinstance(fn, ctypes._CFuncPtr):
        if argtypes is not None:
            fn.argtypes = argtypes
        if restype is not None:
            fn.restype = restype
    return fn


class NvmlGpuBackend:
    """Zero-dependency ctypes wrapper around libnvidia-ml.so.1 supporting Blackwell NvmlClockOffsetV1 (0x01000018)."""

    is_simulated = False

    def __init__(self, lib: Any = None, lib_path: Optional[str] = None, device_index: int = 0) -> None:
        self._lib = lib
        self._lib_path = lib_path
        self._device_index = max(0, int(device_index))
        self._initialized = False
        self._lock = threading.RLock()

    def load_and_init(self) -> Tuple[bool, str]:
        with self._lock:
            if self._lib is None:
                candidates = [self._lib_path] if self._lib_path else [
                    os.path.join(GPU_RUNTIME_MOUNT, "lib", "x86_64-linux-gnu", "libnvidia-ml.so.1"),
                    "libnvidia-ml.so.1",
                    "libnvidia-ml.so",
                    "/usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1",
                    "/usr/lib/wsl/lib/libnvidia-ml.so.1",
                ]
                last_err = ""
                for cand in candidates:
                    if not cand:
                        continue
                    if cand.startswith("/") and not os.path.exists(cand):
                        continue
                    try:
                        self._lib = ctypes.CDLL(cand)
                        break
                    except OSError as exc:
                        last_err = str(exc)
                if self._lib is None:
                    return False, last_err or "libnvidia-ml.so.1 not present"

            init_fn = getattr(self._lib, "nvmlInit_v2", None) or getattr(self._lib, "nvmlInit", None)
            if init_fn is None:
                return False, "nvmlInit symbol missing"
            _configure_cfunc(init_fn, [], ctypes.c_int)
            rc = int(init_fn())
            if rc != NVML_SUCCESS:
                return False, f"nvmlInit failed (rc={rc})"
            self._initialized = True
            return True, ""

    def shutdown(self) -> None:
        with self._lock:
            if not self._initialized or self._lib is None:
                return
            fn = getattr(self._lib, "nvmlShutdown", None)
            if fn is not None:
                try:
                    _configure_cfunc(fn, [], ctypes.c_int)
                    fn()
                except Exception:
                    pass
            self._initialized = False

    def refresh_session(self) -> Tuple[bool, str]:
        """Dispose active NVML handle and re-initialize a fresh session (safe across GPU faults/Xids)."""
        with self._lock:
            self.shutdown()
            return self.load_and_init()

    def _ensure_init(self) -> Tuple[bool, str]:
        if self._initialized and self._lib is not None:
            return True, ""
        return self.load_and_init()

    def _get_handle(self, index: Optional[int] = None) -> Tuple[int, ctypes.c_void_p]:
        idx = self._device_index if index is None else int(index)
        fn = getattr(self._lib, "nvmlDeviceGetHandleByIndex_v2", None) or getattr(self._lib, "nvmlDeviceGetHandleByIndex", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED, ctypes.c_void_p()
        _configure_cfunc(fn, [ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p)], ctypes.c_int)
        handle = ctypes.c_void_p()
        rc = int(fn(ctypes.c_uint(idx), ctypes.byref(handle)))
        return rc, handle

    def get_clock_offsets(self, handle: ctypes.c_void_p, clock_type: int = NVML_CLOCK_GRAPHICS) -> Dict[str, Any]:
        """Query clock offset using versioned nvmlDeviceGetClockOffsets (NvmlClockOffsetV1 0x01000018),
        falling back to legacy nvmlDeviceGetGpcClkVfOffset / nvmlDeviceGetMemClkVfOffset."""
        fn_v1 = getattr(self._lib, "nvmlDeviceGetClockOffsets", None)
        if fn_v1 is not None:
            _configure_cfunc(fn_v1, [ctypes.c_void_p, ctypes.POINTER(NvmlClockOffsetV1)], ctypes.c_int)
            st = NvmlClockOffsetV1(
                version=NVML_CLOCK_OFFSET_V1_VERSION,
                type=clock_type,
                pstate=NVML_PSTATE_0,
                clockOffsetMHz=0,
                minClockOffsetMHz=0,
                maxClockOffsetMHz=0,
            )
            rc = int(fn_v1(handle, ctypes.byref(st)))
            if rc == NVML_SUCCESS:
                return {
                    "ok": True,
                    "api": "nvmlDeviceGetClockOffsets_v1",
                    "clockOffsetMhz": int(st.clockOffsetMHz),
                    "minClockOffsetMhz": int(st.minClockOffsetMHz),
                    "maxClockOffsetMhz": int(st.maxClockOffsetMHz),
                    "rc": rc,
                }

        legacy_name = "nvmlDeviceGetGpcClkVfOffset" if clock_type == NVML_CLOCK_GRAPHICS else "nvmlDeviceGetMemClkVfOffset"
        fn_leg = getattr(self._lib, legacy_name, None)
        if fn_leg is not None:
            _configure_cfunc(fn_leg, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32)], ctypes.c_int)
            val = ctypes.c_int32(0)
            rc = int(fn_leg(handle, ctypes.byref(val)))
            if rc == NVML_SUCCESS:
                return {
                    "ok": True,
                    "api": legacy_name,
                    "clockOffsetMhz": int(val.value),
                    "minClockOffsetMhz": -1000 if clock_type == NVML_CLOCK_GRAPHICS else -2000,
                    "maxClockOffsetMhz": 1000 if clock_type == NVML_CLOCK_GRAPHICS else 3000,
                    "rc": rc,
                }
            return {"ok": False, "api": legacy_name, "rc": rc}
        return {"ok": False, "api": "none", "rc": NVML_ERROR_NOT_SUPPORTED}

    def set_clock_offset(self, handle: ctypes.c_void_p, clock_type: int, offset_mhz: int) -> Dict[str, Any]:
        """Set clock offset via nvmlDeviceSetClockOffsets (NvmlClockOffsetV1 0x01000018) with legacy fallback."""
        fn_v1 = getattr(self._lib, "nvmlDeviceSetClockOffsets", None)
        if fn_v1 is not None:
            _configure_cfunc(fn_v1, [ctypes.c_void_p, ctypes.POINTER(NvmlClockOffsetV1)], ctypes.c_int)
            st = NvmlClockOffsetV1(
                version=NVML_CLOCK_OFFSET_V1_VERSION,
                type=clock_type,
                pstate=NVML_PSTATE_0,
                clockOffsetMHz=int(offset_mhz),
                minClockOffsetMHz=0,
                maxClockOffsetMHz=0,
            )
            rc = int(fn_v1(handle, ctypes.byref(st)))
            if rc == NVML_SUCCESS:
                return {"ok": True, "api": "nvmlDeviceSetClockOffsets_v1", "rc": rc}
            if rc == NVML_ERROR_NO_PERMISSION:
                return {"ok": False, "api": "nvmlDeviceSetClockOffsets_v1", "rc": rc}

        legacy_name = "nvmlDeviceSetGpcClkVfOffset" if clock_type == NVML_CLOCK_GRAPHICS else "nvmlDeviceSetMemClkVfOffset"
        fn_leg = getattr(self._lib, legacy_name, None)
        if fn_leg is not None:
            _configure_cfunc(fn_leg, [ctypes.c_void_p, ctypes.c_int32], ctypes.c_int)
            rc = int(fn_leg(handle, ctypes.c_int32(int(offset_mhz))))
            return {"ok": rc == NVML_SUCCESS, "api": legacy_name, "rc": rc}
        return {"ok": False, "api": "nvmlDeviceSetClockOffsets_v1", "rc": NVML_ERROR_NOT_SUPPORTED}

    def set_locked_clocks(self, handle: ctypes.c_void_p, min_mhz: int, max_mhz: int) -> int:
        fn = getattr(self._lib, "nvmlDeviceSetGpuLockedClocks", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED
        _configure_cfunc(fn, [ctypes.c_void_p, ctypes.c_uint, ctypes.c_uint], ctypes.c_int)
        return int(fn(handle, ctypes.c_uint(max(0, int(min_mhz))), ctypes.c_uint(max(0, int(max_mhz)))))

    def reset_locked_clocks(self, handle: ctypes.c_void_p) -> int:
        fn = getattr(self._lib, "nvmlDeviceResetGpuLockedClocks", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED
        _configure_cfunc(fn, [ctypes.c_void_p], ctypes.c_int)
        return int(fn(handle))

    def set_power_limit_watts(self, handle: ctypes.c_void_p, watts: float) -> int:
        fn = getattr(self._lib, "nvmlDeviceSetPowerManagementLimit", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED
        _configure_cfunc(fn, [ctypes.c_void_p, ctypes.c_uint], ctypes.c_int)
        mw = max(50000, int(round(float(watts) * 1000.0)))
        return int(fn(handle, ctypes.c_uint(mw)))

    def set_persistence_mode(self, handle: ctypes.c_void_p, enabled: bool = True) -> int:
        fn = getattr(self._lib, "nvmlDeviceSetPersistenceMode", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED
        _configure_cfunc(fn, [ctypes.c_void_p, ctypes.c_uint], ctypes.c_int)
        return int(fn(handle, ctypes.c_uint(1 if enabled else 0)))

    def probe_device(self, index: Optional[int] = None) -> Dict[str, Any]:
        with self._lock:
            return self._probe_device_unlocked(index)

    def _probe_device_unlocked(self, index: Optional[int] = None) -> Dict[str, Any]:
        ok_init, err_init = self._ensure_init()
        if not ok_init:
            return {"ok": False, "detected": False, "error": err_init}
        rc, handle = self._get_handle(index)
        if rc != NVML_SUCCESS:
            return {"ok": False, "detected": False, "error": f"NVML_HANDLE_FAILED_{rc}", "rc": rc}

        driver_ver = ""
        fn_drv = getattr(self._lib, "nvmlSystemGetDriverVersion", None)
        if fn_drv is not None:
            _configure_cfunc(fn_drv, [ctypes.c_char_p, ctypes.c_uint], ctypes.c_int)
            buf = ctypes.create_string_buffer(80)
            if int(fn_drv(buf, 80)) == NVML_SUCCESS:
                driver_ver = buf.value.decode("utf-8", "replace").strip()

        gpu_name = ""
        fn_name = getattr(self._lib, "nvmlDeviceGetName", None)
        if fn_name is not None:
            _configure_cfunc(fn_name, [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint], ctypes.c_int)
            nbuf = ctypes.create_string_buffer(96)
            if int(fn_name(handle, nbuf, 96)) == NVML_SUCCESS:
                gpu_name = nbuf.value.decode("utf-8", "replace").strip()

        pci_device_id = ""
        pci_bus_id = ""
        fn_pci = getattr(self._lib, "nvmlDeviceGetPciInfo_v3", None) or getattr(self._lib, "nvmlDeviceGetPciInfo_v2", None)
        if fn_pci is not None:
            _configure_cfunc(fn_pci, [ctypes.c_void_p, ctypes.POINTER(NvmlPciInfoV3)], ctypes.c_int)
            pinfo = NvmlPciInfoV3()
            if int(fn_pci(handle, ctypes.byref(pinfo))) == NVML_SUCCESS:
                ven = int(pinfo.pciDeviceId) & 0xFFFF
                dev = (int(pinfo.pciDeviceId) >> 16) & 0xFFFF
                if ven and dev:
                    pci_device_id = f"{ven:04x}:{dev:04x}"
                pci_bus_id = pinfo.busId.decode("utf-8", "replace").strip()

        core_off = self.get_clock_offsets(handle, NVML_CLOCK_GRAPHICS)
        mem_off = self.get_clock_offsets(handle, NVML_CLOCK_MEM)

        cur_core_mhz: Optional[int] = None
        cur_mem_mhz: Optional[int] = None
        max_core_mhz: Optional[int] = None
        max_mem_mhz: Optional[int] = None
        fn_clk = getattr(self._lib, "nvmlDeviceGetClockInfo", None)
        if fn_clk is not None:
            _configure_cfunc(fn_clk, [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            cv = ctypes.c_uint(0)
            if int(fn_clk(handle, NVML_CLOCK_GRAPHICS, ctypes.byref(cv))) == NVML_SUCCESS:
                cur_core_mhz = int(cv.value)
            mv = ctypes.c_uint(0)
            if int(fn_clk(handle, NVML_CLOCK_MEM, ctypes.byref(mv))) == NVML_SUCCESS:
                cur_mem_mhz = int(mv.value)

        fn_mclk = getattr(self._lib, "nvmlDeviceGetMaxClockInfo", None)
        if fn_mclk is not None:
            _configure_cfunc(fn_mclk, [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            mcv = ctypes.c_uint(0)
            if int(fn_mclk(handle, NVML_CLOCK_GRAPHICS, ctypes.byref(mcv))) == NVML_SUCCESS:
                max_core_mhz = int(mcv.value)
            mmv = ctypes.c_uint(0)
            if int(fn_mclk(handle, NVML_CLOCK_MEM, ctypes.byref(mmv))) == NVML_SUCCESS:
                max_mem_mhz = int(mmv.value)

        power_min_w: Optional[int] = None
        power_max_w: Optional[int] = None
        power_def_w: Optional[int] = None
        power_cur_w: Optional[int] = None
        power_draw_w: Optional[float] = None
        fn_pcon = getattr(self._lib, "nvmlDeviceGetPowerManagementLimitConstraints", None)
        if fn_pcon is not None:
            _configure_cfunc(fn_pcon, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            pmin = ctypes.c_uint(0)
            pmax = ctypes.c_uint(0)
            if int(fn_pcon(handle, ctypes.byref(pmin), ctypes.byref(pmax))) == NVML_SUCCESS:
                power_min_w = int(round(pmin.value / 1000.0))
                power_max_w = int(round(pmax.value / 1000.0))

        fn_pdef = getattr(self._lib, "nvmlDeviceGetPowerManagementDefaultLimit", None)
        if fn_pdef is not None:
            _configure_cfunc(fn_pdef, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            pdef = ctypes.c_uint(0)
            if int(fn_pdef(handle, ctypes.byref(pdef))) == NVML_SUCCESS:
                power_def_w = int(round(pdef.value / 1000.0))

        fn_pcur = getattr(self._lib, "nvmlDeviceGetPowerManagementLimit", None)
        if fn_pcur is not None:
            _configure_cfunc(fn_pcur, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            pcur = ctypes.c_uint(0)
            if int(fn_pcur(handle, ctypes.byref(pcur))) == NVML_SUCCESS:
                power_cur_w = int(round(pcur.value / 1000.0))

        fn_puse = getattr(self._lib, "nvmlDeviceGetPowerUsage", None)
        if fn_puse is not None:
            _configure_cfunc(fn_puse, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            pmw = ctypes.c_uint(0)
            if int(fn_puse(handle, ctypes.byref(pmw))) == NVML_SUCCESS:
                power_draw_w = round(pmw.value / 1000.0, 1)

        temp_c: Optional[int] = None
        fn_tmp = getattr(self._lib, "nvmlDeviceGetTemperature", None)
        if fn_tmp is not None:
            _configure_cfunc(fn_tmp, [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            tv = ctypes.c_uint(0)
            if int(fn_tmp(handle, NVML_TEMPERATURE_GPU, ctypes.byref(tv))) == NVML_SUCCESS:
                temp_c = int(tv.value)

        fan_pct: Optional[int] = None
        fn_fan = getattr(self._lib, "nvmlDeviceGetFanSpeed", None)
        if fn_fan is not None:
            _configure_cfunc(fn_fan, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            fv = ctypes.c_uint(0)
            if int(fn_fan(handle, ctypes.byref(fv))) == NVML_SUCCESS:
                fan_pct = int(fv.value)

        pstate: Optional[int] = None
        fn_ps = getattr(self._lib, "nvmlDeviceGetPerformanceState", None)
        if fn_ps is not None:
            _configure_cfunc(fn_ps, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            psv = ctypes.c_uint(0)
            if int(fn_ps(handle, ctypes.byref(psv))) == NVML_SUCCESS:
                pstate = int(psv.value)

        gpu_util: Optional[int] = None
        mem_util: Optional[int] = None
        fn_ut = getattr(self._lib, "nvmlDeviceGetUtilizationRates", None)
        if fn_ut is not None:
            _configure_cfunc(fn_ut, [ctypes.c_void_p, ctypes.POINTER(NvmlUtilization)], ctypes.c_int)
            ut = NvmlUtilization()
            if int(fn_ut(handle, ctypes.byref(ut))) == NVML_SUCCESS:
                gpu_util = int(ut.gpu)
                mem_util = int(ut.memory)

        throttle_reasons: Optional[int] = None
        fn_thr = (
            getattr(self._lib, "nvmlDeviceGetCurrentClocksEventReasons", None)
            or getattr(self._lib, "nvmlDeviceGetCurrentClocksThrottleReasons", None)
        )
        if fn_thr is not None:
            _configure_cfunc(fn_thr, [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint64)], ctypes.c_int)
            trv = ctypes.c_uint64(0)
            if int(fn_thr(handle, ctypes.byref(trv))) == NVML_SUCCESS:
                throttle_reasons = int(trv.value)

        has_lock = getattr(self._lib, "nvmlDeviceSetGpuLockedClocks", None) is not None
        vf_ok = bool(core_off.get("ok"))
        return {
            "ok": True,
            "detected": True,
            "gpuVendor": "NVIDIA",
            "gpuName": gpu_name,
            "pciDeviceId": pci_device_id,
            "pciBusId": pci_bus_id,
            "driverVersion": driver_ver,
            "nvmlAvailable": True,
            "liveTuningAvailable": vf_ok,
            "vfUndervoltSupported": vf_ok,
            "method": "nvml_clock_offset_v1_locked_cap" if vf_ok else "probe_only",
            "clockOffsetApi": core_off.get("api", "none"),
            "currentCoreClockMhz": cur_core_mhz,
            "maxCoreClockMhz": max_core_mhz,
            "currentMemClockMhz": cur_mem_mhz,
            "maxMemClockMhz": max_mem_mhz,
            "coreClockOffsetMhz": core_off.get("clockOffsetMhz", 0),
            "coreOffsetRangeMhz": [core_off["minClockOffsetMhz"], core_off["maxClockOffsetMhz"]] if vf_ok else None,
            "memClockOffsetMhz": mem_off.get("clockOffsetMhz", 0) if mem_off.get("ok") else 0,
            "memOffsetRangeMhz": [mem_off["minClockOffsetMhz"], mem_off["maxClockOffsetMhz"]] if mem_off.get("ok") else None,
            "lockedClocksSupported": has_lock,
            "powerDrawWatts": power_draw_w,
            "powerLimitWatts": power_cur_w,
            "powerLimitDefaultWatts": power_def_w,
            "powerLimitRangeWatts": [power_min_w, power_max_w] if (power_min_w is not None and power_max_w is not None) else None,
            "tempC": temp_c,
            "fanSpeedPct": fan_pct,
            "pstate": pstate,
            "gpuUtilizationPct": gpu_util,
            "memUtilizationPct": mem_util,
            "clocksThrottleReasons": throttle_reasons,
            "coreVoltageMv": None,
        }

    def probe_capabilities(self) -> Dict[str, Any]:
        return self.probe_device(self._device_index)

    def _rollback_unlocked(self, handle: ctypes.c_void_p, default_pwr_w: Optional[float] = None) -> None:
        """Reverse safety order: ALWAYS zero Core & Mem offsets BEFORE unlocking boost ceiling!"""
        try:
            self.set_clock_offset(handle, NVML_CLOCK_GRAPHICS, 0)
            self.set_clock_offset(handle, NVML_CLOCK_MEM, 0)
            self.reset_locked_clocks(handle)
            if default_pwr_w and float(default_pwr_w) > 0:
                self.set_power_limit_watts(handle, float(default_pwr_w))
        except Exception:
            pass

    def apply_settings(self, settings: Dict[str, Any], index: Optional[int] = None) -> Tuple[bool, str]:
        with self._lock:
            ok_init, err_init = self._ensure_init()
            if not ok_init:
                return False, err_init
            rc, handle = self._get_handle(index)
            if rc != NVML_SUCCESS:
                return False, f"NVML handle failed (rc={rc})"

            # Best-effort persistence mode so clocks/offsets stick cleanly across worker respawns
            self.set_persistence_mode(handle, True)

            caps = self._probe_device_unlocked(index)
            core_rng = caps.get("coreOffsetRangeMhz")
            mem_rng = caps.get("memOffsetRangeMhz")
            pwr_rng = caps.get("powerLimitRangeWatts")
            def_pwr_w = caps.get("powerLimitDefaultWatts")

            core_off = int(settings.get("coreClockOffsetMhz") or 0)
            if isinstance(core_rng, (list, tuple)) and len(core_rng) == 2 and core_rng[0] is not None and core_rng[1] is not None:
                core_off = max(int(core_rng[0]), min(int(core_rng[1]), core_off))

            mem_off = int(settings.get("memClockOffsetMhz") or 0)
            if isinstance(mem_rng, (list, tuple)) and len(mem_rng) == 2 and mem_rng[0] is not None and mem_rng[1] is not None:
                mem_off = max(int(mem_rng[0]), min(int(mem_rng[1]), mem_off))

            max_lock = settings.get("maxLockedClockMhz")
            has_cap = (max_lock is not None and int(max_lock) > 0)
            mutated = False

            # Safety ordering (exact parity with Windows GpuNvmlNvapi.cs):
            #   - When CAPPING (maxLockedClockMhz > 0): lock boost ceiling FIRST (keeping P8 idle at 210 MHz)
            #     BEFORE shifting the V/F curve up, so peak boost never momentarily shoots uncapped!
            #   - When UNCAPPING (maxLockedClockMhz is None): write Core/Mem offsets FIRST so any
            #     prior high V/F offset is cleared BEFORE unlocking the boost ceiling!
            if has_cap:
                cap_mhz = max(300, int(max_lock))
                min_mhz = min(MIN_IDLE_LOCKED_CLOCK_MHZ, cap_mhz)
                lrc = self.set_locked_clocks(handle, min_mhz, cap_mhz)
                if lrc == NVML_ERROR_INVALID_ARGUMENT and min_mhz > 0:
                    lrc = self.set_locked_clocks(handle, 0, cap_mhz)
                if lrc != NVML_SUCCESS:
                    return False, f"nvmlDeviceSetGpuLockedClocks({min_mhz}, {cap_mhz}) failed (rc={lrc})"
                mutated = True

            # Core V/F clock offset
            c_res = self.set_clock_offset(handle, NVML_CLOCK_GRAPHICS, core_off)
            if not c_res.get("ok"):
                if mutated:
                    self._rollback_unlocked(handle, def_pwr_w)
                return False, f"Core offset {core_off:+d} MHz failed ({c_res.get('api')} rc={c_res.get('rc')})"
            mutated = True

            # Memory clock offset
            m_res = self.set_clock_offset(handle, NVML_CLOCK_MEM, mem_off)
            if not m_res.get("ok") and mem_off != 0:
                self._rollback_unlocked(handle, def_pwr_w)
                return False, f"Mem offset {mem_off:+d} MHz failed ({m_res.get('api')} rc={m_res.get('rc')})"

            # Unlock boost ceiling AFTER offsets are safely updated
            if not has_cap:
                lrc = self.reset_locked_clocks(handle)
                if lrc not in (NVML_SUCCESS, NVML_ERROR_NOT_SUPPORTED):
                    self._rollback_unlocked(handle, def_pwr_w)
                    return False, f"nvmlDeviceResetGpuLockedClocks() failed (rc={lrc})"

            # Power limit (if requested and supported)
            pwr_w = settings.get("powerLimitWatts")
            if pwr_w is not None and float(pwr_w) > 0.0:
                clamped_w = float(pwr_w)
                if isinstance(pwr_rng, (list, tuple)) and len(pwr_rng) == 2 and pwr_rng[0] and pwr_rng[1]:
                    clamped_w = max(float(pwr_rng[0]), min(float(pwr_rng[1]), clamped_w))
                prc = self.set_power_limit_watts(handle, clamped_w)
                if prc not in (NVML_SUCCESS, NVML_ERROR_NOT_SUPPORTED):
                    self._rollback_unlocked(handle, def_pwr_w)
                    return False, f"nvmlDeviceSetPowerManagementLimit({clamped_w:.0f}W) failed (rc={prc})"

            return True, ""

    def reset_to_stock(self, index: Optional[int] = None) -> Tuple[bool, str]:
        with self._lock:
            ok_init, err_init = self._ensure_init()
            if not ok_init:
                return False, err_init
            rc, handle = self._get_handle(index)
            if rc != NVML_SUCCESS:
                return False, f"NVML handle failed (rc={rc})"

            errs: List[str] = []
            # Safety ordering on reset: ALWAYS zero Core & Mem V/F offsets BEFORE unlocking
            # the boost ceiling so the GPU never momentarily spikes uncapped at a high +MHz offset!
            c_res = self.set_clock_offset(handle, NVML_CLOCK_GRAPHICS, 0)
            if not c_res.get("ok") and c_res.get("rc") != NVML_ERROR_NOT_SUPPORTED:
                errs.append(f"core0={c_res.get('rc')}")
            m_res = self.set_clock_offset(handle, NVML_CLOCK_MEM, 0)
            if not m_res.get("ok") and m_res.get("rc") != NVML_ERROR_NOT_SUPPORTED:
                errs.append(f"mem0={m_res.get('rc')}")

            lrc = self.reset_locked_clocks(handle)
            if lrc not in (NVML_SUCCESS, NVML_ERROR_NOT_SUPPORTED):
                errs.append(f"resetLocked={lrc}")

            caps = self._probe_device_unlocked(index)
            def_w = caps.get("powerLimitDefaultWatts")
            if def_w and float(def_w) > 0:
                prc = self.set_power_limit_watts(handle, float(def_w))
                if prc not in (NVML_SUCCESS, NVML_ERROR_NOT_SUPPORTED):
                    errs.append(f"pwrDef={prc}")

            if errs:
                return False, "NVML stock reset issues: " + ", ".join(errs)
            return True, ""

    def wait_for_driver_recovery(self, timeout_sec: float = 15.0) -> Tuple[bool, str]:
        """Refresh NVML session and poll until GPU handle & telemetry respond cleanly."""
        t0 = time.monotonic()
        last_err = ""
        while (time.monotonic() - t0) < timeout_sec:
            ok_r, err_r = self.refresh_session()
            if ok_r:
                snap = self.probe_device(self._device_index)
                if snap.get("ok"):
                    return True, f"NVML session recovered in {time.monotonic() - t0:.1f}s."
                last_err = str(snap.get("error") or "probe failed")
            else:
                last_err = err_r
            time.sleep(0.5)
        return False, f"NVML driver recovery timed out after {timeout_sec:.1f}s ({last_err})."

    def check_gpu_fault_since(self, since_uptime_sec: float) -> Tuple[bool, bool, str]:
        return check_kernel_gpu_faults_since(since_uptime_sec)


# ============================================================================
# Simulated Blackwell RTX 5080 Backend (Unit Tests & QEMU End-to-End Tests)
# ============================================================================

class SimulatedGpuBackend:
    """Deterministic RTX 5080 Blackwell physics simulator matching Windows SimulatedGpuBackend."""

    is_simulated = True

    def __init__(
        self,
        core_steady_fail_offset: int = 330,
        core_transient_fail_offset: int = 315,
        mem_knee_offset: int = 3000,
        mem_hard_fail_offset: int = 5500,
        trigger_xid_on_fail: bool = True,
    ) -> None:
        self.core_steady_fail_offset = int(core_steady_fail_offset)
        self.core_transient_fail_offset = int(core_transient_fail_offset)
        self.mem_knee_offset = int(mem_knee_offset)
        self.mem_hard_fail_offset = int(mem_hard_fail_offset)
        self.trigger_xid_on_fail = bool(trigger_xid_on_fail)

        self.current_core_offset_mhz = 0
        self.current_max_locked_mhz: Optional[int] = None
        self.current_mem_offset_mhz = 0
        self.current_power_limit_w = 360.0
        self.session_refreshes = 0
        self.apply_count = 0
        self.reset_count = 0
        self.last_fail_was_xid = False

    def probe_capabilities(self) -> Dict[str, Any]:
        m = self.compute_metrics()
        return {
            "ok": True,
            "detected": True,
            "gpuVendor": "NVIDIA",
            "gpuName": "NVIDIA GeForce RTX 5080",
            "pciDeviceId": "10de:2c02",
            "driverVersion": "595.112.13-sim",
            "nvmlAvailable": True,
            "liveTuningAvailable": True,
            "vfUndervoltSupported": True,
            "method": "nvml_clock_offset_v1_locked_cap",
            "clockOffsetApi": "nvmlDeviceGetClockOffsets_v1",
            "currentCoreClockMhz": m["coreClockMhz"],
            "maxCoreClockMhz": 3105,
            "currentMemClockMhz": m["memClockMhz"],
            "maxMemClockMhz": 15001,
            "coreClockOffsetMhz": self.current_core_offset_mhz,
            "coreOffsetRangeMhz": [-1000, 1000],
            "memClockOffsetMhz": self.current_mem_offset_mhz,
            "memOffsetRangeMhz": [-2000, 6000],
            "lockedClocksSupported": True,
            "powerDrawWatts": m["powerWatts"],
            "powerLimitWatts": int(round(self.current_power_limit_w)),
            "powerLimitDefaultWatts": 360,
            "powerLimitRangeWatts": [250, 400],
            "tempC": int(round(m["tempC"])),
            "fanSpeedPct": m["fanPct"],
            "pstate": 0,
            "coreVoltageMv": m["voltageMv"],
            "error": "",
        }

    def apply_settings(self, settings: Dict[str, Any]) -> Tuple[bool, str]:
        self.apply_count += 1
        self.current_core_offset_mhz = int(settings.get("coreClockOffsetMhz") or 0)
        ml = settings.get("maxLockedClockMhz")
        self.current_max_locked_mhz = int(ml) if (ml is not None and int(ml) > 0) else None
        self.current_mem_offset_mhz = int(settings.get("memClockOffsetMhz") or 0)
        pw = settings.get("powerLimitWatts")
        self.current_power_limit_w = float(pw) if (pw is not None and float(pw) > 0) else 360.0
        return True, ""

    def reset_to_stock(self) -> Tuple[bool, str]:
        self.reset_count += 1
        self.current_core_offset_mhz = 0
        self.current_max_locked_mhz = None
        self.current_mem_offset_mhz = 0
        self.current_power_limit_w = 360.0
        return True, ""

    def refresh_session(self) -> Tuple[bool, str]:
        self.session_refreshes += 1
        return True, ""

    def wait_for_driver_recovery(self, timeout_sec: float = 15.0) -> Tuple[bool, str]:
        self.session_refreshes += 1
        return True, "Simulated NVML session recovered cleanly."

    def check_gpu_fault_since(self, since_uptime_sec: float) -> Tuple[bool, bool, str]:
        return False, False, ""

    def compute_metrics(self) -> Dict[str, Any]:
        stock_clk = 2820
        cap = self.current_max_locked_mhz
        if cap is not None:
            core_clk = min(cap, stock_clk + self.current_core_offset_mhz)
        else:
            core_clk = min(3120, stock_clk + int(round(self.current_core_offset_mhz * 0.72)))

        # V/F curve shift lowers voltage for a given boost ceiling
        effective_shift = max(0, (stock_clk - core_clk) + self.current_core_offset_mhz)
        voltage_mv = max(780.0, 1025.0 - effective_shift * 0.36)
        pwr_scale = (voltage_mv / 1025.0) ** 2 * (core_clk / float(stock_clk))
        power_w = min(self.current_power_limit_w, max(165.0, 315.0 * pwr_scale))
        temp_c = max(34.0, 26.0 + power_w * 0.102)
        gflops = 49000.0 * (core_clk / float(stock_clk))
        fps = 148.0 * (core_clk / float(stock_clk))

        # GDDR7 bandwidth rises cleanly until mem_knee_offset, then ECC retries drop bandwidth
        mem_off = self.current_mem_offset_mhz
        if mem_off <= self.mem_knee_offset:
            bw = 910.0 + (mem_off / 250.0) * 6.0
        else:
            peak_bw = 910.0 + (self.mem_knee_offset / 250.0) * 6.0
            over_steps = (mem_off - self.mem_knee_offset) / 250.0
            bw = max(760.0, peak_bw - over_steps * 22.0)

        return {
            "coreClockMhz": int(core_clk),
            "memClockMhz": 15001 + int(mem_off // 2),
            "voltageMv": round(voltage_mv, 1),
            "powerWatts": round(power_w, 1),
            "tempC": round(temp_c, 1),
            "fanPct": 42,
            "pstate": 0,
            "computeGflops": round(gflops, 1),
            "renderScoreFps": round(fps, 1),
            "vramBandwidthGbs": round(bw, 1),
            "throughputPerMhz": round(gflops / max(1, core_clk), 4),
            "clockStretchPct": 0.0,
        }


# ============================================================================
# Runtime Pack & Stress Probe Helpers + Profile Export (.uvgpu.json v1)
# ============================================================================

def read_gpu_runtime_manifest(mount_dir: str = GPU_RUNTIME_MOUNT) -> Optional[Dict[str, Any]]:
    mp = os.path.join(mount_dir, "manifest.json")
    if not os.path.isfile(mp):
        return None
    try:
        with open(mp, "r", encoding="utf-8") as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else None
    except Exception:
        return None


def read_gpu_boot_diag(data_root: str = "", tmp_dir: str = "/tmp") -> Optional[Dict[str, Any]]:
    """Read one-shot GPU boot diagnostic JSON from RAM (/tmp) or fallback <data_root>/logs/gpu_boot_diag.json."""
    cands: List[str] = []
    if tmp_dir:
        cands.append(os.path.join(tmp_dir, "undervolty-gpu-boot-diag.json"))
    if data_root:
        cands.append(os.path.join(os.path.abspath(data_root), "logs", "gpu_boot_diag.json"))
    for path in cands:
        if not os.path.isfile(path):
            continue
        try:
            with open(path, "r", encoding="utf-8") as f:
                doc = json.load(f)
            if isinstance(doc, dict):
                return doc
        except Exception:
            continue
    return None


def _build_nvidia_unavailable_explanation(
    gpu_name: str,
    pci_device_id: str,
    drv: str,
    rt_mounted: bool,
    nvml_err: str,
    boot_diag: Optional[Dict[str, Any]],
) -> str:
    bd = boot_diag if isinstance(boot_diag, dict) else {}
    ld = str(bd.get("kernelLockdown") or "none").lower()
    loaded_mods = bd.get("loadedNvidiaMods") if isinstance(bd.get("loadedNvidiaMods"), list) else []
    kmod_err = sanitize_no_paths(str(bd.get("kmodError") or ""), 200)
    mount_err = sanitize_no_paths(str(bd.get("mountError") or ""), 200)
    sqfs_src = str(bd.get("gpuSqfsSource") or "").strip()
    dev_nodes = bd.get("devNodes") if isinstance(bd.get("devNodes"), dict) else {}
    nvml_clean = sanitize_no_paths(nvml_err or "", 140)

    if ld in ("integrity", "confidentiality") and not loaded_mods:
        return (
            f"Detected {gpu_name} ({pci_device_id}), but UEFI Secure Boot Kernel Lockdown ({ld}) blocked unsigned nvidia.ko! "
            "Reboot to BIOS (ASUS AM5: Boot -> Secure Boot -> OS Type = Other OS; MSI/Gigabyte/ASRock: Secure Boot = Disabled), "
            "save (F10), and boot USB again for live 5-Phase GPU tuning."
        )
    if kmod_err and not loaded_mods:
        return (
            f"Detected {gpu_name} ({pci_device_id}, driver: {drv}), but nvidia-open kernel module failed to load at boot: "
            f"{kmod_err}. Inspect UVDATA/undervolty/logs/gpu_boot_diag.json or rebuild USB boot payload."
        )
    if mount_err and not rt_mounted:
        return (
            f"Detected {gpu_name} ({pci_device_id}, driver: {drv}), but gpu-runtime.sqfs failed to mount into RAM: "
            f"{mount_err}."
        )
    if rt_mounted or bd.get("gpuRuntimeMounted"):
        missing_nodes = [n for n in ("/dev/nvidiactl", "/dev/nvidia0") if dev_nodes and not dev_nodes.get(n)]
        extra_bits = []
        if kmod_err:
            extra_bits.append(f"kmod: {kmod_err}")
        if missing_nodes:
            extra_bits.append("missing " + ", ".join(missing_nodes))
        if nvml_clean:
            extra_bits.append(f"NVML: {nvml_clean}")
        detail = "; ".join(extra_bits) if extra_bits else "NVML initialization failed"
        return (
            f"Detected {gpu_name} ({pci_device_id}, driver: {drv}) with RAM gpu-runtime mounted, "
            f"but live NVML is unavailable ({detail}). Check UVDATA/undervolty/logs/gpu_boot_diag.json."
        )
    if bd and not sqfs_src:
        return (
            f"Detected {gpu_name} ({pci_device_id}, driver: {drv}), but gpu-runtime.sqfs was not found on UVDATA/undervolty/. "
            "Run New-UndervoltyUsb.ps1 -UpdateBootOnly -SyncGpuRuntime (after Build-UndervoltyUsb.ps1 -IncludeGpuRuntime) "
            "to enable live 5-Phase USB GPU tuning, or export a .uvgpu.json profile here for Windows import."
        )
    return (
        f"Detected {gpu_name} ({pci_device_id}, driver: {drv}). "
        "Live NVIDIA Blackwell/Ada 5-Phase USB tuning requires nvidia-open + gpu-runtime.sqfs "
        "(build with Build-UndervoltyUsb.ps1 -IncludeGpuRuntime and copy gpu-runtime.sqfs to UVDATA/undervolty/); "
        "you can also craft & save a .uvgpu.json profile here for 1-click Windows Undervolty import."
    )


def probe_gpu_stress_capabilities(
    gpustress_bin: str = DEFAULT_GPUSTRESS_BIN,
    simulate: bool = False,
) -> Dict[str, Any]:
    """Query native uv-gpustress --probe for CUDA/Tensor/Vulkan 3D/Vulkan RT capabilities."""
    if simulate:
        return {
            "ok": True,
            "binaryPresent": os.path.isfile(gpustress_bin),
            "simulated": True,
            "cudaAvailable": True,
            "tensorCoresSupported": True,
            "computeCapability": "12.0",
            "vramTotalMb": 16384,
            "vulkanAvailable": True,
            "vulkan3dSupported": True,
            "rtCoresSupported": True,
            "vulkanComputeFallback": False,
            "deviceName": "NVIDIA GeForce RTX 5080 (Simulated)",
        }
    if not gpustress_bin or not os.path.isfile(gpustress_bin):
        return {
            "ok": False,
            "binaryPresent": False,
            "cudaAvailable": False,
            "tensorCoresSupported": False,
            "vulkanAvailable": False,
            "vulkan3dSupported": False,
            "rtCoresSupported": False,
            "vulkanComputeFallback": False,
            "error": "uv-gpustress binary not present",
        }
    try:
        cp = subprocess.run([gpustress_bin, "--probe"], capture_output=True, text=True, timeout=8, check=False)
        raw = (cp.stdout or "").strip()
        if raw.startswith("{"):
            parsed = json.loads(raw)
            parsed["binaryPresent"] = True
            return parsed
    except Exception as exc:
        return {
            "ok": False,
            "binaryPresent": True,
            "cudaAvailable": False,
            "tensorCoresSupported": False,
            "vulkanAvailable": False,
            "vulkan3dSupported": False,
            "rtCoresSupported": False,
            "vulkanComputeFallback": False,
            "error": sanitize_no_paths(str(exc), 140),
        }
    return {
        "ok": False,
        "binaryPresent": True,
        "cudaAvailable": False,
        "tensorCoresSupported": False,
        "vulkanAvailable": False,
        "vulkan3dSupported": False,
        "rtCoresSupported": False,
        "vulkanComputeFallback": False,
    }


def list_saved_uvgpu_profiles(data_root: str) -> List[Dict[str, Any]]:
    """List saved .uvgpu.json profiles in <data_root>/profiles/."""
    prof_dir = os.path.join(os.path.abspath(data_root), "profiles")
    if not os.path.isdir(prof_dir):
        return []
    out: List[Dict[str, Any]] = []
    for path in sorted(glob.glob(os.path.join(prof_dir, "*.uvgpu.json"))):
        try:
            with open(path, "r", encoding="utf-8") as f:
                doc = json.load(f)
            if not isinstance(doc, dict) or doc.get("schemaVersion") != 1:
                continue
            out.append({
                "id": str(doc.get("id") or os.path.basename(path).replace(".uvgpu.json", "")),
                "name": str(doc.get("name") or ""),
                "filename": os.path.basename(path),
                "savedUtc": str(doc.get("savedUtc") or ""),
                "goalPreset": str(doc.get("goalPreset") or "SweetSpot"),
                "gpuVendor": str(doc.get("gpuVendor") or ""),
                "gpuName": str(doc.get("gpuName") or ""),
                "pciDeviceId": str(doc.get("pciDeviceId") or ""),
                "method": str(doc.get("method") or "probe_only"),
                "coreClockOffsetMhz": doc.get("coreClockOffsetMhz"),
                "maxLockedClockMhz": doc.get("maxLockedClockMhz"),
                "targetVoltageMv": doc.get("targetVoltageMv"),
                "memClockOffsetMhz": doc.get("memClockOffsetMhz"),
                "powerLimitWatts": doc.get("powerLimitWatts"),
                "powerLimitPct": doc.get("powerLimitPct"),
            })
        except Exception:
            continue
    out.sort(key=lambda x: x.get("savedUtc", ""), reverse=True)
    return out


def probe_usb_gpu_status(
    data_root: str = "",
    pci_root: str = "/sys/bus/pci/devices",
    nvml_lib: Any = None,
    nvml_lib_path: Optional[str] = None,
    gpustress_bin: str = DEFAULT_GPUSTRESS_BIN,
    probe_stress: bool = False,
    simulate: bool = False,
    skip_nvml: bool = False,
    boot_diag: Optional[Dict[str, Any]] = None,
    tmp_dir: str = "/tmp",
) -> Dict[str, Any]:
    """Probe PCI GPUs, NVML / amdgpu capabilities, GPU runtime pack, boot diagnostics, and saved USB .uvgpu.json profiles."""
    pci_gpus = enumerate_pci_gpus(pci_root=pci_root)
    enriched: List[Dict[str, Any]] = []
    rt_manifest = read_gpu_runtime_manifest()
    rt_mounted = rt_manifest is not None
    resolved_boot_diag = boot_diag if isinstance(boot_diag, dict) else read_gpu_boot_diag(data_root=data_root, tmp_dir=tmp_dir)

    nvml_info: Optional[Dict[str, Any]] = None
    nvml_err = ""
    has_nvidia = any(g["gpuVendor"] == "NVIDIA" for g in pci_gpus)
    if has_nvidia and not simulate and not skip_nvml:
        backend = NvmlGpuBackend(lib=nvml_lib, lib_path=nvml_lib_path)
        ok_init, err_init = backend.load_and_init()
        if ok_init:
            try:
                nvml_info = backend.probe_device(0)
            finally:
                backend.shutdown()
        else:
            nvml_err = err_init

    for g in pci_gpus:
        item = dict(g)
        item.pop("sysfsPath", None)
        drv = item["activeDriver"]
        if item["gpuVendor"] == "NVIDIA":
            if nvml_info and nvml_info.get("ok"):
                item.update({
                    "gpuName": nvml_info.get("gpuName") or item["gpuName"],
                    "driverVersion": nvml_info.get("driverVersion") or drv,
                    "nvmlAvailable": True,
                    "liveTuningAvailable": bool(nvml_info.get("vfUndervoltSupported")),
                    "vfUndervoltSupported": bool(nvml_info.get("vfUndervoltSupported")),
                    "method": nvml_info.get("method", "nvml_clock_offset_v1_locked_cap"),
                    "capabilities": {
                        "clockOffsetApi": nvml_info.get("clockOffsetApi"),
                        "coreOffsetRangeMhz": nvml_info.get("coreOffsetRangeMhz"),
                        "memOffsetRangeMhz": nvml_info.get("memOffsetRangeMhz"),
                        "lockedClocksSupported": nvml_info.get("lockedClocksSupported", False),
                        "powerLimitRangeWatts": nvml_info.get("powerLimitRangeWatts"),
                        "powerLimitDefaultWatts": nvml_info.get("powerLimitDefaultWatts"),
                        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
                        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
                        "gpuRuntimeMounted": rt_mounted,
                    },
                    "liveTelemetry": {
                        "coreClockMhz": nvml_info.get("currentCoreClockMhz"),
                        "memClockMhz": nvml_info.get("currentMemClockMhz"),
                        "tempC": nvml_info.get("tempC"),
                        "powerDrawWatts": nvml_info.get("powerDrawWatts"),
                        "powerLimitWatts": nvml_info.get("powerLimitWatts"),
                        "fanSpeedPct": nvml_info.get("fanSpeedPct"),
                        "pstate": nvml_info.get("pstate"),
                        "gpuUtilizationPct": nvml_info.get("gpuUtilizationPct"),
                        "memUtilizationPct": nvml_info.get("memUtilizationPct"),
                        "coreClockOffsetMhz": nvml_info.get("coreClockOffsetMhz", 0),
                        "memClockOffsetMhz": nvml_info.get("memClockOffsetMhz", 0),
                    },
                    "explanation": "Live NVIDIA NVML V/F offset & locked-clock API active via libnvidia-ml.so.1 — 5-Phase USB GPU Undervolt Finder ready.",
                })
            elif skip_nvml and drv == "nvidia":
                item.update({
                    "driverVersion": drv,
                    "nvmlAvailable": True,
                    "liveTuningAvailable": True,
                    "vfUndervoltSupported": True,
                    "method": "nvml_clock_offset_v1_locked_cap",
                    "capabilities": {
                        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
                        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
                        "gpuRuntimeMounted": rt_mounted,
                        "nvmlSkipped": True,
                    },
                    "liveTelemetry": {},
                    "explanation": "Live NVIDIA driver active (direct NVML probe deferred while GPU Finder/Stress is streaming live telemetry).",
                })
            else:
                item.update({
                    "driverVersion": drv,
                    "nvmlAvailable": False,
                    "liveTuningAvailable": False,
                    "vfUndervoltSupported": False,
                    "method": "probe_only",
                    "capabilities": {
                        "nvmlError": sanitize_no_paths(nvml_err or "libnvidia-ml.so.1 not bundled", 140),
                        "requiresKernelModule": "nvidia-open + libnvidia-ml.so.1 (gpu-runtime.sqfs)",
                        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
                        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
                        "gpuRuntimeMounted": rt_mounted,
                        "windowsImportReady": True,
                    },
                    "liveTelemetry": {},
                    "explanation": _build_nvidia_unavailable_explanation(
                        item["gpuName"],
                        item["pciDeviceId"],
                        drv,
                        rt_mounted,
                        nvml_err,
                        resolved_boot_diag,
                    ),
                })
        elif item["gpuVendor"] == "AMD":
            amd_probe = probe_amdgpu_sysfs(g["sysfsPath"]) if drv == "amdgpu" else {
                "ppOdAvailable": False,
                "ppOdWritable": False,
                "vfUndervoltSupported": False,
                "method": "probe_only",
            }
            item.update({
                "driverVersion": drv,
                "nvmlAvailable": False,
                "liveTuningAvailable": bool(amd_probe.get("ppOdWritable")),
                "vfUndervoltSupported": bool(amd_probe.get("vfUndervoltSupported")),
                "method": amd_probe.get("method", "probe_only"),
                "capabilities": {
                    "ppOdAvailable": amd_probe.get("ppOdAvailable", False),
                    "ppOdWritable": amd_probe.get("ppOdWritable", False),
                    "sclkRangeMhz": amd_probe.get("sclkRangeMhz"),
                    "vddgfxOffsetRangeMv": amd_probe.get("vddgfxOffsetRangeMv"),
                    "powerLimitRangeWatts": amd_probe.get("powerLimitRangeWatts"),
                    "powerLimitDefaultWatts": amd_probe.get("powerLimitDefaultWatts"),
                    "windowsImportReady": True,
                },
                "liveTelemetry": {
                    "coreClockMhz": amd_probe.get("currentCoreClockMhz"),
                    "memClockMhz": amd_probe.get("currentMemClockMhz"),
                    "coreVoltageMv": amd_probe.get("coreVoltageMv"),
                    "tempC": amd_probe.get("tempC"),
                    "powerDrawWatts": amd_probe.get("powerDrawWatts"),
                    "powerLimitWatts": amd_probe.get("powerLimitWatts"),
                    "sclkMaxMhz": amd_probe.get("sclkMaxMhz"),
                    "vddgfxOffsetMv": amd_probe.get("vddgfxOffsetMv"),
                },
                "explanation": (
                    "AMD amdgpu pp_od_clk_voltage sysfs detected natively (0 MB extra driver overhead)."
                    if amd_probe.get("ppOdAvailable")
                    else f"Detected {item['gpuName']} ({item['pciDeviceId']}, driver: {drv}). Export .uvgpu.json for Windows import or boot with amdgpu.ppfeaturemask=0xffffffff."
                ),
            })
        enriched.append(item)

    primary = enriched[0] if enriched else None
    saved_list = list_saved_uvgpu_profiles(data_root) if data_root else []
    stress_caps = (
        probe_gpu_stress_capabilities(gpustress_bin=gpustress_bin, simulate=simulate)
        if (not skip_nvml and (probe_stress or simulate or (primary and primary.get("liveTuningAvailable"))))
        else {"ok": False, "binaryPresent": os.path.isfile(gpustress_bin)}
    )
    return {
        "ok": True,
        "experimental": True,
        "gpuCount": len(enriched),
        "gpus": enriched,
        "primaryGpu": primary,
        "gpuRuntimeMounted": rt_mounted,
        "gpuRuntimeManifest": rt_manifest,
        "bootDiag": resolved_boot_diag,
        "stressCapabilities": stress_caps,
        "savedGpuProfiles": saved_list,
        "nvmlSkipped": bool(skip_nvml),
        "schemaVersion": 1,
    }


def _opt_clamped_int(val: Any, lo: int, hi: int) -> Optional[int]:
    if val is None or val == "" or isinstance(val, bool):
        return None
    try:
        n = int(round(float(val)))
    except (TypeError, ValueError):
        return None
    return max(lo, min(hi, n))


def _opt_clamped_float(val: Any, lo: float, hi: float) -> Optional[float]:
    if val is None or val == "" or isinstance(val, bool):
        return None
    try:
        n = float(val)
    except (TypeError, ValueError):
        return None
    return round(max(lo, min(hi, n)), 1)


def build_uvgpu_profile(
    gpu_info: Optional[Dict[str, Any]] = None,
    name: str = "",
    core_clock_offset_mhz: Optional[int] = 150,
    max_locked_clock_mhz: Optional[int] = 2800,
    target_voltage_mv: Optional[int] = None,
    mem_clock_offset_mhz: Optional[int] = 0,
    power_limit_watts: Optional[float] = None,
    power_limit_pct: Optional[float] = None,
    method: str = "",
    notes: str = "",
    saved_utc: Optional[str] = None,
    goal_preset: str = "SweetSpot",
    safety_margin_core_mhz: int = -15,
    safety_margin_mem_mhz: int = -250,
    baseline_metrics: Optional[Dict[str, Any]] = None,
    tuned_metrics: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Build a 100% schemaVersion 1 .uvgpu.json object compatible with Windows GpuStateService & GpuTuner.ps1."""
    g = gpu_info if isinstance(gpu_info, dict) else {}
    vendor = sanitize_no_paths(str(g.get("gpuVendor") or "NVIDIA"), 32) or "NVIDIA"
    gpu_name = sanitize_no_paths(str(g.get("gpuName") or "Experimental GPU Profile"), 96) or "Experimental GPU Profile"
    pci_id = sanitize_no_paths(str(g.get("pciDeviceId") or ""), 24).lower()
    drv_ver = sanitize_no_paths(str(g.get("driverVersion") or g.get("activeDriver") or "unbound"), 48)
    norm_preset = normalize_gpu_goal_preset(goal_preset)

    resolved_method = sanitize_no_paths(method or str(g.get("method") or ""), 48)
    if resolved_method not in ("nvml_clock_offset_v1_locked_cap", "amdgpu_pp_od", "probe_only"):
        if vendor.upper() == "NVIDIA":
            resolved_method = "nvml_clock_offset_v1_locked_cap" if (core_clock_offset_mhz or max_locked_clock_mhz) else "probe_only"
        elif vendor.upper() == "AMD":
            resolved_method = "amdgpu_pp_od" if (target_voltage_mv or max_locked_clock_mhz) else "probe_only"
        else:
            resolved_method = "probe_only"

    core_off = _opt_clamped_int(core_clock_offset_mhz, -1000, 1000)
    if core_off is None:
        core_off = 0
    max_lock = _opt_clamped_int(max_locked_clock_mhz, 500, 4500)
    target_mv = _opt_clamped_int(target_voltage_mv, -250, 1300)
    mem_off = _opt_clamped_int(mem_clock_offset_mhz, -2000, 6000)
    if mem_off is None:
        mem_off = 0
    pwr_w = _opt_clamped_float(power_limit_watts, 50.0, 800.0)
    pwr_pct = _opt_clamped_float(power_limit_pct, 40.0, 130.0)

    default_label = f"USB GPU Lab {gpu_name}"
    if core_off != 0 or max_lock is not None:
        parts = []
        if core_off != 0:
            parts.append(f"{core_off:+d}MHz")
        if max_lock is not None:
            parts.append(f"Cap {max_lock}MHz")
        default_label = f"{gpu_name} ({' / '.join(parts)})"
    clean_name = sanitize_no_paths(name or default_label, 80)
    slug = sanitize_slug(clean_name)
    now_iso = saved_utc or utc_now_iso()
    clean_notes = sanitize_no_paths(
        notes or "Crafted in Undervolty USB GPU Undervolt Finder for Windows nvml.dll / amdgpu import.",
        300,
    )

    caps_raw = g.get("capabilities") if isinstance(g.get("capabilities"), dict) else {}
    caps_clean = {
        "nvmlAvailable": bool(g.get("nvmlAvailable", False)),
        "vfUndervoltSupported": bool(g.get("vfUndervoltSupported", False)),
        "liveTuningAvailable": bool(g.get("liveTuningAvailable", False)),
        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
        "coreOffsetRangeMhz": caps_raw.get("coreOffsetRangeMhz") or g.get("coreOffsetRangeMhz"),
        "memOffsetRangeMhz": caps_raw.get("memOffsetRangeMhz") or g.get("memOffsetRangeMhz"),
        "powerLimitRangeWatts": caps_raw.get("powerLimitRangeWatts") or g.get("powerLimitRangeWatts"),
        "powerLimitDefaultWatts": caps_raw.get("powerLimitDefaultWatts") or g.get("powerLimitDefaultWatts"),
    }

    base_obj = (
        dict(baseline_metrics)
        if isinstance(baseline_metrics, dict)
        else (dict(g.get("liveTelemetry")) if isinstance(g.get("liveTelemetry"), dict) else {})
    )
    tuned_obj = {
        "coreClockOffsetMhz": core_off,
        "maxLockedClockMhz": max_lock,
        "targetVoltageMv": target_mv,
        "memClockOffsetMhz": mem_off,
        "powerLimitWatts": pwr_w,
        "powerLimitPct": pwr_pct,
    }
    if isinstance(tuned_metrics, dict):
        for k in (
            "coreClockMhz", "memClockMhz", "voltageMv", "powerWatts", "tempC",
            "fanPct", "pstate", "computeGflops", "renderScoreFps",
            "vramBandwidthGbs", "throughputPerMhz", "clockStretchPct",
        ):
            if k in tuned_metrics:
                tuned_obj[k] = tuned_metrics[k]

    return {
        "schemaVersion": 1,
        "id": slug,
        "name": clean_name,
        "savedUtc": now_iso,
        "sourcePlatform": "UndervoltyUSB-Linux",
        "goalPreset": norm_preset,
        "gpuVendor": vendor,
        "gpuName": gpu_name,
        "pciDeviceId": pci_id,
        "driverVersion": drv_ver,
        "method": resolved_method,
        "coreClockOffsetMhz": core_off,
        "maxLockedClockMhz": max_lock,
        "targetVoltageMv": target_mv,
        "memClockOffsetMhz": mem_off,
        "powerLimitWatts": pwr_w,
        "powerLimitPct": pwr_pct,
        "safetyMarginCoreMhz": int(safety_margin_core_mhz),
        "safetyMarginMemMhz": int(safety_margin_mem_mhz),
        "capabilities": caps_clean,
        "baseline": base_obj,
        "tuned": tuned_obj,
        "notes": clean_notes,
    }


def export_uvgpu_profile(
    data_root: str,
    gpu_info: Optional[Dict[str, Any]] = None,
    **kwargs: Any,
) -> Dict[str, Any]:
    """Build and atomically save <data_root>/profiles/<slug>.uvgpu.json."""
    prof = build_uvgpu_profile(gpu_info=gpu_info, **kwargs)
    prof_dir = os.path.join(os.path.abspath(data_root), "profiles")
    os.makedirs(prof_dir, exist_ok=True)
    out_path = os.path.join(prof_dir, f"{prof['id']}.uvgpu.json")
    save_atomic_fsync(out_path, json.dumps(prof, indent=2).encode("utf-8"))
    return {
        "ok": True,
        "profile": prof,
        "path": out_path,
        "filename": os.path.basename(out_path),
    }

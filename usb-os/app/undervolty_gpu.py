#!/usr/bin/env python3
"""Undervolty USB — Experimental GPU Undervolting Lab & Cross-Ecosystem .uvgpu.json Bridge.

Zero external dependencies (pure Python stdlib + ctypes + /sys/bus/pci/devices).
Supports:
  - Discrete NVIDIA (0x10de, including Blackwell RTX 5080 0x2c02) and AMD (0x1002) PCI enumeration.
  - NVIDIA NVML via ctypes libnvidia-ml.so.1 using the empirically verified Blackwell ABI:
      nvmlClockOffset_v1_t (24 bytes, version = 0x01000018, type=0 Graphics / type=2 Memory, pstate=0)
      via nvmlDeviceGetClockOffsets / nvmlDeviceSetClockOffsets,
      with fallback to legacy nvmlDeviceGetGpcClkVfOffset / nvmlDeviceSetGpcClkVfOffset,
      plus nvmlDeviceSetGpuLockedClocks / nvmlDeviceResetGpuLockedClocks & power limit constraints.
  - AMD amdgpu pp_od_clk_voltage sysfs native reader & command builder (OD_SCLK, OD_VDDGFX_OFFSET, power1_cap).
  - Cross-ecosystem .uvgpu.json (schemaVersion: 1, sourcePlatform: "UndervoltyUSB-Linux") profile builder & exporter
    100% schema-compatible with Windows GpuTuner.ps1 / UndervoltyApp.
"""

from __future__ import annotations

import ctypes
import glob
import json
import os
import re
from typing import Any, Dict, List, Optional, Tuple

from undervolty_transfer import (
    sanitize_no_paths,
    sanitize_slug,
    save_atomic_fsync,
    utc_now_iso,
)

# Empirical NVIDIA NVML constants (verified live on Blackwell RTX 5080 10DE:2C02)
NVML_SUCCESS = 0
NVML_ERROR_NOT_SUPPORTED = 3
NVML_CLOCK_GRAPHICS = 0
NVML_CLOCK_SM = 1
NVML_CLOCK_MEM = 2
NVML_PSTATE_0 = 0
NVML_TEMPERATURE_GPU = 0

PCI_VENDOR_NVIDIA = "10de"
PCI_VENDOR_AMD = "1002"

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


NVML_CLOCK_OFFSET_V1_SIZE = ctypes.sizeof(NvmlClockOffsetV1)
NVML_CLOCK_OFFSET_V1_VERSION = (1 << 24) | NVML_CLOCK_OFFSET_V1_SIZE  # 0x01000018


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
        # PCI Display Controller class = 0x03xxxx (0x0300 VGA, 0x0302 3D controller)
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

    # Prioritize discrete GPUs ahead of integrated AM5 graphics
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


def probe_amdgpu_sysfs(dev_dir: str) -> Dict[str, Any]:
    """Inspect an amdgpu PCI device directory for pp_od_clk_voltage and hwmon power/temp telemetry."""
    pp_od_path = os.path.join(dev_dir, "pp_od_clk_voltage")
    pp_od_present = os.path.isfile(pp_od_path)
    pp_od_writable = bool(pp_od_present and os.access(pp_od_path, os.W_OK))
    parsed = parse_amdgpu_pp_od_clk_voltage(_read_sysfs_str(pp_od_path)) if pp_od_present else {}

    hwmon_dirs = sorted(glob.glob(os.path.join(dev_dir, "hwmon", "hwmon*")))
    hwmon_dir = hwmon_dirs[0] if hwmon_dirs else ""
    power_w: Optional[float] = None
    power_cap_w: Optional[int] = None
    power_min_w: Optional[int] = None
    power_max_w: Optional[int] = None
    power_def_w: Optional[int] = None
    temp_c: Optional[float] = None

    if hwmon_dir:
        raw_avg = _read_sysfs_int(os.path.join(hwmon_dir, "power1_average"))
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

    return {
        "ppOdAvailable": pp_od_present,
        "ppOdWritable": pp_od_writable,
        "vfUndervoltSupported": bool(pp_od_present),
        "method": "amdgpu_pp_od" if pp_od_present else "probe_only",
        "sclkMaxMhz": parsed.get("sclkMaxMhz"),
        "sclkRangeMhz": parsed.get("sclkRangeMhz"),
        "vddgfxOffsetMv": parsed.get("vddgfxOffsetMv"),
        "vddgfxOffsetRangeMv": parsed.get("vddgfxOffsetRangeMv"),
        "powerDrawWatts": power_w,
        "powerLimitWatts": power_cap_w,
        "powerLimitDefaultWatts": power_def_w,
        "powerLimitRangeWatts": [power_min_w, power_max_w] if (power_min_w is not None and power_max_w is not None) else None,
        "tempC": temp_c,
    }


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

    def __init__(self, lib: Any = None, lib_path: Optional[str] = None) -> None:
        self._lib = lib
        self._lib_path = lib_path
        self._initialized = False

    def load_and_init(self) -> Tuple[bool, str]:
        if self._lib is None:
            candidates = [self._lib_path] if self._lib_path else ["libnvidia-ml.so.1", "libnvidia-ml.so"]
            last_err = ""
            for cand in candidates:
                if not cand:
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

    def _get_handle(self, index: int = 0) -> Tuple[int, ctypes.c_void_p]:
        fn = getattr(self._lib, "nvmlDeviceGetHandleByIndex_v2", None) or getattr(self._lib, "nvmlDeviceGetHandleByIndex", None)
        if fn is None:
            return NVML_ERROR_NOT_SUPPORTED, ctypes.c_void_p()
        _configure_cfunc(fn, [ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p)], ctypes.c_int)
        handle = ctypes.c_void_p()
        rc = int(fn(ctypes.c_uint(index), ctypes.byref(handle)))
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

        if clock_type == NVML_CLOCK_GRAPHICS:
            fn_leg = getattr(self._lib, "nvmlDeviceSetGpcClkVfOffset", None)
            if fn_leg is not None:
                _configure_cfunc(fn_leg, [ctypes.c_void_p, ctypes.c_int32], ctypes.c_int)
                rc = int(fn_leg(handle, ctypes.c_int32(int(offset_mhz))))
                return {"ok": rc == NVML_SUCCESS, "api": "nvmlDeviceSetGpcClkVfOffset", "rc": rc}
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

    def probe_device(self, index: int = 0) -> Dict[str, Any]:
        rc, handle = self._get_handle(index)
        if rc != NVML_SUCCESS:
            return {"ok": False, "error": f"NVML_HANDLE_FAILED_{rc}"}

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

        core_off = self.get_clock_offsets(handle, NVML_CLOCK_GRAPHICS)
        mem_off = self.get_clock_offsets(handle, NVML_CLOCK_MEM)

        power_min_w: Optional[int] = None
        power_max_w: Optional[int] = None
        power_def_w: Optional[int] = None
        power_cur_w: Optional[int] = None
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

        temp_c: Optional[int] = None
        fn_tmp = getattr(self._lib, "nvmlDeviceGetTemperature", None)
        if fn_tmp is not None:
            _configure_cfunc(fn_tmp, [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_uint)], ctypes.c_int)
            tv = ctypes.c_uint(0)
            if int(fn_tmp(handle, NVML_TEMPERATURE_GPU, ctypes.byref(tv))) == NVML_SUCCESS:
                temp_c = int(tv.value)

        has_lock = getattr(self._lib, "nvmlDeviceSetGpuLockedClocks", None) is not None
        vf_ok = bool(core_off.get("ok"))
        return {
            "ok": True,
            "gpuName": gpu_name,
            "driverVersion": driver_ver,
            "nvmlAvailable": True,
            "vfUndervoltSupported": vf_ok,
            "method": "nvml_clock_offset_v1_locked_cap" if vf_ok else "probe_only",
            "clockOffsetApi": core_off.get("api", "none"),
            "coreClockOffsetMhz": core_off.get("clockOffsetMhz", 0),
            "coreOffsetRangeMhz": [core_off["minClockOffsetMhz"], core_off["maxClockOffsetMhz"]] if vf_ok else None,
            "memClockOffsetMhz": mem_off.get("clockOffsetMhz", 0) if mem_off.get("ok") else 0,
            "memOffsetRangeMhz": [mem_off["minClockOffsetMhz"], mem_off["maxClockOffsetMhz"]] if mem_off.get("ok") else None,
            "lockedClocksSupported": has_lock,
            "powerLimitWatts": power_cur_w,
            "powerLimitDefaultWatts": power_def_w,
            "powerLimitRangeWatts": [power_min_w, power_max_w] if (power_min_w is not None and power_max_w is not None) else None,
            "tempC": temp_c,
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
) -> Dict[str, Any]:
    """Probe PCI GPUs, NVML / amdgpu capabilities, and saved USB .uvgpu.json profiles."""
    pci_gpus = enumerate_pci_gpus(pci_root=pci_root)
    enriched: List[Dict[str, Any]] = []

    nvml_info: Optional[Dict[str, Any]] = None
    nvml_err = ""
    has_nvidia = any(g["gpuVendor"] == "NVIDIA" for g in pci_gpus)
    if has_nvidia:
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
                    },
                    "liveTelemetry": {
                        "tempC": nvml_info.get("tempC"),
                        "powerLimitWatts": nvml_info.get("powerLimitWatts"),
                        "coreClockOffsetMhz": nvml_info.get("coreClockOffsetMhz", 0),
                        "memClockOffsetMhz": nvml_info.get("memClockOffsetMhz", 0),
                    },
                    "explanation": "Live NVIDIA NVML V/F offset & locked-clock API active via libnvidia-ml.so.1.",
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
                        "requiresKernelModule": "nvidia-open + libnvidia-ml.so.1",
                        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
                        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
                        "windowsImportReady": True,
                    },
                    "liveTelemetry": {},
                    "explanation": (
                        f"Detected {item['gpuName']} ({item['pciDeviceId']}, driver: {drv}) on the lightweight 80 MB RAM-boot image. "
                        "Live NVIDIA Blackwell/Ada V/F control requires nvidia-open kernel modules + libnvidia-ml.so.1; "
                        "craft & save an experimental .uvgpu.json profile here for 1-click Windows Undervolty import & safe TDR-guarded nvml.dll apply."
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
    return {
        "ok": True,
        "experimental": True,
        "gpuCount": len(enriched),
        "gpus": enriched,
        "primaryGpu": primary,
        "savedGpuProfiles": saved_list,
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


def build_uvgpu_profile(
    gpu_info: Optional[Dict[str, Any]] = None,
    name: str = "",
    core_clock_offset_mhz: Optional[int] = 150,
    max_locked_clock_mhz: Optional[int] = 2800,
    target_voltage_mv: Optional[int] = None,
    mem_clock_offset_mhz: Optional[int] = 0,
    power_limit_watts: Optional[int] = None,
    power_limit_pct: Optional[int] = None,
    method: str = "",
    notes: str = "",
    saved_utc: Optional[str] = None,
) -> Dict[str, Any]:
    """Build a 100% schemaVersion 1 .uvgpu.json object compatible with Windows GpuTuner.ps1 & UndervoltyApp."""
    g = gpu_info if isinstance(gpu_info, dict) else {}
    vendor = sanitize_no_paths(str(g.get("gpuVendor") or "NVIDIA"), 32) or "NVIDIA"
    gpu_name = sanitize_no_paths(str(g.get("gpuName") or "Experimental GPU Profile"), 96) or "Experimental GPU Profile"
    pci_id = sanitize_no_paths(str(g.get("pciDeviceId") or ""), 24).lower()
    drv_ver = sanitize_no_paths(str(g.get("driverVersion") or g.get("activeDriver") or "unbound"), 48)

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
    pwr_w = _opt_clamped_int(power_limit_watts, 50, 800)
    pwr_pct = _opt_clamped_int(power_limit_pct, 40, 130)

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
        notes or "Crafted in Undervolty USB Experimental GPU Lab for Windows nvml.dll / amdgpu import.",
        300,
    )

    caps_raw = g.get("capabilities") if isinstance(g.get("capabilities"), dict) else {}
    caps_clean = {
        "nvmlAvailable": bool(g.get("nvmlAvailable", False)),
        "vfUndervoltSupported": bool(g.get("vfUndervoltSupported", False)),
        "liveTuningAvailable": bool(g.get("liveTuningAvailable", False)),
        "nvmlClockOffsetV1Size": NVML_CLOCK_OFFSET_V1_SIZE,
        "nvmlClockOffsetV1Version": f"0x{NVML_CLOCK_OFFSET_V1_VERSION:08x}",
        "coreOffsetRangeMhz": caps_raw.get("coreOffsetRangeMhz"),
        "memOffsetRangeMhz": caps_raw.get("memOffsetRangeMhz"),
        "powerLimitRangeWatts": caps_raw.get("powerLimitRangeWatts"),
        "powerLimitDefaultWatts": caps_raw.get("powerLimitDefaultWatts"),
    }

    return {
        "schemaVersion": 1,
        "id": slug,
        "name": clean_name,
        "savedUtc": now_iso,
        "sourcePlatform": "UndervoltyUSB-Linux",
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
        "capabilities": caps_clean,
        "baseline": g.get("liveTelemetry") if isinstance(g.get("liveTelemetry"), dict) else {},
        "tuned": {
            "coreClockOffsetMhz": core_off,
            "maxLockedClockMhz": max_lock,
            "targetVoltageMv": target_mv,
            "memClockOffsetMhz": mem_off,
            "powerLimitWatts": pwr_w,
            "powerLimitPct": pwr_pct,
        },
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

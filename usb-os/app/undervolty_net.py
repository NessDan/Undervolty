#!/usr/bin/env python3
"""Undervolty USB Zero-Dependency LAN & Wi-Fi Networking Helper.
Supports automatic wired DHCP, pre-seeded wifi.conf on USB, and live TUI Wi-Fi connect.
"""

from __future__ import annotations

import os
import re
import shutil
import signal
import subprocess
import threading
import time
from typing import Dict, List, Optional, Tuple

WIFI_IFACE_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
_CTRL_CRED_CHARS = ("\r", "\n", "\x00")
_IPV4_CACHE_LOCK = threading.Lock()
_IPV4_CACHE_VAL: Optional[List[Tuple[str, str]]] = None
_IPV4_CACHE_TS: float = 0.0
_IPV4_DEFAULT_TTL_SEC: float = 10.0
_IPV4_EMPTY_TTL_SEC: float = 2.0


def invalidate_ipv4_cache() -> None:
    global _IPV4_CACHE_VAL, _IPV4_CACHE_TS
    with _IPV4_CACHE_LOCK:
        _IPV4_CACHE_VAL = None
        _IPV4_CACHE_TS = 0.0


def get_interface_ipv4(iface: str, force_refresh: bool = True) -> Optional[str]:
    for name, ip in list_ipv4_addresses(force_refresh=force_refresh):
        if name == iface and not ip.startswith("169.254."):
            return ip
    return None


def list_ipv4_addresses(ttl_sec: float = _IPV4_DEFAULT_TTL_SEC, force_refresh: bool = False) -> List[Tuple[str, str]]:
    """Return list of (iface, ipv4) excluding loopback (TTL-cached to avoid waking CPU 0)."""
    global _IPV4_CACHE_VAL, _IPV4_CACHE_TS
    now_m = time.monotonic()
    if not force_refresh:
        with _IPV4_CACHE_LOCK:
            if _IPV4_CACHE_VAL is not None:
                eff_ttl = max(0.0, float(ttl_sec)) if _IPV4_CACHE_VAL else min(max(0.0, float(ttl_sec)), _IPV4_EMPTY_TTL_SEC)
                if (now_m - _IPV4_CACHE_TS) < eff_ttl:
                    return list(_IPV4_CACHE_VAL)

    out: List[Tuple[str, str]] = []
    if shutil.which("ip"):
        try:
            res = subprocess.run(["ip", "-o", "-4", "addr", "show"], capture_output=True, text=True, timeout=4, check=False)
            for line in res.stdout.splitlines():
                m = re.match(r"^\d+:\s+(\S+)\s+inet\s+(\d+\.\d+\.\d+\.\d+)/", line.strip())
                if m and m.group(1) != "lo":
                    out.append((m.group(1), m.group(2)))
        except Exception:
            pass
    with _IPV4_CACHE_LOCK:
        _IPV4_CACHE_VAL = list(out)
        _IPV4_CACHE_TS = time.monotonic()
    return out


def get_primary_lan_ip(ttl_sec: float = _IPV4_DEFAULT_TTL_SEC, force_refresh: bool = False) -> Optional[str]:
    addrs = list_ipv4_addresses(ttl_sec=ttl_sec, force_refresh=force_refresh)
    for iface, ip in addrs:
        if not ip.startswith("169.254."):
            return ip
    return addrs[0][1] if addrs else None


def find_wifi_interfaces() -> List[str]:
    ifaces: List[str] = []
    sys_net = "/sys/class/net"
    if not os.path.isdir(sys_net):
        return ifaces
    for name in sorted(os.listdir(sys_net)):
        if os.path.isdir(os.path.join(sys_net, name, "wireless")):
            ifaces.append(name)
    return ifaces


def scan_wifi_ssids(iface: Optional[str] = None) -> List[str]:
    if not shutil.which("iw"):
        return []
    target = iface or (find_wifi_interfaces()[0] if find_wifi_interfaces() else None)
    if not target or not WIFI_IFACE_RE.match(target):
        return []
    subprocess.run(["ip", "link", "set", target, "up"], check=False, stderr=subprocess.DEVNULL)
    try:
        res = subprocess.run(["iw", "dev", target, "scan"], capture_output=True, text=True, timeout=12, check=False)
        ssids: List[str] = []
        for line in res.stdout.splitlines():
            m = re.match(r"^\s*SSID:\s+(.+)$", line)
            if m:
                s = m.group(1).strip()
                if s and s not in ssids:
                    ssids.append(s)
        return ssids
    except Exception:
        return []


def _is_wpa_supplicant_pid(pid: int) -> bool:
    """Return True if /proc/<pid> belongs to wpa_supplicant (prevents killing recycled PIDs)."""
    if pid <= 1:
        return False
    for proc_file in (f"/proc/{pid}/comm", f"/proc/{pid}/cmdline"):
        try:
            with open(proc_file, "rb") as f:
                raw = f.read(256)
            if b"wpa_supplicant" in raw:
                return True
        except OSError:
            continue
    return False


def _stop_wpa_pidfile(pid_path: str) -> None:
    if not os.path.isfile(pid_path):
        return
    try:
        with open(pid_path, "r", encoding="utf-8") as pf:
            old_pid = int(pf.read().strip())
        if _is_wpa_supplicant_pid(old_pid):
            os.kill(old_pid, signal.SIGTERM)
            time.sleep(0.2)
    except (OSError, ValueError):
        pass
    try:
        os.unlink(pid_path)
    except OSError:
        pass


def build_wpa_supplicant_conf(ssid: str, psk: str) -> str:
    """Build a wpa_supplicant.conf safe for arbitrary quotes/backslashes/UTF-8.

    wpa_supplicant does NOT unescape C-style \\" or \\\\ inside regular double-quoted strings:
      - Hex-encoded unquoted ssid=<hex> passes exact raw UTF-8 bytes with zero quoting ambiguity.
      - Raw psk="<psk>" (with \\r/\\n/\\0 rejected) preserves exact passphrase characters for both
        WPA2-PSK and WPA3-SAE; 64-hex pre-shared keys are written unquoted.
    """
    hex_ssid = ssid.encode("utf-8").hex()
    if not psk:
        return f"ctrl_interface=/var/run/wpa_supplicant\nnetwork={{\n  ssid={hex_ssid}\n  key_mgmt=NONE\n}}\n"
    if re.fullmatch(r"[0-9A-Fa-f]{64}", psk):
        return f"ctrl_interface=/var/run/wpa_supplicant\nnetwork={{\n  ssid={hex_ssid}\n  psk={psk}\n}}\n"
    return f'ctrl_interface=/var/run/wpa_supplicant\nnetwork={{\n  ssid={hex_ssid}\n  psk="{psk}"\n}}\n'


def connect_wifi(ssid: str, psk: str, iface: Optional[str] = None, save_conf_path: str = "") -> Dict[str, object]:
    if not isinstance(ssid, str) or not isinstance(psk, str):
        return {"ok": False, "error": "INVALID_WIFI_CREDENTIALS"}
    if any(ch in ssid for ch in _CTRL_CRED_CHARS) or any(ch in psk for ch in _CTRL_CRED_CHARS):
        return {"ok": False, "error": "INVALID_WIFI_CREDENTIALS"}
    if not ssid.strip():
        return {"ok": False, "error": "INVALID_WIFI_CREDENTIALS"}

    if iface is not None:
        if not isinstance(iface, str) or not WIFI_IFACE_RE.match(iface):
            return {"ok": False, "error": "INVALID_WIFI_INTERFACE"}
        target: Optional[str] = iface
    else:
        found_ifaces = find_wifi_interfaces()
        target = found_ifaces[0] if found_ifaces else None
        if not target:
            return {"ok": False, "error": "NO_WIFI_ADAPTER"}
        if not WIFI_IFACE_RE.match(target):
            return {"ok": False, "error": "INVALID_WIFI_INTERFACE"}

    if not shutil.which("wpa_supplicant"):
        return {"ok": False, "error": "WPA_SUPPLICANT_MISSING"}

    conf_path = f"/tmp/uv_wpa_{target}.conf"
    pid_path = f"/var/run/uv_wpa_{target}.pid"
    content = build_wpa_supplicant_conf(ssid, psk)
    with open(conf_path, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(conf_path, 0o600)

    os.makedirs("/var/run", exist_ok=True)
    _stop_wpa_pidfile(pid_path)
    subprocess.run(["ip", "link", "set", target, "up"], check=False, stderr=subprocess.DEVNULL)
    subprocess.run(
        ["wpa_supplicant", "-B", "-i", target, "-c", conf_path, "-P", pid_path],
        check=False,
        stderr=subprocess.DEVNULL,
    )

    # Wait up to 8s for WPA2/WPA3 association before requesting DHCP lease
    carrier_path = f"/sys/class/net/{target}/carrier"
    oper_path = f"/sys/class/net/{target}/operstate"
    deadline = time.monotonic() + 8.0
    while time.monotonic() < deadline:
        try:
            with open(oper_path, "r", encoding="utf-8") as f:
                if f.read().strip() == "up":
                    break
        except OSError:
            pass
        try:
            with open(carrier_path, "r", encoding="utf-8") as f:
                if f.read().strip() == "1":
                    break
        except OSError:
            pass
        time.sleep(0.4)

    if shutil.which("udhcpc"):
        subprocess.run(["udhcpc", "-i", target, "-n", "-q", "-t", "6", "-s", "/usr/share/undervolty/udhcpc.script"],
                       check=False, timeout=20)

    if save_conf_path:
        try:
            os.makedirs(os.path.dirname(save_conf_path), exist_ok=True)
            with open(save_conf_path, "w", encoding="utf-8") as f:
                f.write(f"SSID={ssid}\nPSK={psk}\n")
        except OSError:
            pass

    invalidate_ipv4_cache()
    ip = get_interface_ipv4(target, force_refresh=True)
    return {"ok": bool(ip), "iface": target, "ip": ip or ""}


def _unwrap_matching_quotes(val: str) -> str:
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
        return val[1:-1]
    return val


def auto_connect_saved_wifi(conf_path: str) -> Optional[Dict[str, object]]:
    if not conf_path or not os.path.isfile(conf_path):
        return None
    ssid = ""
    psk = ""
    try:
        with open(conf_path, "r", encoding="utf-8") as f:
            for line in f:
                raw_line = line.rstrip("\r\n")
                stripped = raw_line.strip()
                if not stripped or stripped.startswith("#") or "=" not in raw_line:
                    continue
                k, v = raw_line.split("=", 1)
                key = k.strip().upper()
                if key == "SSID":
                    ssid = _unwrap_matching_quotes(v.strip())
                elif key in ("PSK", "PASSWORD", "PASS"):
                    psk = _unwrap_matching_quotes(v)
    except OSError:
        return None
    if not ssid:
        return None
    return connect_wifi(ssid, psk)

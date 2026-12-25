#!/usr/bin/env python3
"""Undervolty USB Zero-Dependency LAN & Wi-Fi Networking Helper.
Supports automatic wired DHCP, pre-seeded wifi.conf on USB, and live TUI Wi-Fi connect.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import time
from typing import Dict, List, Optional, Tuple


def get_interface_ipv4(iface: str) -> Optional[str]:
    for name, ip in list_ipv4_addresses():
        if name == iface and not ip.startswith("169.254."):
            return ip
    return None


def list_ipv4_addresses() -> List[Tuple[str, str]]:
    """Return list of (iface, ipv4) excluding loopback."""
    out: List[Tuple[str, str]] = []
    if not shutil.which("ip"):
        return out
    try:
        res = subprocess.run(["ip", "-o", "-4", "addr", "show"], capture_output=True, text=True, timeout=4, check=False)
        for line in res.stdout.splitlines():
            m = re.match(r"^\d+:\s+(\S+)\s+inet\s+(\d+\.\d+\.\d+\.\d+)/", line.strip())
            if m and m.group(1) != "lo":
                out.append((m.group(1), m.group(2)))
    except Exception:
        pass
    return out


def get_primary_lan_ip() -> Optional[str]:
    addrs = list_ipv4_addresses()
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
    if not target:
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


def connect_wifi(ssid: str, psk: str, iface: Optional[str] = None, save_conf_path: str = "") -> Dict[str, object]:
    target = iface or (find_wifi_interfaces()[0] if find_wifi_interfaces() else None)
    if not target:
        return {"ok": False, "error": "NO_WIFI_ADAPTER"}
    if not shutil.which("wpa_supplicant"):
        return {"ok": False, "error": "WPA_SUPPLICANT_MISSING"}

    conf_path = "/tmp/uv_wpa.conf"
    esc_ssid = ssid.replace("\\", "\\\\").replace('"', '\\"')
    esc_psk = psk.replace("\\", "\\\\").replace('"', '\\"')
    if psk:
        content = f'ctrl_interface=/var/run/wpa_supplicant\nnetwork={{\n  ssid="{esc_ssid}"\n  psk="{esc_psk}"\n}}\n'
    else:
        content = f'ctrl_interface=/var/run/wpa_supplicant\nnetwork={{\n  ssid="{esc_ssid}"\n  key_mgmt=NONE\n}}\n'
    with open(conf_path, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(conf_path, 0o600)

    subprocess.run(["pkill", "-f", f"wpa_supplicant.*{target}"], check=False, stderr=subprocess.DEVNULL)
    subprocess.run(["ip", "link", "set", target, "up"], check=False, stderr=subprocess.DEVNULL)
    subprocess.run(["wpa_supplicant", "-B", "-i", target, "-c", conf_path], check=False, stderr=subprocess.DEVNULL)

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

    ip = get_interface_ipv4(target)
    return {"ok": bool(ip), "iface": target, "ip": ip or ""}


def auto_connect_saved_wifi(conf_path: str) -> Optional[Dict[str, object]]:
    if not conf_path or not os.path.isfile(conf_path):
        return None
    ssid = ""
    psk = ""
    try:
        with open(conf_path, "r", encoding="utf-8") as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#") or "=" not in s:
                    continue
                k, v = s.split("=", 1)
                if k.strip().upper() == "SSID":
                    ssid = v.strip().strip('"').strip("'")
                elif k.strip().upper() in ("PSK", "PASSWORD", "PASS"):
                    psk = v.strip().strip('"').strip("'")
    except OSError:
        return None
    if not ssid:
        return None
    return connect_wifi(ssid, psk)

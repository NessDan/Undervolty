#!/usr/bin/env python3
"""Undervolty USB Hardware Abstraction, Native Linux Stresser Runner (y-cruncher + mprime),
Hardware Watchdog (/dev/watchdog / sp5100_tco), pstore Crash Log Reader,
Housekeeping CPU Pinning, and UEFI Reboot-to-BIOS helper.
"""

from __future__ import annotations

import datetime as dt
import errno
import fcntl
import glob
import hashlib
import json
import os
import re
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple

WDIOC_SETTIMEOUT = 0xC0045706
WDIOC_KEEPALIVE = 0x80045705
FS_IOC_GETFLAGS = 0x80086601
FS_IOC_SETFLAGS = 0x40086602
FS_IMMUTABLE_FL = 0x00000010
EFI_OS_INDICATIONS_PATH = "/sys/firmware/efi/efivars/OsIndications-8be4df61-93ca-11d2-aa0d-00e098032b8c"
EFI_OS_INDICATIONS_SUP_PATH = "/sys/firmware/efi/efivars/OsIndicationsSupported-8be4df61-93ca-11d2-aa0d-00e098032b8c"
# Allow AMD's SMU to regulate normally at hardware TjMax (e.g. 95C on Zen 5 / 9950X3D)
# and only abort on genuine sustained cooling failure (+3C above TjMax for 10s = 20 x 0.5s polls).
EMERGENCY_THERMAL_ABORT_MARGIN_C = 3.0
THERMAL_ABORT_CONSECUTIVE_POLLS = 20
MAX_PLAUSIBLE_TEMP_C = 135.0


def parse_cpulist(spec: str) -> List[int]:
    cpus: List[int] = []
    text = (spec or "").strip()
    if not text or text.lower() in ("(null)", "none", "null"):
        return cpus
    for part in text.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            lo_s, hi_s = part.split("-", 1)
            lo_s, hi_s = lo_s.strip(), hi_s.strip()
            if lo_s.isdigit() and hi_s.isdigit():
                lo, hi = int(lo_s), int(hi_s)
                if hi >= lo:
                    cpus.extend(range(lo, hi + 1))
        elif part.isdigit():
            cpus.append(int(part))
    return sorted(set(cpus))


def get_all_online_cpus() -> List[int]:
    """Return all online OS logical CPU IDs (including isolated CPUs)."""
    try:
        if os.path.exists("/sys/devices/system/cpu/online"):
            with open("/sys/devices/system/cpu/online", "r", encoding="utf-8") as f:
                cpus = parse_cpulist(f.read())
                if cpus:
                    return cpus
    except Exception:
        pass
    return list(range(max(1, os.cpu_count() or 1)))


def pin_to_housekeeping_cpu() -> List[int]:
    """Pin current process/thread to housekeeping CPU 0 (excluding nohz_full / isolated CPUs)."""
    try:
        online = set(get_all_online_cpus())
        excluded: set[int] = set()
        for sysfs_path in (
            "/sys/devices/system/cpu/isolated",
            "/sys/devices/system/cpu/nohz_full",
        ):
            if os.path.exists(sysfs_path):
                with open(sysfs_path, "r", encoding="utf-8") as f:
                    excluded.update(parse_cpulist(f.read()))
        hk = sorted(online - excluded)
        if not hk:
            hk = [min(online)] if online else [0]
        target = hk[0]
        os.sched_setaffinity(0, {target})
        return [target]
    except Exception:
        return [0]


def get_runtime_ipc_dir(data_root: str) -> str:
    """Return a per-data_root RAM-backed runtime IPC directory (/run/undervolty or tempdir)."""
    key = hashlib.sha256(os.path.abspath(data_root).encode("utf-8")).hexdigest()[:12]
    base = "/run/undervolty" if (os.path.isdir("/run") and os.access("/run", os.W_OK)) else os.path.join(tempfile.gettempdir(), "undervolty-ipc")
    return os.path.join(base, key)


def get_control_cmd_paths(data_root: str) -> List[str]:
    """Return [primary USB path, fallback RAM IPC path] for ephemeral control commands."""
    primary = os.path.join(os.path.abspath(data_root), "control", "command.json")
    fallback = os.path.join(get_runtime_ipc_dir(data_root), "command.json")
    return [primary, fallback]


def write_control_command(data_root: str, action: str) -> str:
    """Queue a pause/abort control command, falling back cleanly to RAM IPC if USB is read-only."""
    payload = json.dumps({
        "action": str(action).lower().strip(),
        "utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
    }).encode("utf-8")
    last_err: Optional[OSError] = None
    for path in get_control_cmd_paths(data_root):
        try:
            parent = os.path.dirname(path)
            os.makedirs(parent, exist_ok=True)
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                os.write(fd, payload)
                os.fsync(fd)
            finally:
                os.close(fd)
            os.replace(tmp, path)
            return path
        except OSError as exc:
            last_err = exc
            continue
    if last_err is not None:
        raise last_err
    return get_control_cmd_paths(data_root)[-1]


def read_control_command(data_root: str) -> Optional[Dict[str, Any]]:
    """Read queued pause/abort control command from either USB or RAM IPC fallback."""
    for path in get_control_cmd_paths(data_root):
        if not os.path.isfile(path):
            continue
        try:
            with open(path, "r", encoding="utf-8") as f:
                obj = json.load(f)
            if isinstance(obj, dict) and obj.get("action"):
                return obj
        except Exception:
            continue
    return None


def clear_control_commands(data_root: str) -> None:
    """Clear any queued control commands across both USB and RAM IPC fallback."""
    for path in get_control_cmd_paths(data_root):
        if os.path.exists(path):
            try:
                os.unlink(path)
            except OSError:
                pass


def _auto_resume_status_path(data_root: str) -> str:
    return os.path.join(get_runtime_ipc_dir(data_root), "auto_resume.json")


def write_auto_resume_status(data_root: str, payload: Dict[str, Any]) -> None:
    """Publish live boot auto-resume countdown state in RAM (zero USB flash wear)."""
    path = _auto_resume_status_path(data_root)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "wb") as f:
            f.write(json.dumps(payload).encode("utf-8"))
        os.replace(tmp, path)
    except OSError:
        pass


def read_auto_resume_status(data_root: str) -> Optional[Dict[str, Any]]:
    """Read active boot auto-resume countdown status from RAM if still live."""
    path = _auto_resume_status_path(data_root)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if not isinstance(obj, dict) or not obj.get("active"):
            return None
        expires = float(obj.get("expiresEpoch") or 0.0)
        if expires > 0.0 and time.time() > (expires + 2.0):
            return None
        return obj
    except Exception:
        return None


def clear_auto_resume_status(data_root: str) -> None:
    path = _auto_resume_status_path(data_root)
    if os.path.exists(path):
        try:
            os.unlink(path)
        except OSError:
            pass


class OrchestratorLock:
    """Cross-process exclusive flock preventing Web UI, TUI, and init auto-resume
    from ever launching duplicate concurrent orchestrator instances."""

    def __init__(self, data_root: str) -> None:
        self.state_dir = os.path.join(os.path.abspath(data_root), "state")
        self.lock_path = os.path.join(self.state_dir, "orchestrator.lock")
        self._fd: Optional[int] = None

    def acquire(self) -> bool:
        os.makedirs(self.state_dir, exist_ok=True)
        fd = os.open(self.lock_path, os.O_CREAT | os.O_RDWR | os.O_CLOEXEC, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return False
        os.ftruncate(fd, 0)
        os.write(fd, f"{os.getpid()}\n".encode("ascii"))
        self._fd = fd
        return True

    def release(self) -> None:
        if self._fd is None:
            return
        try:
            fcntl.flock(self._fd, fcntl.LOCK_UN)
        except OSError:
            pass
        try:
            os.close(self._fd)
        except OSError:
            pass
        self._fd = None


def is_orchestrator_running(data_root: str) -> bool:
    """Return True if any process currently holds the exclusive orchestrator flock."""
    lock_path = os.path.join(os.path.abspath(data_root), "state", "orchestrator.lock")
    if not os.path.exists(lock_path):
        return False
    fd = None
    try:
        fd = os.open(lock_path, os.O_RDWR | os.O_CLOEXEC)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except OSError:
        return True
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass


class HardwareWatchdog:
    """AMD AM5 sp5100_tco / Linux /dev/watchdog supervisor.
    Automatically hard-resets the system if a CO test hard-freezes without rebooting.
    Writes magic 'V' before close on graceful shutdown so pausing/exiting never resets.
    """

    def __init__(self, device: str = "/dev/watchdog", timeout_sec: int = 60) -> None:
        self.device = device
        self.timeout_sec = max(15, min(120, int(timeout_sec)))
        self._fd: Optional[int] = None
        self.armed = False

    def arm(self) -> bool:
        if self.armed:
            return True
        if not os.path.exists(self.device):
            return False
        try:
            fd = os.open(self.device, os.O_RDWR | os.O_CLOEXEC)
            buf = struct.pack("I", self.timeout_sec)
            try:
                fcntl.ioctl(fd, WDIOC_SETTIMEOUT, buf)
            except OSError:
                pass
            self._fd = fd
            self.armed = True
            self.ping()
            return True
        except OSError:
            return False

    def ping(self) -> None:
        if not self.armed or self._fd is None:
            return
        try:
            os.write(self._fd, b"\x00")
        except OSError:
            pass

    def disarm(self) -> None:
        if not self.armed or self._fd is None:
            return
        try:
            # Magic close character 'V' tells Linux watchdog driver to stop cleanly
            os.write(self._fd, b"V")
        except OSError:
            pass
        try:
            os.close(self._fd)
        except OSError:
            pass
        self._fd = None
        self.armed = False


def read_pstore_crash_logs(clear: bool = False) -> List[Dict[str, str]]:
    """Collect any UEFI pstore / ramoops / MCE logs preserved across a hard crash reboot."""
    logs: List[Dict[str, str]] = []
    if not os.path.isdir("/sys/fs/pstore"):
        return logs
    for p in sorted(glob.glob("/sys/fs/pstore/*")):
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                text = f.read(4096)
            logs.append({"file": os.path.basename(p), "snippet": text[:1000]})
            if clear:
                os.unlink(p)
        except OSError:
            continue
    return logs


def check_uefi_bios_reboot_supported() -> bool:
    if not os.path.exists(EFI_OS_INDICATIONS_SUP_PATH):
        return False
    try:
        with open(EFI_OS_INDICATIONS_SUP_PATH, "rb") as f:
            raw = f.read()
        if len(raw) >= 12:
            _attrs, flags = struct.unpack("<IQ", raw[:12])
            return bool(flags & 0x1)
    except OSError:
        pass
    return False


def clear_immutable_flag(path: str) -> bool:
    """Clear Linux FS_IMMUTABLE_FL on an existing file (e.g. efivarfs) via pure-Python ioctl.

    Returns True if the immutable bit was set and cleared, False if file does not exist,
    the bit was not set, or the filesystem does not support FS_IOC_GETFLAGS/SETFLAGS.
    """
    if not path or not os.path.exists(path):
        return False
    open_flags = os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(path, open_flags)
    try:
        buf = bytearray(8)
        fcntl.ioctl(fd, FS_IOC_GETFLAGS, buf, True)
        flags = struct.unpack_from("<I", buf, 0)[0]
        if flags & FS_IMMUTABLE_FL:
            struct.pack_into("<I", buf, 0, flags & ~FS_IMMUTABLE_FL)
            fcntl.ioctl(fd, FS_IOC_SETFLAGS, buf, True)
            return True
        return False
    except OSError as exc:
        if exc.errno in (errno.ENOTTY, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS):
            return False
        raise
    finally:
        os.close(fd)


def reboot_to_uefi_bios(dry_run: bool = False) -> Dict[str, Any]:
    """Set EFI OsIndications bit 0 (BOOT_TO_FW_UI) and reboot directly into UEFI BIOS."""
    supported = check_uefi_bios_reboot_supported()
    if dry_run:
        return {"ok": True, "dryRun": True, "uefiFwSetupSupported": supported}
    if supported:
        try:
            existing_val = 0
            # Clear FS_IMMUTABLE_FL directly via pure-Python ioctl (no external chattr binary in initramfs)
            if os.path.exists(EFI_OS_INDICATIONS_PATH):
                try:
                    with open(EFI_OS_INDICATIONS_PATH, "rb") as rf:
                        raw = rf.read(12)
                    if len(raw) >= 12:
                        _attrs, existing_val = struct.unpack("<IQ", raw[:12])
                except OSError:
                    existing_val = 0
                clear_immutable_flag(EFI_OS_INDICATIONS_PATH)
            # Attributes = NV | BS | RT (0x00000007), Value = existing | EFI_OS_INDICATIONS_BOOT_TO_FW_UI (1)
            payload = struct.pack("<IQ", 0x00000007, existing_val | 0x0000000000000001)
            # Write in a single unbuffered syscall without O_TRUNC (matching systemd efivar_set_raw)
            fd = os.open(
                EFI_OS_INDICATIONS_PATH,
                os.O_WRONLY | os.O_CREAT | getattr(os, "O_CLOEXEC", 0),
                0o644,
            )
            try:
                os.write(fd, payload)
            finally:
                os.close(fd)
        except OSError as e:
            return {"ok": False, "error": "EFIVAR_WRITE_FAILED", "detail": str(e)}

    subprocess.run(["sync"], check=False)
    for cmd in (["reboot", "-f"], ["busybox", "reboot", "-f"]):
        if shutil.which(cmd[0]):
            subprocess.Popen(cmd)
            return {"ok": True, "uefiFwSetupRequested": supported}
    return {"ok": False, "error": "REBOOT_CMD_NOT_FOUND"}


def get_cpu_isa_flags(cpuinfo_text: Optional[str] = None) -> set[str]:
    """Return lowercase x86 ISA flags (e.g. 'avx2', 'avx512f') parsed from /proc/cpuinfo."""
    text = cpuinfo_text
    if text is None:
        try:
            with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
                text = f.read(65536)
        except OSError:
            return set()
    flags: set[str] = set()
    for line in text.splitlines():
        if line.lower().startswith("flags") and ":" in line:
            flags.update(tok.strip().lower() for tok in line.split(":", 1)[1].split() if tok.strip())
            break
    return flags


def get_kernel_lockdown_mode(raw_text: Optional[str] = None) -> str:
    """Return active Linux kernel lockdown mode ('none', 'integrity', or 'confidentiality')."""
    text = raw_text
    if text is None:
        try:
            with open("/sys/kernel/security/lockdown", "r", encoding="utf-8", errors="replace") as f:
                text = f.read(256)
        except OSError:
            return "none"
    m = re.search(r"\[([a-zA-Z0-9_-]+)\]", text or "")
    if not m:
        return "none"
    return m.group(1).strip().lower()


def find_stress_binaries(extra_dirs: Sequence[str] = ()) -> Dict[str, Optional[str]]:
    """Locate native Linux y-cruncher (launcher + Komari/Kizuna/Kagari profile binaries) and mprime."""
    base_dirs = list(extra_dirs) + [
        "/opt/undervolty/stressers/y-cruncher",
        "/opt/undervolty/stressers/mprime",
        "/opt/undervolty/stressers",
        "/mnt/usb/undervolty/tools/y-cruncher",
        "/mnt/usb/undervolty/tools/mprime",
        "/mnt/usb/undervolty/tools",
        "/usr/local/bin",
        "/usr/bin",
    ]
    # Expand up to 2 levels of subdirectories (e.g. "stressers/y-cruncher/y-cruncher v0.8.7-static/")
    search_dirs: List[str] = []
    seen_dirs: set[str] = set()

    def _add_dir(path: str, depth: int) -> None:
        if not path or path in seen_dirs or not os.path.isdir(path):
            return
        seen_dirs.add(path)
        search_dirs.append(path)
        if depth <= 0:
            return
        try:
            for entry in sorted(os.listdir(path)):
                if entry.startswith("."):
                    continue
                sub = os.path.join(path, entry)
                if os.path.isdir(sub) and not os.path.islink(sub):
                    _add_dir(sub, depth - 1)
        except OSError:
            pass

    for d in base_dirs:
        _add_dir(d, 2)

    found: Dict[str, Optional[str]] = {
        "ycruncher": None,
        "ycruncher_komari": None,
        "ycruncher_kizuna": None,
        "ycruncher_kagari": None,
        "mprime": None,
    }
    for d in search_dirs:
        if not found["ycruncher"]:
            for name in ("y-cruncher", "y-cruncher-bin"):
                cand = os.path.join(d, name)
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    found["ycruncher"] = cand
                    break
        if not found["ycruncher_komari"]:
            for rel in ("Binaries/24-ZN5 ~ Komari", "24-ZN5 ~ Komari"):
                cand = os.path.join(d, rel)
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    found["ycruncher_komari"] = cand
                    break
        if not found["ycruncher_kizuna"]:
            for rel in ("Binaries/22-ZN4 ~ Kizuna", "22-ZN4 ~ Kizuna"):
                cand = os.path.join(d, rel)
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    found["ycruncher_kizuna"] = cand
                    break
        if not found["ycruncher_kagari"]:
            for rel in ("Binaries/19-ZN2 ~ Kagari", "19-ZN2 ~ Kagari"):
                cand = os.path.join(d, rel)
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    found["ycruncher_kagari"] = cand
                    break
        if not found["mprime"]:
            for name in ("mprime", "prime95"):
                cand = os.path.join(d, name)
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    found["mprime"] = cand
                    break
    return found


YCRUNCHER_ERROR_RE = re.compile(
    r"Coefficient is too large|Hardware Error|Hardware Failure|Logical Error|Computation failed|"
    r"AlgorithmFailedException|StressTestFailedException|Checksum Mismatch|"
    r"CORRUPTION|[1-9]\d*\s+error\(s\)\s+(?:detected|encountered)|"
    r"Total Errors:\s*[1-9]|Stopping test|FATAL ERROR|ROUNDING|ILLEGAL SUMOUT",
    re.I,
)


def build_ycruncher_stress_cfg(
    workload: str,
    os_cpus: Sequence[int],
    duration_sec: float,
) -> str:
    """Generate an official y-cruncher StressTest config file (matching scripts/lib/StressRunners.ps1)."""
    effective_cpus = list(os_cpus) if os_cpus else get_all_online_cpus()
    if "vt3" in workload:
        tests = ["VT3"]
        mem_mb = 512
    elif "kizuna" in workload:
        tests = ["BKT", "BBP", "VT3"]
        mem_mb = 512 if len(effective_cpus) > 2 else 256
    else:
        tests = ["VT3", "BBP", "BKT"]
        mem_mb = 512 if len(effective_cpus) > 2 else 256

    total_sec = max(5, int(round(duration_sec)))
    max_tests = max(1, total_sec // 8)
    tests = tests[:max_tests]
    per_test_sec = max(5, total_sec // max(1, len(tests)))
    total_mem_bytes = int(mem_mb) * 1024 * 1024
    tests_block = "\n".join(f'            "{t}"' for t in tests)
    cores_block = " ".join(str(int(c)) for c in effective_cpus)

    return (
        "{\n"
        '    Action : "StressTest"\n'
        "    StressTest : {\n"
        '        AllocateLocally : "true"\n'
        f"        LogicalCores : [{cores_block}]\n"
        f"        TotalMemory : {total_mem_bytes}\n"
        f"        SecondsPerTest : {per_test_sec}\n"
        f"        SecondsTotal : {total_sec}\n"
        '        StopOnError : "true"\n'
        "        Tests : [\n"
        f"{tests_block}\n"
        "        ]\n"
        "    }\n"
        "}\n"
    )


class C0WarmHandoffScope:
    """Pinned user-mode C0 warm-handoff bridge backed by `uv-hwctl hold-c0`.

    Holds target OS CPUs actively in C0 across SMU CO mutations and stress-process
    handoffs to prevent accidental C6 load-to-idle VRM cliffs, while pausing cleanly
    via SIGUSR1/SIGUSR2 around intentional MWAITX/cliff-drop and micro-stretch checks.
    """

    def __init__(
        self,
        hwctl_bin: Optional[str],
        os_cpus: Sequence[int],
        max_sec: int = 0,
        enabled: bool = True,
        event_log: Optional[List[Tuple[str, Any]]] = None,
        owner: Optional[Any] = None,
    ) -> None:
        self.hwctl_bin = hwctl_bin
        self.os_cpus = [int(c) for c in os_cpus]
        # 0 = no premature SIGALRM death in long Phase 4 Overnight/FullWeek profiles;
        # uv-hwctl uses PR_SET_PDEATHSIG + getppid()==1 so zero orphan spinners can survive.
        req_max = int(max_sec)
        self.max_sec = 0 if req_max <= 0 else min(86400, req_max)
        self.enabled = bool(enabled)
        self.event_log = event_log
        self._owner = owner
        self._prev_owner_scope: Optional[Any] = None
        self._proc: Optional[subprocess.Popen] = None
        self.active = False
        self.paused = False

    def _spawn_proc(self) -> bool:
        if not self.enabled or not self.hwctl_bin or not os.path.isfile(self.hwctl_bin):
            return False
        cpu_spec = ",".join(str(c) for c in self.os_cpus) if self.os_cpus else "all"
        try:
            proc = subprocess.Popen(
                [self.hwctl_bin, "hold-c0", "--cpus", cpu_spec, "--max-sec", str(self.max_sec)],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                bufsize=1,
            )
            self._proc = proc
            if proc.stdout is not None:
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline:
                    if proc.poll() is not None:
                        break
                    rlist, _, _ = select.select([proc.stdout], [], [], max(0.05, deadline - time.monotonic()))
                    if rlist:
                        line = proc.stdout.readline()
                        if line.strip() == "READY":
                            self.active = True
                            return True
                        if not line:
                            break
            if proc.poll() is None:
                self.active = True
                return True
        except OSError:
            pass
        self._terminate_proc()
        return False

    def _terminate_proc(self) -> None:
        proc = self._proc
        self._proc = None
        if proc is None:
            return
        try:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=1.0)
        except OSError:
            pass
        finally:
            if proc.stdout is not None:
                try:
                    proc.stdout.close()
                except OSError:
                    pass

    def start(self) -> bool:
        if self.event_log is not None:
            self.event_log.append(("start", list(self.os_cpus)))
        self.paused = False
        if not self.enabled or not self.hwctl_bin or not os.path.isfile(self.hwctl_bin):
            return False
        if self._spawn_proc():
            return True
        self.active = False
        return False

    def pause(self, settle_ms: int = 10) -> None:
        if self.paused:
            return
        if self.event_log is not None:
            self.event_log.append(("pause", list(self.os_cpus)))
        self.paused = True
        if self._proc is not None and self._proc.poll() is None and hasattr(signal, "SIGUSR1"):
            try:
                self._proc.send_signal(signal.SIGUSR1)
                if settle_ms > 0:
                    time.sleep(settle_ms / 1000.0)
            except OSError:
                pass

    def resume(self, settle_ms: int = 15) -> None:
        proc_dead = self.enabled and self.active and (self._proc is None or self._proc.poll() is not None)
        if not self.paused and not proc_dead:
            return
        if self.paused and self.event_log is not None:
            self.event_log.append(("resume", list(self.os_cpus)))
        self.paused = False
        if proc_dead:
            self._terminate_proc()
            self.active = self._spawn_proc()
            if self.active and settle_ms > 0:
                time.sleep(settle_ms / 1000.0)
            return
        if self._proc is not None and self._proc.poll() is None and hasattr(signal, "SIGUSR2"):
            try:
                self._proc.send_signal(signal.SIGUSR2)
                if settle_ms > 0:
                    time.sleep(settle_ms / 1000.0)
            except OSError:
                pass

    def stop(self) -> None:
        if self.event_log is not None:
            self.event_log.append(("stop", list(self.os_cpus)))
        self.active = False
        self.paused = False
        self._terminate_proc()

    def __enter__(self) -> "C0WarmHandoffScope":
        if self._owner is not None:
            self._prev_owner_scope = getattr(self._owner, "_active_c0_scope", None)
            self._owner._active_c0_scope = self
        self.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        try:
            self.stop()
        finally:
            if self._owner is not None:
                self._owner._active_c0_scope = self._prev_owner_scope
                self._prev_owner_scope = None


class HardwareBackend:
    """Real Linux Ring-0 hardware backend calling uv-hwctl -> /dev/undervolty_smu."""

    def __init__(
        self,
        hwctl_bin: str = "/usr/local/bin/uv-hwctl",
        soft_clamp_khz: int = 3800000,
        allow_external_stressers: bool = True,
    ) -> None:
        self.hwctl_bin = hwctl_bin if os.path.exists(hwctl_bin) else (shutil.which("uv-hwctl") or hwctl_bin)
        self.soft_clamp_khz = soft_clamp_khz
        self.allow_external_stressers = bool(allow_external_stressers)
        self.thermal_abort_margin_c = EMERGENCY_THERMAL_ABORT_MARGIN_C
        self.thermal_abort_polls = THERMAL_ABORT_CONSECUTIVE_POLLS
        self.cpu_flags: Optional[set[str]] = get_cpu_isa_flags()
        self.stress_bins = find_stress_binaries()
        self.watchdog: Optional[HardwareWatchdog] = None
        self._active_c0_scope: Optional[C0WarmHandoffScope] = None

    def _run(
        self,
        args: List[str],
        timeout_sec: int = 90,
        watchdog: Optional[HardwareWatchdog] = None,
    ) -> Dict[str, Any]:
        wd = watchdog or self.watchdog
        if wd:
            wd.ping()
        proc = subprocess.Popen(
            [self.hwctl_bin] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = time.monotonic() + max(1.0, float(timeout_sec))
        out, err = "", ""
        while True:
            if wd:
                wd.ping()
            rem = deadline - time.monotonic()
            if rem <= 0.0:
                proc.kill()
                try:
                    out, err = proc.communicate(timeout=2.0)
                except Exception:
                    pass
                raise subprocess.TimeoutExpired([self.hwctl_bin] + args, timeout_sec, output=out, stderr=err)
            try:
                out, err = proc.communicate(timeout=min(0.5, rem))
                break
            except subprocess.TimeoutExpired:
                continue
        if wd:
            wd.ping()
        raw = (out or "").strip() or (err or "").strip()
        try:
            data = json.loads(raw)
        except Exception:
            data = {"ok": False, "error": "INVALID_JSON", "exitCode": proc.returncode, "raw": raw[:400]}
        data.setdefault("exitCode", proc.returncode)
        return data

    def info(self) -> Dict[str, Any]:
        return self._run(["info"])

    def platform_tune(self, vcache_mode: Optional[str] = "frequency") -> Dict[str, Any]:
        args = ["platform-tune"]
        if vcache_mode:
            args += ["--vcache-mode", vcache_mode]
        return self._run(args)

    def get_co(self) -> Dict[str, Any]:
        return self._run(["get-co"])

    def set_co_single(self, core: int, offset: int) -> Dict[str, Any]:
        args = ["set-co", "--core", str(core), "--offset", str(offset)]
        if self.soft_clamp_khz > 0:
            args += ["--soft-clamp-khz", str(self.soft_clamp_khz)]
        return self._run(args)

    def set_co_map(self, co_map: Dict[int, int]) -> Dict[str, Any]:
        spec = ",".join(f"{k}:{v}" for k, v in sorted(co_map.items()))
        args = ["set-co", "--map", spec]
        if self.soft_clamp_khz > 0:
            args += ["--soft-clamp-khz", str(self.soft_clamp_khz)]
        return self._run(args)

    def isolate_co(self, core: int, offset: int) -> Dict[str, Any]:
        args = ["isolate-co", "--core", str(core), "--offset", str(offset)]
        if self.soft_clamp_khz > 0:
            args += ["--soft-clamp-khz", str(self.soft_clamp_khz)]
        return self._run(args)

    def reset_co(self) -> Dict[str, Any]:
        return self._run(["reset-co"])

    def get_cs(self) -> Dict[str, Any]:
        return self._run(["get-cs"])

    def set_cs(self, spec: str) -> Dict[str, Any]:
        return self._run(["set-cs", "--spec", spec])

    def reset_cs(self) -> Dict[str, Any]:
        return self._run(["reset-cs"])

    def set_pbo(self, ppt: Optional[int] = None, tdc: Optional[int] = None,
                edc: Optional[int] = None, tctl: Optional[int] = None,
                fmax: Optional[int] = None, scalar: Optional[int] = None) -> Dict[str, Any]:
        args = ["set-pbo"]
        if ppt is not None: args += ["--ppt", str(ppt)]
        if tdc is not None: args += ["--tdc", str(tdc)]
        if edc is not None: args += ["--edc", str(edc)]
        if tctl is not None: args += ["--tctl", str(tctl)]
        if fmax is not None: args += ["--fmax", str(fmax)]
        if scalar is not None: args += ["--scalar", str(scalar)]
        return self._run(args)

    def telemetry(self) -> Dict[str, Any]:
        return self._run(["telemetry"])

    def stretch(self, core: int, window_us: int = 250) -> Dict[str, Any]:
        return self._run(["stretch", "--core", str(core), "--window-us", str(window_us)])

    def mwaitx_sweep(self, core: int, min_us: int = 20, max_us: int = 200,
                     step_us: int = 10, iterations: int = 8) -> Dict[str, Any]:
        return self._run([
            "mwaitx-sweep", "--core", str(core),
            "--min-us", str(min_us), "--max-us", str(max_us),
            "--step-us", str(step_us), "--iterations", str(iterations),
        ], timeout_sec=60)

    def poll_smca(self, clear: bool = False) -> Dict[str, Any]:
        args = ["smca"]
        if clear:
            args.append("--clear")
        return self._run(args)

    def bench(self, core: Optional[int] = None, all_cores: bool = False,
              duration_sec: float = 2.0, threads_per_core: int = 1,
              watchdog: Optional[HardwareWatchdog] = None) -> Dict[str, Any]:
        args = ["bench", "--duration-sec", f"{duration_sec:.2f}", "--threads-per-core", str(threads_per_core)]
        if all_cores:
            args.append("--all-cores")
        else:
            args += ["--core", str(core or 0)]
        return self._run(args, timeout_sec=max(45, int(duration_sec) + 45), watchdog=watchdog)

    def pulse(self, core: int = 0, duration_sec: float = 4.0, mode: str = "mixed",
              watchdog: Optional[HardwareWatchdog] = None) -> Dict[str, Any]:
        return self._run([
            "pulse", "--core", str(core),
            "--duration-sec", f"{duration_sec:.2f}",
            "--mode", mode,
        ], timeout_sec=max(45, int(duration_sec) + 45), watchdog=watchdog)

    def c0_warm_handoff(self, os_cpus: Sequence[int], max_sec: int = 0) -> C0WarmHandoffScope:
        return C0WarmHandoffScope(self.hwctl_bin, os_cpus=os_cpus, max_sec=max_sec, enabled=True, owner=self)

    def run_workload(
        self,
        workload: str,
        os_cpus: List[int],
        core_index: int,
        duration_sec: float,
        max_temp_c: float = 92.0,
        watchdog: Optional[HardwareWatchdog] = None,
        c0_scope: Optional[C0WarmHandoffScope] = None,
    ) -> Dict[str, Any]:
        """Run named stress workload (y-cruncher KZN/KGR/VT3, mprime SSE/AVX2/Blend, or native C pulse/bench)."""
        smca_pre = self.poll_smca()
        pre_events = int(smca_pre.get("eventCount", 0))
        eff_c0 = c0_scope if c0_scope is not None else getattr(self, "_active_c0_scope", None)

        if workload in ("mwaitx_pulse", "cstate_pulse"):
            res = self.pulse(core=core_index, duration_sec=duration_sec, mode="mixed", watchdog=watchdog)
            return self._finalize_workload(workload, res, pre_events)

        if workload == "cliff_drop":
            res = self.pulse(core=-1, duration_sec=duration_sec, mode="cliff", watchdog=watchdog)
            return self._finalize_workload(workload, res, pre_events)

        if getattr(self, "allow_external_stressers", True):
            yc_bin = self.stress_bins.get("ycruncher")
            yc_kmr = self.stress_bins.get("ycruncher_komari")
            yc_kzn = self.stress_bins.get("ycruncher_kizuna")
            yc_kgr = self.stress_bins.get("ycruncher_kagari")
            mp_bin = self.stress_bins.get("mprime")
            cpu_flags = getattr(self, "cpu_flags", None)

            if "ycruncher" in workload and (yc_bin or yc_kmr or yc_kzn or yc_kgr):
                chosen_yc: Optional[str] = None
                if cpu_flags is None:
                    chosen_yc = (
                        (yc_kzn or yc_kmr or yc_bin or yc_kgr)
                        if "kizuna" in workload
                        else (yc_kgr or yc_bin or yc_kzn or yc_kmr)
                    )
                elif "avx512f" in cpu_flags:
                    chosen_yc = (
                        (yc_kzn or yc_kmr or yc_bin or yc_kgr)
                        if "kizuna" in workload
                        else (yc_kgr or yc_bin or yc_kzn or yc_kmr)
                    )
                elif "avx2" in cpu_flags:
                    chosen_yc = yc_kgr
                if chosen_yc:
                    return self._run_linux_ycruncher(
                        chosen_yc, workload, os_cpus, duration_sec, max_temp_c, pre_events, watchdog, c0_scope=eff_c0,
                    )

            if "mprime" in workload and mp_bin:
                return self._run_linux_mprime(
                    mp_bin, workload, os_cpus, duration_sec, max_temp_c, pre_events, watchdog, c0_scope=eff_c0,
                )

        # Native C fallback (deterministic FMA/ALU + Ring-0 stretch + SMCA) when external binaries aren't bundled.
        # Pause hold-c0 while bench runs so the native worker gets 100% uncontested execution.
        all_c = (core_index < 0)
        paused_here = bool(eff_c0 is not None and not eff_c0.paused)
        if paused_here and eff_c0 is not None:
            eff_c0.pause(settle_ms=0)
        try:
            res = self.bench(core=max(0, core_index), all_cores=all_c, duration_sec=max(0.5, duration_sec), watchdog=watchdog)
        finally:
            if paused_here and eff_c0 is not None:
                eff_c0.resume(settle_ms=10)
        res["engine"] = "uv-hwctl-native-fallback"
        return self._finalize_workload(workload, res, pre_events)

    def _finalize_workload(self, workload: str, res: Dict[str, Any], pre_events: int) -> Dict[str, Any]:
        smca_post = self.poll_smca()
        post_events = int(smca_post.get("eventCount", 0))
        new_smca = max(0, post_events - pre_events)
        passed = bool(res.get("passed", res.get("ok", False))) and (new_smca == 0)
        reason = "OK" if passed else ("SMCA_ERROR" if new_smca > 0 else str(res.get("error") or "CALC_ERROR"))
        return {
            "passed": passed,
            "workload": workload,
            "engine": res.get("engine", "uv-hwctl"),
            "reason": reason,
            "smcaNewErrors": new_smca,
            "peakTempC": float(res.get("peakTempC") or 0.0),
            "effectiveMhz": float(res.get("effectiveMhz") or 0.0),
            "stretchRatio": float(res.get("stretchRatio") or 1.0),
            "scoreOpsPerSec": float(res.get("scoreOpsPerSec") or 0.0),
        }

    def _run_linux_ycruncher(
        self, binary: str, workload: str, os_cpus: List[int], duration_sec: float,
        max_temp_c: float, pre_events: int, watchdog: Optional[HardwareWatchdog],
        c0_scope: Optional[C0WarmHandoffScope] = None,
    ) -> Dict[str, Any]:
        work_dir = tempfile.mkdtemp(prefix="uv-yc-")
        try:
            cfg_path = os.path.join(work_dir, "stress_run.cfg")
            with open(cfg_path, "w", encoding="ascii") as f:
                f.write(build_ycruncher_stress_cfg(workload, os_cpus, duration_sec))
            cmd = [binary, "pause:-2", "skip-warnings", "config", cfg_path]
            natural_sec = float(max(5, int(round(duration_sec))))
            return self._run_external_pinned(
                cmd, workload, "y-cruncher", os_cpus, duration_sec + 25.0,
                max_temp_c, pre_events, watchdog, cwd=os.path.dirname(binary) or None,
                c0_scope=c0_scope, natural_exit_sec=natural_sec,
            )
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)

    def _run_linux_mprime(
        self, binary: str, workload: str, os_cpus: List[int], duration_sec: float,
        max_temp_c: float, pre_events: int, watchdog: Optional[HardwareWatchdog],
        c0_scope: Optional[C0WarmHandoffScope] = None,
    ) -> Dict[str, Any]:
        work_dir = tempfile.mkdtemp(prefix="uv-mprime-")
        effective_cpus = list(os_cpus) if os_cpus else get_all_online_cpus()
        try:
            if "sse" in workload:
                min_fft, max_fft, avx, avx2, avx512, mem_mb = 4096, 8192, 0, 0, 0, 512
            elif "avx2" in workload:
                min_fft, max_fft, avx, avx2, avx512, mem_mb = 36, 128, 1, 1, 0, 256
            else:
                min_fft, max_fft, avx, avx2, avx512, mem_mb = 8, 4096, 1, 1, 0, 512

            with open(os.path.join(work_dir, "local.txt"), "w", encoding="utf-8") as f:
                f.write(
                    f"CpuSupportsAVX={avx}\n"
                    f"CpuSupportsAVX2={avx2}\n"
                    f"CpuSupportsAVX512F={avx512}\n"
                )
            with open(os.path.join(work_dir, "prime.txt"), "w", encoding="utf-8") as f:
                f.write(
                    f"V24OptionsConverted=1\nStressTester=1\nUsePrimenet=0\n"
                    f"MinTortureFFT={min_fft}\nMaxTortureFFT={max_fft}\n"
                    f"TortureMem={mem_mb}\nTortureWeak=0\n"
                    f"TortureThreads={max(1, len(effective_cpus))}\nTortureTime=1\n"
                )
            cmd = [binary, "-t", "-W" + work_dir]
            res = self._run_external_pinned(
                cmd, workload, "mprime", os_cpus, duration_sec, max_temp_c,
                pre_events, watchdog, stop_at_duration=True, cwd=work_dir,
                c0_scope=c0_scope,
            )
            res_txt = os.path.join(work_dir, "results.txt")
            if os.path.exists(res_txt):
                with open(res_txt, "r", encoding="utf-8", errors="replace") as f:
                    txt = f.read()
                if re.search(r"FATAL ERROR|ROUNDING|HARDWARE FAILURE|ILLEGAL SUMOUT", txt, re.I):
                    res["passed"] = False
                    res["reason"] = "CALC_ERROR"
            return res
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)

    def _run_external_pinned(
        self, cmd: List[str], workload: str, engine: str, os_cpus: List[int],
        limit_sec: float, max_temp_c: float, pre_events: int,
        watchdog: Optional[HardwareWatchdog], stop_at_duration: bool = False,
        cwd: Optional[str] = None,
        c0_scope: Optional[C0WarmHandoffScope] = None,
        natural_exit_sec: Optional[float] = None,
    ) -> Dict[str, Any]:
        # CRITICAL: Orchestrator is pinned to housekeeping CPU 0; all-core workloads (os_cpus == [])
        # MUST explicitly restore child affinity to ALL online CPUs so stressers aren't trapped on CPU 0!
        target_affinity = set(os_cpus) if os_cpus else set(get_all_online_cpus())

        def _preexec() -> None:
            if target_affinity:
                try:
                    os.sched_setaffinity(0, target_affinity)
                except OSError:
                    pass

        # Hold C0 warm across stresser process spawn, then pause once running so y-cruncher/mprime
        # gets 100% uncontested execution, and re-arm right before process exit/termination!
        if c0_scope is not None and c0_scope.paused:
            c0_scope.resume(settle_ms=0)

        out_f = tempfile.TemporaryFile(mode="w+t", encoding="utf-8", errors="replace")
        proc = subprocess.Popen(
            cmd, stdout=out_f, stderr=subprocess.STDOUT,
            preexec_fn=_preexec, cwd=cwd,
        )
        t0 = time.monotonic()
        peak_temp = 0.0
        thermal_abort = False
        terminated_by_us = False
        over_polls = 0
        abort_temp_c = float(max_temp_c) + float(getattr(self, "thermal_abort_margin_c", EMERGENCY_THERMAL_ABORT_MARGIN_C))
        req_polls = max(2, int(getattr(self, "thermal_abort_polls", THERMAL_ABORT_CONSECUTIVE_POLLS)))
        rearm_before_exit_sec: Optional[float] = (
            max(0.25, float(natural_exit_sec) - 1.5)
            if (c0_scope is not None and not stop_at_duration and natural_exit_sec is not None)
            else None
        )
        out = ""
        try:
            # Brief warm-handoff overlap (up to 200ms) while stresser finishes exec and loads the core,
            # then pause hold-c0 so it never steals CPU slices or masks weak cores!
            if c0_scope is not None:
                overlap_sec = min(0.2, max(0.05, float(limit_sec) * 0.25))
                overlap_end = t0 + overlap_sec
                while time.monotonic() < overlap_end and proc.poll() is None:
                    time.sleep(min(0.025, max(0.005, overlap_end - time.monotonic())))
                if proc.poll() is None:
                    c0_scope.pause(settle_ms=0)

            while proc.poll() is None:
                if watchdog:
                    watchdog.ping()
                tel = self.telemetry()
                t = float(tel.get("tctlC") or 0.0)
                if 0.0 < t <= MAX_PLAUSIBLE_TEMP_C:
                    if t > peak_temp:
                        peak_temp = t
                    if t >= abort_temp_c:
                        over_polls += 1
                        if over_polls >= req_polls:
                            thermal_abort = True
                            if c0_scope is not None and c0_scope.paused:
                                c0_scope.resume(settle_ms=20)
                            proc.terminate()
                            break
                    else:
                        over_polls = 0
                elapsed_now = time.monotonic() - t0
                if (
                    rearm_before_exit_sec is not None
                    and c0_scope is not None
                    and c0_scope.paused
                    and elapsed_now >= rearm_before_exit_sec
                ):
                    c0_scope.resume(settle_ms=0)
                if elapsed_now >= limit_sec:
                    terminated_by_us = True
                    if c0_scope is not None and c0_scope.paused:
                        c0_scope.resume(settle_ms=20)
                    proc.terminate()
                    break
                sleep_cap = max(0.02, float(limit_sec) - elapsed_now)
                if (
                    rearm_before_exit_sec is not None
                    and c0_scope is not None
                    and c0_scope.paused
                    and rearm_before_exit_sec > elapsed_now
                ):
                    sleep_cap = min(sleep_cap, max(0.02, rearm_before_exit_sec - elapsed_now))
                time.sleep(min(0.5, sleep_cap))

            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2)
            out_f.seek(0)
            out = out_f.read()
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=2)
            except Exception:
                pass
            out = ""
        finally:
            try:
                out_f.close()
            except OSError:
                pass
            if c0_scope is not None and c0_scope.paused:
                c0_scope.resume(settle_ms=15)

        smca_post = self.poll_smca()
        new_smca = max(0, int(smca_post.get("eventCount", 0)) - pre_events)
        # Never match benign strings like "Total Errors: 0" or "StopOnError: true"
        calc_err = bool(YCRUNCHER_ERROR_RE.search(out or ""))
        rc = proc.returncode
        # Continuous stressers (stop_at_duration=True, e.g. mprime -t) must NEVER exit on their
        # own before limit_sec (even with rc==0); self-terminating stressers (y-cruncher) must
        # exit cleanly with rc==0 and must NOT have been killed by a hang timeout!
        unexpected_exit = (
            (stop_at_duration and (not terminated_by_us) and (not thermal_abort))
            or ((not stop_at_duration) and (terminated_by_us or rc != 0))
        )
        if thermal_abort:
            passed, reason = False, "THERMAL_LIMIT"
        elif new_smca > 0:
            passed, reason = False, "SMCA_ERROR"
        elif (not stop_at_duration) and terminated_by_us:
            passed, reason = False, "TIMEOUT"
        elif calc_err or unexpected_exit:
            passed, reason = False, "CALC_ERROR"
        else:
            passed, reason = True, "OK"

        return {
            "passed": passed,
            "workload": workload,
            "engine": engine,
            "reason": reason,
            "smcaNewErrors": new_smca,
            "peakTempC": round(peak_temp, 2),
            "effectiveMhz": 0.0,
            "stretchRatio": 1.0,
            "scoreOpsPerSec": 0.0,
        }


class SimHardwareBackend:
    """Fast deterministic AM5 Zen 5 / Zen 4 hardware simulator for unit & integration testing."""

    def __init__(
        self,
        true_limits: Sequence[int] = (-30, -26, -34, -22, -32, -28, -24, -20),
        stretch_knees: Optional[Sequence[int]] = None,
        combined_penalty: Optional[Sequence[int]] = None,
        arch_gen: str = "Zen5",
        is_x3d: bool = True,
        dual_ccd: bool = False,
        hard_crash_core: int = 3,
        hard_crash_at_or_below: int = -24,
        smca_error_core: int = -1,
        smca_error_at_or_below: int = -26,
        fail_baseline_ram: bool = False,
        thermal_trip: bool = False,
        cs_med_limit: int = -12,
        cs_high_limit: int = -9,
        cs_max_limit: int = -6,
        fmax_mhz: Optional[int] = None,
        cpu_name: Optional[str] = None,
    ) -> None:
        self.true_limits = list(true_limits)
        n = len(self.true_limits)
        self.stretch_knees = list(stretch_knees) if stretch_knees else [min(0, x + 2) for x in self.true_limits]
        self.combined_penalty = list(combined_penalty) if combined_penalty else [1 if i % 2 == 0 else 0 for i in range(n)]
        self.arch_gen = arch_gen
        self.is_x3d = is_x3d
        self.ccds = 2 if (dual_ccd or n > 8) else 1
        self.hard_crash_core = hard_crash_core
        self.hard_crash_at_or_below = hard_crash_at_or_below
        self.smca_error_core = smca_error_core
        self.smca_error_at_or_below = smca_error_at_or_below
        self.fail_baseline_ram = fail_baseline_ram
        self.thermal_trip = thermal_trip
        self.cs_med_limit = cs_med_limit
        self.cs_high_limit = cs_high_limit
        self.cs_max_limit = cs_max_limit
        self.fmax_mhz = fmax_mhz
        self.cpu_name = cpu_name
        self.current_co: Dict[int, int] = {i: 0 for i in range(n)}
        self.current_cs: Dict[str, Tuple[int, int, int]] = {t: (0, 0, 0) for t in ("Min", "Low", "Med", "High", "Max")}
        self.hard_crash_triggered = False
        self.stress_bins = {"ycruncher": None, "mprime": None}
        self.c0_handoff_events: List[Tuple[str, Any]] = []

    def c0_warm_handoff(self, os_cpus: Sequence[int], max_sec: int = 0) -> C0WarmHandoffScope:
        return C0WarmHandoffScope(
            None, os_cpus=os_cpus, max_sec=max_sec, enabled=False,
            event_log=self.c0_handoff_events, owner=self,
        )

    def info(self) -> Dict[str, Any]:
        n = len(self.true_limits)
        per_ccd = (n + 1) // 2 if self.ccds > 1 else n
        cores = []
        for i in range(n):
            ccd = 1 if (self.ccds > 1 and i >= per_ccd) else 0
            slot = i if ccd == 0 else (i - per_ccd)
            cores.append({
                "logicalCore": i,
                "physicalSlot": slot,
                "ccd": ccd,
                "ccx": ccd,
                "osThreads": [i * 2, i * 2 + 1],
                "apicIds": [ccd * 16 + slot * 2, ccd * 16 + slot * 2 + 1],
                "cppcPerfRank": 216 - slot * 4 if ccd == 1 else 196 - slot * 4,
                "coOffset": self.current_co[i],
            })
        cpu_name = self.cpu_name or f"AMD Ryzen 9 {'9950X3D' if self.arch_gen == 'Zen5' else '7950X3D'} {n}-Core Processor [SIM]"
        fmax = int(self.fmax_mhz) if self.fmax_mhz is not None else (5950 if self.arch_gen == "Zen5" else 5750)
        return {
            "ok": True,
            "simMode": True,
            "cpu": {
                "name": cpu_name,
                "codeName": "GraniteRidge" if self.arch_gen == "Zen5" else "Raphael",
                "cpuid": "0x00B40F40" if self.arch_gen == "Zen5" else "0x00A60F12",
                "family": "FAMILY_1AH" if self.arch_gen == "Zen5" else "FAMILY_19H",
                "model": "0x44" if self.arch_gen == "Zen5" else "0x61",
                "stepping": 2,
                "smuVersion": "98.80.0" if self.arch_gen == "Zen5" else "76.80.0",
                "archGeneration": self.arch_gen,
                "isX3d": self.is_x3d,
                "isApuSmu": False,
                "recommendedMaxTempC": 89.0 if (self.is_x3d and self.arch_gen != "Zen5") else 95.0,
                "mwaitxSupported": True,
                "mbVendor": "ASUSTeK COMPUTER INC.",
                "mbName": "ROG CROSSHAIR X870E HERO",
                "biosVersion": "1401",
            },
            "topology": {"physicalCores": n, "logicalThreads": n * 2, "threadsPerCore": 2, "ccds": self.ccds},
            "platform": {
                "scalingDriver": "amd-pstate-epp",
                "governor": "performance",
                "epp": "performance",
                "amdPstateMaxMhz": float(fmax),
                "isolatedCpus": "",
                "nohzFullCpus": f"1-{n * 2 - 1}",
                "amd3dVcacheMode": "frequency",
            },
            "pbo": {"coMin": -50, "coMax": 50, "hasNonZeroCo": any(v != 0 for v in self.current_co.values()), "fmaxMhz": fmax, "pboScalar": 1.0, "isExpoActive": True},
            "curveShaper": {"supported": self.arch_gen == "Zen5", "hasNonZero": False, "tiers": []},
            "thermal": {"tctlC": 52.0, "ccd0C": 50.5, "ccd1C": 49.0 if self.ccds > 1 else None, "prochot": False},
            "cores": cores,
        }

    def platform_tune(self, vcache_mode: Optional[str] = "frequency") -> Dict[str, Any]:
        return {"ok": True, "vcacheAfter": vcache_mode or "frequency"}

    def get_co(self) -> Dict[str, Any]:
        return {"ok": True, "cores": [{"logicalCore": k, "coOffset": v} for k, v in self.current_co.items()]}

    def set_co_single(self, core: int, offset: int) -> Dict[str, Any]:
        self.current_co[core] = int(offset)
        return {"ok": True, "core": core, "offset": offset, "readback": offset}

    def set_co_map(self, co_map: Dict[int, int]) -> Dict[str, Any]:
        for k, v in co_map.items():
            self.current_co[int(k)] = int(v)
        return {"ok": True}

    def isolate_co(self, core: int, offset: int) -> Dict[str, Any]:
        for k in self.current_co:
            self.current_co[k] = int(offset) if k == core else 0
        return {"ok": True, "isolatedCore": core, "offset": offset, "readback": offset}

    def reset_co(self) -> Dict[str, Any]:
        for k in self.current_co:
            self.current_co[k] = 0
        return {"ok": True, "resetAllCo": 0}

    def get_cs(self) -> Dict[str, Any]:
        return {"ok": True, "supported": self.arch_gen == "Zen5", "tiers": []}

    def set_cs(self, spec: str) -> Dict[str, Any]:
        if self.arch_gen != "Zen5":
            return {"ok": False, "supported": False}
        for seg in spec.split(";"):
            m = re.match(r"^(min|low|med|high|max):(-?\d+),(-?\d+),(-?\d+)$", seg.strip(), re.I)
            if m:
                self.current_cs[m.group(1).capitalize()] = (int(m.group(2)), int(m.group(3)), int(m.group(4)))
        return {"ok": True, "supported": True}

    def reset_cs(self) -> Dict[str, Any]:
        for k in self.current_cs:
            self.current_cs[k] = (0, 0, 0)
        return {"ok": True}

    def telemetry(self) -> Dict[str, Any]:
        avg_co = sum(self.current_co.values()) / max(1, len(self.current_co))
        t = 101.0 if self.thermal_trip else max(38.0, 66.0 + avg_co * 0.25)
        return {"ok": True, "tctlC": round(t, 2), "ccd0C": round(t - 1.5, 2), "ccd1C": round(t - 2.5, 2) if self.ccds > 1 else None, "prochot": False, "smcaEvents": 0}

    def stretch(self, core: int, window_us: int = 250) -> Dict[str, Any]:
        co = self.current_co.get(core, 0)
        knee = self.stretch_knees[core]
        if co < knee:
            loss_ppm = (knee - co) * 4500
            sp = max(850000, 1000000 - loss_ppm)
        else:
            sp = 999850
        rep = float(self.fmax_mhz) if self.fmax_mhz is not None else (5950.0 if self.arch_gen == "Zen5" else 5750.0)
        ipc_milli = round(2000.0 * (sp / 1000000.0), 2)
        return {
            "ok": True, "core": core, "reportedMhz": rep,
            "effectiveMhz": round(rep * sp / 1000000.0, 1),
            "stretchRatio": round(sp / 1000000.0, 6), "stretchPpm": sp,
            "stretchLossPct": round((1.0 - sp / 1000000.0) * 100.0, 4),
            "ipcMilli": ipc_milli,
        }

    def poll_smca(self, clear: bool = False) -> Dict[str, Any]:
        return {"ok": True, "banksScanned": len(self.true_limits) * 24, "eventCount": 0, "uncorrectedCount": 0, "correctedCount": 0, "events": []}

    def bench(self, core: Optional[int] = None, all_cores: bool = False,
              duration_sec: float = 0.5, threads_per_core: int = 1,
              watchdog: Optional[HardwareWatchdog] = None) -> Dict[str, Any]:
        n = len(self.true_limits)
        if all_cores:
            avg_co = sum(self.current_co.values()) / n
            gain = 1.0 + max(-0.08, min(0.12, -avg_co * 0.0022))
            ops = 100000.0 * n * gain
            t = 101.0 if self.thermal_trip else max(52.0, 79.0 + avg_co * 0.25)
            eff = 5350.0 + (-avg_co * 7.5)
            return {"ok": True, "passed": True, "totalScoreOpsPerSec": round(ops, 1), "scoreOpsPerSec": round(ops / n, 1), "effectiveMhz": round(eff, 1), "stretchRatio": 0.9998, "stretchPpm": 999800, "peakTempC": round(t, 1), "checksumOk": True, "smcaNewErrors": 0}
        c = int(core or 0)
        st = self.stretch(c)
        co = self.current_co.get(c, 0)
        knee = self.stretch_knees[c]
        if co >= knee:
            ops = 120000.0 * (1.0 + (-co) * 0.0012)
        else:
            ops = 120000.0 * (1.0 + (-knee) * 0.0012) * (1.0 - (knee - co) * 0.012)
        return {"ok": True, "passed": True, "totalScoreOpsPerSec": round(ops, 1), "scoreOpsPerSec": round(ops, 1), "effectiveMhz": st["effectiveMhz"], "stretchRatio": st["stretchRatio"], "stretchPpm": st["stretchPpm"], "peakTempC": 62.0, "checksumOk": True, "smcaNewErrors": 0}

    def run_workload(
        self, workload: str, os_cpus: List[int], core_index: int,
        duration_sec: float, max_temp_c: float = 92.0, watchdog: Optional[HardwareWatchdog] = None,
        c0_scope: Optional[C0WarmHandoffScope] = None,
    ) -> Dict[str, Any]:
        eff_c0 = c0_scope if c0_scope is not None else getattr(self, "_active_c0_scope", None)
        pause_for_stresser = bool(
            eff_c0 is not None
            and not eff_c0.paused
            and workload not in ("mwaitx_pulse", "cstate_pulse", "cliff_drop")
        )
        if pause_for_stresser and eff_c0 is not None:
            eff_c0.pause(settle_ms=0)
        try:
            if self.thermal_trip:
                return {"passed": False, "workload": workload, "engine": "sim", "reason": "THERMAL_LIMIT", "smcaNewErrors": 0, "peakTempC": max_temp_c + 5.0}
            if workload.startswith("baseline_") and self.fail_baseline_ram:
                return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 1, "peakTempC": 68.0}

            # Curve Shaper check
            med_cs = self.current_cs["Med"][2]
            hi_cs = self.current_cs["High"][2]
            mx_cs = self.current_cs["Max"][2]
            if med_cs < self.cs_med_limit or hi_cs < self.cs_high_limit or mx_cs < self.cs_max_limit:
                return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 70.0}

            if core_index >= 0:
                co = self.current_co.get(core_index, 0)
                if (core_index == self.hard_crash_core and co <= self.hard_crash_at_or_below and not self.hard_crash_triggered):
                    self.hard_crash_triggered = True
                    raise SystemError(f"SIMULATED_HARD_CRASH_REBOOT core={core_index} co={co}")
                if core_index == self.smca_error_core and co <= self.smca_error_at_or_below:
                    return {"passed": False, "workload": workload, "engine": "sim", "reason": "SMCA_ERROR", "smcaNewErrors": 1, "peakTempC": 66.0}
                if co < self.true_limits[core_index]:
                    return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "smcaNewErrors": 0, "peakTempC": 68.0}
                return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 64.0}

            # Combined all-core check
            for i, co in self.current_co.items():
                eff_lim = self.true_limits[i] + self.combined_penalty[i]
                if co < eff_lim:
                    return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "failingCoreHint": i, "smcaNewErrors": 0, "peakTempC": 76.0}
            return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 75.0}
        finally:
            if pause_for_stresser and eff_c0 is not None:
                eff_c0.resume(settle_ms=0)

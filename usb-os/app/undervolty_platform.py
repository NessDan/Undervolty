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
import sys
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


def get_quiet_bench_lease_path() -> str:
    """Return RAM-backed lease file path used to silence housekeeping TUI polling during 1T benches."""
    base = "/run/undervolty" if (os.path.isdir("/run") and os.access("/run", os.W_OK)) else os.path.join(tempfile.gettempdir(), "undervolty-ipc")
    return os.path.join(base, "quiet_bench.json")


def acquire_quiet_bench_lease(duration_sec: float, path: Optional[str] = None) -> str:
    """Write an ephemeral RAM lease signaling housekeeping pollers to stay idle during 1T benchmarks."""
    lease_path = path or get_quiet_bench_lease_path()
    try:
        os.makedirs(os.path.dirname(lease_path), exist_ok=True)
        payload = {
            "pid": os.getpid(),
            "expiresMono": time.monotonic() + max(0.5, float(duration_sec)) + 1.5,
            "expiresEpoch": time.time() + max(0.5, float(duration_sec)) + 1.5,
        }
        tmp = f"{lease_path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f)
        os.replace(tmp, lease_path)
    except OSError:
        pass
    return lease_path


def release_quiet_bench_lease(path: Optional[str] = None) -> None:
    """Release an active quiet-bench RAM lease."""
    lease_path = path or get_quiet_bench_lease_path()
    try:
        if os.path.exists(lease_path):
            os.unlink(lease_path)
    except OSError:
        pass


def is_quiet_bench_active(path: Optional[str] = None) -> bool:
    """Return True if a single-core benchmark currently holds an unexpired quiet-bench lease."""
    lease_path = path or get_quiet_bench_lease_path()
    if not os.path.isfile(lease_path):
        return False
    try:
        with open(lease_path, "r", encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            return False
        now_m = time.monotonic()
        exp_m = doc.get("expiresMono")
        exp_e = doc.get("expiresEpoch")
        if exp_m is not None:
            if now_m >= float(exp_m):
                return False
        elif exp_e is not None:
            if time.time() >= float(exp_e):
                return False
        else:
            return False
        pid = int(doc.get("pid") or 0)
        if pid > 0 and os.path.isdir("/proc") and not os.path.exists(f"/proc/{pid}"):
            return False
        return True
    except Exception:
        return False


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


def _bench_ab_status_path(data_root: str) -> str:
    return os.path.join(get_runtime_ipc_dir(data_root), "bench_ab_status.json")


def write_bench_ab_status(data_root: str, payload: Dict[str, Any]) -> None:
    """Publish live standalone A/B Benchmark progress in RAM (zero USB flash wear)."""
    path = _bench_ab_status_path(data_root)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "wb") as f:
            f.write(json.dumps(payload).encode("utf-8"))
        os.replace(tmp, path)
    except OSError:
        pass


def read_bench_ab_status(data_root: str) -> Optional[Dict[str, Any]]:
    """Read live/recent standalone A/B Benchmark status from RAM if not expired."""
    path = _bench_ab_status_path(data_root)
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if not isinstance(obj, dict):
            return None
        expires = float(obj.get("expiresEpoch") or 0.0)
        if expires > 0.0 and time.time() > (expires + 2.0):
            return None
        return obj
    except Exception:
        return None


def clear_bench_ab_status(data_root: str) -> None:
    path = _bench_ab_status_path(data_root)
    if os.path.exists(path):
        try:
            os.unlink(path)
        except OSError:
            pass


def get_orchestrator_lock_path(data_root: str, tmp_dir: str = "/tmp") -> str:
    """Return a RAM-backed PID lockfile path in /tmp keyed by sha1(realpath(data_root))[:12]
    so no active flock/write FD ever sits on /mnt/usb, falling back to state_dir if /tmp is unwritable."""
    abs_root = os.path.abspath(data_root)
    real_root = os.path.realpath(abs_root)
    if tmp_dir and os.path.isdir(tmp_dir) and os.access(tmp_dir, os.W_OK):
        digest = hashlib.sha1(real_root.encode("utf-8")).hexdigest()[:12]
        return os.path.join(tmp_dir, f"undervolty-orch-{digest}.lock")
    return os.path.join(abs_root, "state", "orchestrator.lock")


class OrchestratorLock:
    """Cross-process exclusive flock preventing Web UI, TUI, and init auto-resume
    from ever launching duplicate concurrent orchestrator instances."""

    def __init__(self, data_root: str, tmp_dir: str = "/tmp") -> None:
        self.data_root = os.path.abspath(data_root)
        self.state_dir = os.path.join(self.data_root, "state")
        self.lock_path = get_orchestrator_lock_path(self.data_root, tmp_dir=tmp_dir)
        self._fd: Optional[int] = None

    def acquire(self) -> bool:
        lock_dir = os.path.dirname(self.lock_path)
        if lock_dir:
            os.makedirs(lock_dir, exist_ok=True)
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


def is_orchestrator_running(data_root: str, tmp_dir: str = "/tmp") -> bool:
    """Return True if any process currently holds the exclusive orchestrator flock."""
    lock_path = get_orchestrator_lock_path(data_root, tmp_dir=tmp_dir)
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


def _path_under_mounts(link_target: str, mounts: Sequence[str]) -> bool:
    if not link_target:
        return False
    clean = link_target[:-10] if link_target.endswith(" (deleted)") else link_target
    for mnt in mounts:
        norm = mnt.rstrip("/") or "/"
        if norm == "/":
            continue
        if clean == norm or clean.startswith(norm + "/"):
            return True
    return False


def _sync_filesystems() -> None:
    sync_fn = getattr(os, "sync", None)
    if callable(sync_fn):
        try:
            sync_fn()
            return
        except OSError:
            pass
    try:
        subprocess.run(["sync"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass


def _redirect_self_stdio_off_mounts(mounts: Sequence[str], proc_root: str = "/proc") -> List[int]:
    """Redirect current process fd 1 / fd 2 to /dev/null if /proc/self/fd/{1,2} points under a target USB mount."""
    redirected: List[int] = []
    if not mounts:
        return redirected
    for fd_num, stream in ((1, sys.stdout), (2, sys.stderr)):
        fd_link = os.path.join(proc_root, "self", "fd", str(fd_num))
        try:
            target = os.readlink(fd_link)
        except OSError:
            continue
        if _path_under_mounts(target, mounts):
            try:
                if stream is not None:
                    stream.flush()
            except Exception:
                pass
            try:
                devnull_fd = os.open(os.devnull, os.O_WRONLY)
                try:
                    os.dup2(devnull_fd, fd_num)
                finally:
                    os.close(devnull_fd)
                redirected.append(fd_num)
            except OSError:
                pass
    return redirected


def _terminate_mount_holders(
    mounts: Sequence[str],
    proc_root: str = "/proc",
    wait_sec: float = 0.4,
) -> List[int]:
    """Send SIGTERM (and wait briefly) to other processes holding open FDs under target USB mounts.
    Never signals os.getpid() or PID 1."""
    if not mounts or not os.path.isdir(proc_root):
        return []
    self_pid = os.getpid()
    pids: set[int] = set()
    for fd_path in glob.glob(os.path.join(proc_root, "[0-9]*", "fd", "*")):
        rel = os.path.relpath(fd_path, proc_root)
        parts = rel.split(os.sep)
        if not parts or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        if pid <= 1 or pid == self_pid or pid in pids:
            continue
        try:
            target = os.readlink(fd_path)
        except OSError:
            continue
        if _path_under_mounts(target, mounts):
            pids.add(pid)

    signaled: List[int] = []
    for pid in sorted(pids):
        try:
            os.kill(pid, signal.SIGTERM)
            signaled.append(pid)
        except OSError:
            continue

    if signaled and wait_sec > 0.0:
        deadline = time.monotonic() + float(wait_sec)
        remaining = set(signaled)
        while remaining and time.monotonic() < deadline:
            still_open: set[int] = set()
            for pid in remaining:
                pdir = os.path.join(proc_root, str(pid), "fd")
                if not os.path.isdir(pdir):
                    continue
                try:
                    for fd_name in os.listdir(pdir):
                        try:
                            t = os.readlink(os.path.join(pdir, fd_name))
                        except OSError:
                            continue
                        if _path_under_mounts(t, mounts):
                            still_open.add(pid)
                            break
                except OSError:
                    continue
            remaining = still_open
            if remaining:
                time.sleep(0.05)
    return signaled


def quiesce_usb_mounts_readonly(
    mounts_text: Optional[str] = None,
    proc_root: str = "/proc",
    term_wait_sec: float = 0.4,
) -> List[str]:
    """Release open USB FDs, flush caches, and unmount or remount writable USB FAT32/exFAT
    partitions read-only so Linux vfat clears FAT_STATE_DIRTY before reboot -f (prevents
    Windows Explorer dirty-drive warnings)."""
    targets: List[str] = []
    if mounts_text is None:
        try:
            with open(os.path.join(proc_root, "mounts"), "r", encoding="utf-8", errors="replace") as f:
                mounts_text = f.read()
        except OSError:
            mounts_text = ""

    for line in (mounts_text or "").splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        dev, mnt, fstype, opts = parts[0], parts[1], parts[2].lower(), parts[3].split(",")
        if "rw" not in opts:
            continue
        is_usb_mnt = (mnt == "/mnt/usb" or mnt.startswith("/mnt/usb/"))
        is_usb_fat = (dev.startswith("/dev/sd") and fstype in ("vfat", "exfat", "msdos", "fat32"))
        if (is_usb_mnt or is_usb_fat) and mnt not in targets:
            targets.append(mnt)

    if targets:
        try:
            if _path_under_mounts(os.getcwd(), targets):
                os.chdir("/")
        except OSError:
            pass
        _redirect_self_stdio_off_mounts(targets, proc_root=proc_root)
        _terminate_mount_holders(targets, proc_root=proc_root, wait_sec=term_wait_sec)

    _sync_filesystems()

    remounted: List[str] = []
    for mnt in targets:
        quiesced = False
        cmds = (
            ["umount", mnt],
            ["busybox", "umount", mnt],
            ["mount", "-o", "remount,ro", mnt],
            ["busybox", "mount", "-o", "remount,ro", mnt],
        )
        for attempt in range(2):
            for cmd in cmds:
                try:
                    rc = subprocess.run(
                        cmd,
                        check=False,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    ).returncode
                except OSError:
                    continue
                if rc == 0:
                    quiesced = True
                    break
            if quiesced:
                break
            if attempt == 0:
                time.sleep(0.15)
                _sync_filesystems()
        if quiesced:
            remounted.append(mnt)

    _sync_filesystems()
    return remounted


def reboot_system(dry_run: bool = False) -> Dict[str, Any]:
    """Flush caches, remount USB FAT32 partitions read-only, and perform a clean normal reboot."""
    if dry_run:
        return {"ok": True, "dryRun": True, "rebootMode": "normal"}
    remounted = quiesce_usb_mounts_readonly()
    for cmd in (["reboot", "-f"], ["busybox", "reboot", "-f"]):
        if shutil.which(cmd[0]):
            subprocess.Popen(cmd)
            return {"ok": True, "rebootMode": "normal", "remountedRo": remounted}
    return {"ok": False, "error": "REBOOT_CMD_NOT_FOUND"}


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

    remounted = quiesce_usb_mounts_readonly()
    for cmd in (["reboot", "-f"], ["busybox", "reboot", "-f"]):
        if shutil.which(cmd[0]):
            subprocess.Popen(cmd)
            return {"ok": True, "uefiFwSetupRequested": supported, "remountedRo": remounted}
    return {"ok": False, "error": "REBOOT_CMD_NOT_FOUND"}


def get_cpu_family(cpuinfo_text: Optional[str] = None) -> int:
    """Return numeric x86 CPU family from /proc/cpuinfo (e.g. 25 = Zen 4, 26 = Zen 5), or 0."""
    text = cpuinfo_text
    if text is None:
        try:
            with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
                text = f.read(65536)
        except OSError:
            return 0
    for line in (text or "").splitlines():
        if line.lower().startswith("cpu family") and ":" in line:
            val = line.split(":", 1)[1].strip()
            if val.isdigit():
                return int(val)
            break
    return 0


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


_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
YCRUNCHER_SUBTESTS: Tuple[str, ...] = (
    "VT3", "N63", "N64", "N32", "BBP", "BKT",
    "SFTv4", "SFT", "SNT", "SVT", "FFTv4", "FFT", "HNT", "VST", "C17",
)
_YCRUNCHER_SUBTEST_CANON: Dict[str, str] = {t.lower(): t for t in YCRUNCHER_SUBTESTS}
_YCRUNCHER_SUBTEST_ALT = "|".join(re.escape(t) for t in YCRUNCHER_SUBTESTS)
YCRUNCHER_ERROR_RE = re.compile(
    rf"Coefficient is too large|Hardware Error|Hardware Failure|Logical Error|Computation failed|"
    rf"AlgorithmFailedException|StressTestFailedException|Checksum Mismatch|"
    rf"CORRUPTION|[1-9]\d*\s+error\(s\)\s+(?:detected|encountered)|"
    rf"Total Errors:\s*[1-9]|Stopping test|FATAL ERROR|ROUNDING|ILLEGAL SUMOUT|"
    rf"Running\s+(?:{_YCRUNCHER_SUBTEST_ALT})\s*:\s*Fail(?:ed)?\b",
    re.I,
)
_YCRUNCHER_FAIL_LINE_RE = re.compile(
    rf"(?:Test\s+Failed|Failed\s+Test|Error\(s\)\s+(?:detected\s+|encountered\s+)?in(?:\s+test)?|Failure\s+in)[:\s-]+\b({_YCRUNCHER_SUBTEST_ALT})\b",
    re.I,
)
_YCRUNCHER_ACTIVE_RE = re.compile(
    rf"^\s*(?:\[?(?:\d{{4}}-\d{{2}}-\d{{2}}\s+)?\d{{2}}:\d{{2}}:\d{{2}}(?:\.\d+)?\]?\s+)?"
    rf"(?:Running|Starting|Executing|Test(?:\s+#?\d+)?)\b[^\"\n]*?[:\-\s]\b({_YCRUNCHER_SUBTEST_ALT})\b",
    re.I,
)
_YCRUNCHER_MENU_ROW_RE = re.compile(
    rf"^\s*\d+\s+({_YCRUNCHER_SUBTEST_ALT})\b",
    re.I,
)
_YCRUNCHER_ROW_RE = re.compile(
    rf"^\s*({_YCRUNCHER_SUBTEST_ALT})\b\s*(?:\||-\s+[A-Za-z]|\(\d|\s+(?:Running|Starting|Failed|Fail|Pass))",
    re.I,
)
_YCRUNCHER_TOKEN_RE = re.compile(rf"\b({_YCRUNCHER_SUBTEST_ALT})\b", re.I)
_YCRUNCHER_ZERO_FAIL_RE = re.compile(r"\b(?:0\s+fail(?:ed|ures?)?|fail(?:ed|ures?)?\s*[:=\s]\s*0)\b", re.I)


def strip_ansi_escapes(text: str) -> str:
    """Strip ANSI CSI color/cursor escape sequences emitted by Linux CLI stressers like y-cruncher."""
    return _ANSI_ESCAPE_RE.sub("", text or "")


def extract_ycruncher_subtest_from_workload(workload: str) -> Optional[str]:
    """Extract canonical y-cruncher sub-test suffix from workload names like 'bisect_ycruncher_komari:BKT'."""
    wl = (workload or "").strip()
    if ":" not in wl:
        return None
    suffix = wl.rsplit(":", 1)[1].strip().lower()
    return _YCRUNCHER_SUBTEST_CANON.get(suffix)


def parse_ycruncher_failing_subtest(stdout_text: str) -> Optional[str]:
    """Parse the active/failing y-cruncher StressTest sub-test (VT3/N63/BBP/BKT/etc.) from stdout."""
    if not stdout_text:
        return None

    clean_text = strip_ansi_escapes(stdout_text)
    active_sub: Optional[str] = None
    last_seen_active: Optional[str] = None
    for raw_line in clean_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        # Ignore quoted StressTest config echo lines (e.g. '"BKT"') and numbered startup menu rows
        if (line.startswith('"') and line.endswith('"')) or _YCRUNCHER_MENU_ROW_RE.match(line):
            continue

        mf = _YCRUNCHER_FAIL_LINE_RE.search(line)
        if mf:
            return _YCRUNCHER_SUBTEST_CANON.get(mf.group(1).lower())

        ma = _YCRUNCHER_ACTIVE_RE.search(line)
        if ma:
            active_sub = _YCRUNCHER_SUBTEST_CANON.get(ma.group(1).lower())
            last_seen_active = active_sub
        else:
            mr = _YCRUNCHER_ROW_RE.search(line)
            if mr:
                active_sub = _YCRUNCHER_SUBTEST_CANON.get(mr.group(1).lower())
                last_seen_active = active_sub

        if YCRUNCHER_ERROR_RE.search(line):
            mt = _YCRUNCHER_TOKEN_RE.search(line)
            if mt:
                return _YCRUNCHER_SUBTEST_CANON.get(mt.group(1).lower())
            if active_sub:
                return active_sub

        # Catch tabular/status fail lines ("BKT | 00:05:15 | FAIL", "BKT Pass: 0 Fail: 1", "Running BKT: Failed")
        # while strictly ignoring zero-fail rows like "VT3 Pass: 1 Fail: 0" or "0 failed"!
        if active_sub:
            scrubbed = _YCRUNCHER_ZERO_FAIL_RE.sub("", line)
            if re.search(r"\bFAIL(?:ED|URE)?\b", scrubbed, re.I):
                return active_sub

    return last_seen_active

MPRIME_ERROR_RE = re.compile(
    r"FATAL ERROR|ROUNDING|HARDWARE\s+(?:FAILURE|ERROR)|ILLEGAL SUMOUT|Possible hardware (?:failure|error)|"
    r"\b[1-9]\d*\s+errors?\b",
    re.I,
)
MPRIME_WORKER_TAG_RE = re.compile(r"\[Worker\s*#(\d+)\b|\bWorker\s*#(\d+)\b", re.I)
MPRIME_AFFINITY_RE = re.compile(
    r"\[Worker\s*#(\d+)[^\]]*\]\s*Setting affinity to run worker on CPU core\s*#(\d+)",
    re.I,
)
MPRIME_CPUSET_RE = re.compile(
    r"\[Worker\s*#(\d+)[^\]]*\]\s*Affinity set to cpuset\s+(0x[0-9a-fA-F]+(?:,(?:0x)?[0-9a-fA-F]+)*)",
    re.I,
)
DMESG_MCE_HDR_RE = re.compile(
    r"mce:\s*\[Hardware Error\]:\s*CPU\s+(\d+)\s*:\s*Machine Check(?: Exception)?:\s*[0-9a-fA-F]+\s+Bank\s+(\d+)\s*:\s*(?:0x)?([0-9a-fA-F]+)",
    re.I,
)
SMCA_CORE_PRIVATE_BANKS = frozenset({"LS", "IF", "L2", "DE", "EX", "FP", "CORE"})


def decode_smca_ipid(ipid_val: int) -> Tuple[int, int, str]:
    """Decode AMD SMCA MCA_IPID[43:32]=HWID and [63:48]=McaType into bank name (Zen 4/5 parity)."""
    hwid = (int(ipid_val) >> 32) & 0xFFF
    mcatype = (int(ipid_val) >> 48) & 0xFFFF
    if hwid == 0x0B0:
        core_map = {
            0x0000: "LS",
            0x0010: "LS",  # Zen 4/5 SMCA_LS_V2
            0x0001: "IF",
            0x0002: "L2",
            0x0003: "DE",
            0x0005: "EX",
            0x0006: "FP",
            0x0007: "L3",
        }
        return hwid, mcatype, core_map.get(mcatype, "CORE")
    if hwid == 0x02E:
        return hwid, mcatype, ("PIE" if mcatype == 0x0001 else "CS")
    uncore_map = {
        0x096: "UMC",
        0x001: "SMU",
        0x005: "PB",
        0x018: "NBIO",
        0x046: "PCIE",
        0x0FF: "PSP",
    }
    return hwid, mcatype, uncore_map.get(hwid, f"HW{hwid:03X}")


def parse_dmesg_mce_events(
    dmesg_text: str,
    cores_topology: Any = None,
) -> List[Dict[str, Any]]:
    """Parse early-boot Linux mcheck_cpu_init fatal MCE logs from dmesg into normalized SMCA events.

    Extracts CPU <N>, Bank <B>, MCi_STATUS, ADDR, SYND, IPID, and APIC <hex> lines emitted by
    Linux arch/x86/kernel/cpu/mce/core.c (__print_mce) before undervolty_smu.ko loads.
    """
    if not dmesg_text:
        return []

    os_cpu_known: set[int] = set()
    apic_to_os_cpu: Dict[int, int] = {}
    items = cores_topology.values() if isinstance(cores_topology, dict) else (cores_topology or ())
    for c in items:
        if not isinstance(c, dict):
            continue
        threads = [int(t) for t in (c.get("osThreads") or [])]
        apics = [int(a) for a in (c.get("apicIds") or [])]
        os_cpu_known.update(threads)
        for idx, apic in enumerate(apics):
            if idx < len(threads):
                apic_to_os_cpu[apic] = threads[idx]
            elif threads:
                apic_to_os_cpu[apic] = threads[0]

    lines = dmesg_text.splitlines()
    events: List[Dict[str, Any]] = []
    i = 0
    while i < len(lines):
        m = DMESG_MCE_HDR_RE.search(lines[i])
        if not m:
            i += 1
            continue
        cpu_id = int(m.group(1))
        bank_num = int(m.group(2))
        try:
            status_val = int(m.group(3), 16)
        except ValueError:
            i += 1
            continue

        addr_val = 0
        synd_val = 0
        ipid_val = 0
        apic_val: Optional[int] = None

        j = i + 1
        last_mce_line = i
        while j < len(lines) and j <= i + 8:
            nxt = lines[j]
            if DMESG_MCE_HDR_RE.search(nxt):
                break
            nxt_low = nxt.lower()
            is_mce_line = ("mce:" in nxt_low) or ("hardware error" in nxt_low)
            is_cont_reg_line = bool(
                re.search(r"\b(?:ADDR|SYND|IPID|MISC|TSC)\s+(?:0x)?[0-9a-fA-F]+\b", nxt, re.I)
            )
            if not (is_mce_line or is_cont_reg_line):
                # Skip unrelated interleaved SMP boot log lines (e.g. smpboot/acpi) instead of truncating IPID/APIC!
                j += 1
                continue
            last_mce_line = j
            ma = re.search(r"\bADDR\s+(?:0x)?([0-9a-fA-F]+)\b", nxt, re.I)
            if ma:
                addr_val = int(ma.group(1), 16)
            ms = re.search(r"\bSYND\s+(?:0x)?([0-9a-fA-F]+)\b", nxt, re.I)
            if ms:
                synd_val = int(ms.group(1), 16)
            mi = re.search(r"\bIPID\s+(?:0x)?([0-9a-fA-F]+)\b", nxt, re.I)
            if mi:
                ipid_val = int(mi.group(1), 16)
            mp = re.search(r"\bAPIC\s+(?:0x)?([0-9a-fA-F]+)\b", nxt, re.I)
            if mp:
                apic_val = int(mp.group(1), 16)
            j += 1
            if "processor " in nxt_low and mp is not None:
                break

        i = max(i + 1, last_mce_line + 1)

        # Require MCi_STATUS VAL bit (bit 63)
        if not (status_val & (1 << 63)):
            continue

        resolved_cpu = cpu_id
        if os_cpu_known and (resolved_cpu not in os_cpu_known) and (apic_val is not None) and (apic_val in apic_to_os_cpu):
            resolved_cpu = apic_to_os_cpu[apic_val]

        if ipid_val:
            hwid, mcatype, bank_name = decode_smca_ipid(ipid_val)
        else:
            hwid, mcatype, bank_name = 0, 0, f"MCA{bank_num}"

        events.append({
            "cpu": resolved_cpu,
            "bank": bank_num,
            "bankName": bank_name,
            "hwid": f"0x{hwid:03X}",
            "mcatype": f"0x{mcatype:04X}",
            "status": f"0x{status_val:016X}",
            "addr": f"0x{addr_val:016X}",
            "ipid": f"0x{ipid_val:016X}",
            "synd": f"0x{synd_val:016X}",
            "uncorrected": bool(status_val & (1 << 61)),
            "deferred": bool(status_val & (1 << 44)),
            "cecc": bool(status_val & (1 << 46)),
            "uecc": bool(status_val & (1 << 45)),
            "source": "dmesg",
        })
    return events


_DEFAULT_HWMON_GLOB = "/sys/class/hwmon/hwmon*"
_HWMON_TELEMETRY_CACHE: Optional[Dict[str, Optional[str]]] = None
_HWMON_TELEMETRY_NEXT_SCAN: float = 0.0


def find_k10temp_hwmon_dir(hwmon_glob: str = _DEFAULT_HWMON_GLOB) -> Optional[str]:
    """Locate AMD k10temp/zenpower hwmon directory."""
    for hdir in sorted(glob.glob(hwmon_glob)):
        name_path = os.path.join(hdir, "name")
        if not os.path.isfile(name_path):
            continue
        try:
            with open(name_path, "r", encoding="utf-8") as f:
                name = f.read(64).strip().lower()
            if name in ("k10temp", "zenpower"):
                return hdir
        except OSError:
            continue
    return None


def find_k10temp_hwmon_path(hwmon_glob: str = _DEFAULT_HWMON_GLOB) -> Optional[str]:
    """Locate AMD k10temp/zenpower temp1_input sysfs path for zero-fork 2 Hz thermal polling."""
    hdir = find_k10temp_hwmon_dir(hwmon_glob)
    if not hdir:
        return None
    temp_path = os.path.join(hdir, "temp1_input")
    return temp_path if os.path.isfile(temp_path) else None


def _discover_hwmon_temp_paths(hwmon_glob: str = _DEFAULT_HWMON_GLOB) -> Optional[Dict[str, Optional[str]]]:
    hdir = find_k10temp_hwmon_dir(hwmon_glob)
    if not hdir:
        return None
    tctl_path: Optional[str] = None
    ccd_entries: List[Tuple[int, str]] = []
    for ipath in sorted(glob.glob(os.path.join(hdir, "temp*_input"))):
        base = os.path.basename(ipath)
        m = re.match(r"^temp(\d+)_input$", base)
        if not m:
            continue
        idx = int(m.group(1))
        lpath = os.path.join(hdir, f"temp{idx}_label")
        lbl = ""
        if os.path.isfile(lpath):
            try:
                with open(lpath, "r", encoding="utf-8") as lf:
                    lbl = lf.read(32).strip().lower()
            except OSError:
                lbl = ""
        if lbl == "tctl" or (not lbl and idx == 1 and tctl_path is None):
            tctl_path = ipath
        elif lbl.startswith("tccd"):
            cm = re.search(r"(\d+)", lbl)
            ccd_ord = int(cm.group(1)) if cm else idx
            ccd_entries.append((ccd_ord, ipath))
    if tctl_path is None:
        cand1 = os.path.join(hdir, "temp1_input")
        if os.path.isfile(cand1):
            tctl_path = cand1
    if tctl_path is None:
        return None
    ccd_entries.sort(key=lambda x: x[0])
    return {
        "tctl": tctl_path,
        "ccd0": ccd_entries[0][1] if len(ccd_entries) >= 1 else None,
        "ccd1": ccd_entries[1][1] if len(ccd_entries) >= 2 else None,
    }


def read_hwmon_telemetry(
    hwmon_glob: str = _DEFAULT_HWMON_GLOB,
    fallback_smca_events: int = 0,
) -> Optional[Dict[str, Any]]:
    """Read Tctl/CCD0/CCD1 directly from k10temp/zenpower sysfs with ZERO subprocess forks."""
    global _HWMON_TELEMETRY_CACHE, _HWMON_TELEMETRY_NEXT_SCAN
    if hwmon_glob == _DEFAULT_HWMON_GLOB:
        paths = _HWMON_TELEMETRY_CACHE
        now_m = time.monotonic()
        if paths is None and now_m >= _HWMON_TELEMETRY_NEXT_SCAN:
            paths = _discover_hwmon_temp_paths(hwmon_glob)
            _HWMON_TELEMETRY_CACHE = paths
            _HWMON_TELEMETRY_NEXT_SCAN = 0.0 if paths else (now_m + 30.0)
    else:
        paths = _discover_hwmon_temp_paths(hwmon_glob)
    if not paths or not paths.get("tctl"):
        return None

    def _read_mc(p: Optional[str]) -> Optional[float]:
        if not p:
            return None
        try:
            with open(p, "r", encoding="utf-8") as f:
                val = int(f.read(32).strip()) / 1000.0
            if 0.0 < val <= MAX_PLAUSIBLE_TEMP_C:
                return round(val, 2)
        except (OSError, ValueError):
            pass
        return None

    tctl_c = _read_mc(paths.get("tctl"))
    if tctl_c is None:
        return None
    return {
        "ok": True,
        "tctlC": tctl_c,
        "ccd0C": _read_mc(paths.get("ccd0")),
        "ccd1C": _read_mc(paths.get("ccd1")),
        "prochot": False,
        "smcaEvents": int(fallback_smca_events),
        "source": "hwmon",
    }


def _parse_hwloc_cpuset_hex(mask_str: str) -> List[int]:
    """Decode hwloc/mprime hex cpuset masks (single-word '0x0000000c' or multi-word '0x1,0x00000001')."""
    parts = [p.strip() for p in (mask_str or "").split(",") if p.strip()]
    cpus: List[int] = []
    for word_idx, part in enumerate(reversed(parts)):
        try:
            val = int(part, 16)
        except ValueError:
            return []
        base = word_idx * 32
        bit = 0
        while val:
            if val & 1:
                cpus.append(base + bit)
            val >>= 1
            bit += 1
    return sorted(cpus)


def _smca_event_sig(ev: Dict[str, Any]) -> Tuple[Any, ...]:
    return (
        ev.get("cpu"),
        ev.get("bank"),
        str(ev.get("status") or "").upper(),
        str(ev.get("addr") or "").upper(),
        str(ev.get("synd") or "").upper(),
    )


def diff_smca_events(
    pre_events: Sequence[Dict[str, Any]],
    post_events: Sequence[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    """Return SMCA events present in post_events that were not already present in pre_events.

    Compares full (cpu, bank, status, addr, synd) signatures so a second error latching
    into an already-valid bank (flipping OVER or status/synd) is NEVER missed.
    """
    pre_counts: Dict[Tuple[Any, ...], int] = {}
    for ev in pre_events or ():
        if isinstance(ev, dict):
            sig = _smca_event_sig(ev)
            pre_counts[sig] = pre_counts.get(sig, 0) + 1
    new_events: List[Dict[str, Any]] = []
    for ev in post_events or ():
        if not isinstance(ev, dict):
            continue
        sig = _smca_event_sig(ev)
        cnt = pre_counts.get(sig, 0)
        if cnt > 0:
            pre_counts[sig] = cnt - 1
        else:
            new_events.append(ev)
    return new_events


def attribute_smca_events(
    events: Sequence[Dict[str, Any]],
    cores_topology: Any,
) -> Dict[str, Any]:
    """Map Ring-0 AMD SMCA bank events to exact culprit logicalCore (core-private banks)
    and/or CCD (L3 bank), while never falsely blaming Core 0 for uncore banks (UMC/CS/PIE/SMU)."""
    os_cpu_to_core: Dict[int, int] = {}
    core_to_ccd: Dict[int, int] = {}

    if isinstance(cores_topology, dict):
        items = cores_topology.values()
    elif isinstance(cores_topology, (list, tuple)):
        items = cores_topology
    else:
        items = ()

    for c in items:
        if not isinstance(c, dict) or "logicalCore" not in c:
            continue
        lcore = int(c["logicalCore"])
        ccd = int(c.get("ccd", 0))
        core_to_ccd[lcore] = ccd
        for t in c.get("osThreads") or [lcore]:
            os_cpu_to_core[int(t)] = lcore

    # Bucket core-private events by severity: 0 = uncorrected, 1 = deferred, 2 = corrected
    core_severity: Dict[int, int] = {}
    l3_ccds: set[int] = set()
    notes: List[str] = []

    for ev in events or ():
        if not isinstance(ev, dict):
            continue
        cpu_raw = ev.get("cpu")
        if cpu_raw is None:
            continue
        cpu_id = int(cpu_raw)
        bank_name = str(ev.get("bankName") or "").strip().upper()
        hwid = str(ev.get("hwid") or "").strip().upper()
        bank_num = int(ev.get("bank") if ev.get("bank") is not None else 99)

        mapped_core = os_cpu_to_core.get(cpu_id)
        is_core_private = (
            bank_name in SMCA_CORE_PRIVATE_BANKS
            or (hwid == "0X0B0" and bank_name != "L3")
            or (bank_name.startswith("MCA") and bank_num <= 6)
        )
        if is_core_private and mapped_core is not None:
            sev = 0 if ev.get("uncorrected") else (1 if ev.get("deferred") else 2)
            prev = core_severity.get(mapped_core)
            if prev is None or sev < prev:
                core_severity[mapped_core] = sev
            notes.append(f"C{mapped_core}(cpu{cpu_id}:{bank_name or f'B{bank_num}'})")
        elif bank_name == "L3" and mapped_core is not None:
            l3_ccds.add(core_to_ccd.get(mapped_core, 0))
            notes.append(f"CCD{core_to_ccd.get(mapped_core, 0)}(cpu{cpu_id}:L3)")
        else:
            notes.append(f"uncore(cpu{cpu_id}:{bank_name or f'B{bank_num}'})")

    ordered_cores = sorted(core_severity.keys(), key=lambda c: (core_severity[c], c))
    failing_core_hint: Optional[int] = None
    if len(ordered_cores) == 1:
        failing_core_hint = ordered_cores[0]
    elif len(ordered_cores) > 1:
        best_sev = core_severity[ordered_cores[0]]
        top_sev_cores = [c for c in ordered_cores if core_severity[c] == best_sev]
        if len(top_sev_cores) == 1:
            failing_core_hint = top_sev_cores[0]

    core_ccds = {core_to_ccd[c] for c in ordered_cores if c in core_to_ccd}
    all_ccds = core_ccds | l3_ccds
    attributed_ccd = next(iter(all_ccds)) if len(all_ccds) == 1 else None

    return {
        "failingCoreHint": failing_core_hint,
        "attributedCores": ordered_cores,
        "attributedCcd": attributed_ccd,
        "summary": ", ".join(notes[:8]),
    }


def parse_mprime_failing_cores(
    stdout_text: str,
    results_text: str = "",
    physical_cores: int = 0,
    is_all_core: bool = False,
    target_cores: Sequence[int] = (),
    os_cpu_to_core: Optional[Dict[int, int]] = None,
) -> List[int]:
    """Parse mprime stdout / results.txt for [Worker #k] failure attribution.

    - Single-core pinned runs (len(target_cores) == 1) always attribute directly to that core.
    - All-core runs (EnableSetAffinity=1, AffinityVerbosityTorture=2) prefer exact hex OS-CPU
      bitmasks ('Affinity set to cpuset 0x...') mapped through os_cpu_to_core, falling back to
      'Setting affinity to run worker on CPU core #m' (and 1:1 k-1 fallback).
    - Multi-core subset runs (EnableSetAffinity=0) return [] so bisect narrows cleanly
      within the subset instead of guessing a floating OS thread.
    """
    if len(target_cores) == 1:
        return [int(target_cores[0])]
    if not is_all_core:
        return []

    worker_to_core_cpuset: Dict[int, int] = {}
    worker_to_core_legacy: Dict[int, int] = {}
    for line in (stdout_text or "").splitlines():
        mc = MPRIME_CPUSET_RE.search(line)
        if mc and os_cpu_to_core:
            w_id = int(mc.group(1))
            os_cpus = _parse_hwloc_cpuset_hex(mc.group(2))
            mapped = sorted({int(os_cpu_to_core[c]) for c in os_cpus if c in os_cpu_to_core})
            if len(mapped) == 1:
                worker_to_core_cpuset[w_id] = mapped[0]
        ma = MPRIME_AFFINITY_RE.search(line)
        if ma:
            w_id = int(ma.group(1))
            c_id = int(ma.group(2)) - 1
            if c_id >= 0:
                worker_to_core_legacy[w_id] = c_id

    failing_workers: List[int] = []
    for blob in (stdout_text or "", results_text or ""):
        recent_worker: Optional[int] = None
        lines_since_worker = 99
        for line in blob.splitlines():
            mw = MPRIME_WORKER_TAG_RE.search(line)
            line_worker = int(mw.group(1) or mw.group(2)) if mw else None
            if line_worker is not None:
                recent_worker = line_worker
                lines_since_worker = 0
            else:
                lines_since_worker += 1
            if MPRIME_ERROR_RE.search(line):
                w_cand = line_worker if line_worker is not None else (recent_worker if lines_since_worker <= 2 else None)
                if w_cand is not None and w_cand >= 1 and w_cand not in failing_workers:
                    failing_workers.append(w_cand)

    mapped_cores: List[int] = []
    for w_id in failing_workers:
        if w_id in worker_to_core_cpuset:
            core_idx = worker_to_core_cpuset[w_id]
        elif w_id in worker_to_core_legacy:
            core_idx = worker_to_core_legacy[w_id]
        else:
            core_idx = w_id - 1
        if core_idx >= 0 and (physical_cores <= 0 or core_idx < physical_cores):
            if core_idx not in mapped_cores:
                mapped_cores.append(core_idx)

    return mapped_cores


def parse_mprime_failing_core_hint(
    stdout_text: str,
    results_text: str = "",
    physical_cores: int = 0,
    is_all_core: bool = False,
    target_cores: Sequence[int] = (),
    os_cpu_to_core: Optional[Dict[int, int]] = None,
) -> Optional[int]:
    """Return single failing logical core from mprime output/results, or None if ambiguous."""
    mapped = parse_mprime_failing_cores(
        stdout_text,
        results_text=results_text,
        physical_cores=physical_cores,
        is_all_core=is_all_core,
        target_cores=target_cores,
        os_cpu_to_core=os_cpu_to_core,
    )
    return mapped[0] if len(mapped) == 1 else None


def _get_available_mem_mb() -> int:
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        return int(parts[1]) // 1024
    except OSError:
        pass
    return 0


def build_ycruncher_stress_cfg(
    workload: str,
    os_cpus: Sequence[int],
    duration_sec: float,
) -> str:
    """Generate an official y-cruncher StressTest config file (matching scripts/lib/StressRunners.ps1)."""
    effective_cpus = list(os_cpus) if os_cpus else get_all_online_cpus()
    wl = (workload or "").lower()
    avail_mb = _get_available_mem_mb()
    if len(effective_cpus) <= 2:
        default_mem_mb = 256
    elif len(effective_cpus) >= 16 and avail_mb >= 4096:
        default_mem_mb = 1024
    else:
        default_mem_mb = 512

    explicit_subtest = extract_ycruncher_subtest_from_workload(workload)
    if explicit_subtest:
        tests = [explicit_subtest]
        mem_mb = max(512, default_mem_mb) if (explicit_subtest == "VT3" and avail_mb >= 4096) else default_mem_mb
    elif "vt3" in wl:
        tests = ["VT3"]
        mem_mb = max(512, default_mem_mb) if avail_mb >= 4096 else 512
    elif "komari" in wl or "kizuna" in wl:
        # VT3 and BKT first so even short Express / bisect / 30s CCD-subset probes always hit AVX-512 VT3 + BKT!
        tests = ["VT3", "BKT", "N63", "BBP"]
        mem_mb = default_mem_mb
    else:
        tests = ["VT3", "BKT", "BBP"]
        mem_mb = default_mem_mb

    total_sec = max(5, int(round(duration_sec)))
    max_tests = max(1, total_sec // 4)
    tests = tests[:max_tests]
    per_test_sec = max(4, total_sec // max(1, len(tests)))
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
        self.cpu_family: int = get_cpu_family()
        self.arch_gen: Optional[str] = None
        self._cores_topology: Dict[str, Any] = {}
        self._os_cpu_to_core: Dict[int, int] = {}
        self._threads_per_core: int = 2
        self._needs_cppc_boost_unlock: bool = False
        self._hwmon_temp_path: Optional[str] = None
        self._hwmon_checked: bool = False
        self._hwmon_next_check_mono: float = 0.0
        self.stress_bins = find_stress_binaries()
        self.watchdog: Optional[HardwareWatchdog] = None
        self._active_c0_scope: Optional[C0WarmHandoffScope] = None

    def read_boot_dmesg(self) -> str:
        """Read kernel ring buffer once during crash recovery to catch early-boot mcheck_cpu_init MCEs."""
        try:
            proc = subprocess.run(["dmesg"], capture_output=True, text=True, timeout=3, check=False)
            if proc.returncode == 0 and proc.stdout:
                return proc.stdout
        except Exception:
            pass
        return ""

    def _read_fast_tctl_c(self) -> float:
        """Read Tctl directly from /sys/class/hwmon/hwmon*/temp1_input (k10temp/zenpower)
        for zero-fork 2 Hz thermal polling, falling back cleanly to self.telemetry()."""
        hwmon_path = getattr(self, "_hwmon_temp_path", None)
        telemetry_unmocked = (
            "telemetry" not in self.__dict__
            and type(self).telemetry is HardwareBackend.telemetry
        )
        if hwmon_path is None and telemetry_unmocked:
            now_m = time.monotonic()
            next_m = float(getattr(self, "_hwmon_next_check_mono", 0.0) or 0.0)
            if (not getattr(self, "_hwmon_checked", False)) or (next_m > 0.0 and now_m >= next_m):
                self._hwmon_checked = True
                hwmon_path = find_k10temp_hwmon_path()
                self._hwmon_temp_path = hwmon_path
                self._hwmon_next_check_mono = 0.0 if hwmon_path else (now_m + 30.0)
        if hwmon_path:
            try:
                with open(hwmon_path, "r", encoding="utf-8") as f:
                    raw = f.read(32).strip()
                temp_c = int(raw) / 1000.0
                if 0.0 < temp_c <= MAX_PLAUSIBLE_TEMP_C:
                    return temp_c
            except (OSError, ValueError):
                pass
        tel = self.telemetry()
        return float((tel or {}).get("tctlC") or 0.0)

    def set_topology_cache(
        self,
        cores_topology: Any,
        arch_gen: Optional[str] = None,
        threads_per_core: Optional[int] = None,
    ) -> None:
        if arch_gen:
            self.arch_gen = str(arch_gen)
        if threads_per_core is not None and int(threads_per_core) >= 1:
            self._threads_per_core = int(threads_per_core)
        topo_dict: Dict[str, Any] = {}
        cpu_map: Dict[int, int] = {}
        items = cores_topology.values() if isinstance(cores_topology, dict) else (cores_topology or ())
        for c in items:
            if not isinstance(c, dict) or "logicalCore" not in c:
                continue
            lc = int(c["logicalCore"])
            topo_dict[str(lc)] = c
            for t in c.get("osThreads") or [lc]:
                cpu_map[int(t)] = lc
        if topo_dict:
            self._cores_topology = topo_dict
            self._os_cpu_to_core = cpu_map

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
                # 10s slice keeps 6x safety margin below 60s sp5100_tco watchdog while preventing
                # housekeeping CPU 0 (CCD 0) from waking every 0.5s during 2s-8s single-core benches!
                out, err = proc.communicate(timeout=min(10.0, rem))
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
        res = self._run(["info"])
        if res.get("ok"):
            cpu = res.get("cpu") or {}
            topo = res.get("topology") or {}
            pbo = res.get("pbo") or {}
            plat = res.get("platform") or {}
            self.set_topology_cache(
                res.get("cores") or [],
                arch_gen=cpu.get("archGeneration"),
                threads_per_core=topo.get("threadsPerCore"),
            )
            fmax_mhz = float(pbo.get("fmaxMhz") or 0.0)
            pstate_max_mhz = float(plat.get("amdPstateMaxMhz") or 0.0)
            self._needs_cppc_boost_unlock = bool(
                (not res.get("simMode"))
                and fmax_mhz > 0.0
                and pstate_max_mhz > 0.0
                and (fmax_mhz > pstate_max_mhz + 15.0)
            )
        return res

    def boost_unlock(
        self,
        cpu: Optional[int] = None,
        query: bool = False,
        force: bool = False,
    ) -> Dict[str, Any]:
        args = ["boost-unlock"]
        if cpu is not None:
            args += ["--cpu", str(int(cpu))]
        if query:
            args.append("--query")
        if force:
            args.append("--force")
        return self._run(args)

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
        lease = acquire_quiet_bench_lease(0.5)
        try:
            return self._run(["stretch", "--core", str(core), "--window-us", str(window_us)])
        finally:
            release_quiet_bench_lease(lease)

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
              watchdog: Optional[HardwareWatchdog] = None,
              os_cpus: Optional[Sequence[int]] = None) -> Dict[str, Any]:
        args = ["bench", "--duration-sec", f"{duration_sec:.2f}", "--threads-per-core", str(threads_per_core)]
        is_single_core = (not all_cores) and (not os_cpus)
        if os_cpus and (not all_cores) and (core is None or core < 0):
            args += ["--cpus", ",".join(str(int(c)) for c in os_cpus)]
        elif all_cores:
            args.append("--all-cores")
        else:
            args += ["--core", str(core or 0)]
        if is_single_core:
            lease = acquire_quiet_bench_lease(duration_sec)
            try:
                return self._run(args, timeout_sec=max(45, int(duration_sec) + 45), watchdog=watchdog)
            finally:
                release_quiet_bench_lease(lease)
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
        """Run named stress workload (y-cruncher Komari/Kizuna/Kagari/VT3, mprime SSE/AVX2/Blend, or native C pulse/bench)."""
        smca_pre = self.poll_smca()
        pre_events = int(smca_pre.get("eventCount", 0))
        pre_smca_list = list(smca_pre.get("events") or [])
        eff_c0 = c0_scope if c0_scope is not None else getattr(self, "_active_c0_scope", None)

        if workload in ("mwaitx_pulse", "cstate_pulse"):
            res = self.pulse(core=core_index, duration_sec=duration_sec, mode="mixed", watchdog=watchdog)
            return self._finalize_workload(workload, res, pre_events, pre_smca_list, core_index=core_index)

        if workload == "cliff_drop":
            res = self.pulse(core=-1, duration_sec=duration_sec, mode="cliff", watchdog=watchdog)
            return self._finalize_workload(workload, res, pre_events, pre_smca_list, core_index=-1)

        if getattr(self, "allow_external_stressers", True):
            yc_bin = self.stress_bins.get("ycruncher")
            yc_kmr = self.stress_bins.get("ycruncher_komari")
            yc_kzn = self.stress_bins.get("ycruncher_kizuna")
            yc_kgr = self.stress_bins.get("ycruncher_kagari")
            mp_bin = self.stress_bins.get("mprime")
            cpu_flags = getattr(self, "cpu_flags", None)
            arch_gen = str(getattr(self, "arch_gen", "") or "")
            is_zen5 = (
                (arch_gen.lower() == "zen5")
                if arch_gen
                else (int(getattr(self, "cpu_family", 0) or 0) >= 26)
            )
            wl_lower = (workload or "").lower()

            if "ycruncher" in wl_lower and (yc_bin or yc_kmr or yc_kzn or yc_kgr):
                chosen_yc: Optional[str] = None
                has_avx512 = (cpu_flags is None) or ("avx512f" in cpu_flags)
                if has_avx512:
                    if "komari" in wl_lower or (("kizuna" in wl_lower or "vt3" in wl_lower) and is_zen5):
                        chosen_yc = yc_kmr or yc_kzn or yc_bin or yc_kgr
                    elif "kizuna" in wl_lower or "vt3" in wl_lower:
                        chosen_yc = yc_kzn or yc_kmr or yc_bin or yc_kgr
                    else:
                        chosen_yc = yc_kgr or yc_bin or yc_kzn or yc_kmr
                elif cpu_flags is not None and "avx2" in cpu_flags:
                    chosen_yc = yc_kgr
                if chosen_yc:
                    return self._run_linux_ycruncher(
                        chosen_yc, workload, os_cpus, duration_sec, max_temp_c,
                        pre_events, watchdog, c0_scope=eff_c0,
                        pre_smca_events=pre_smca_list, core_index=core_index,
                    )

            if "mprime" in wl_lower and mp_bin:
                return self._run_linux_mprime(
                    mp_bin, workload, os_cpus, duration_sec, max_temp_c,
                    pre_events, watchdog, c0_scope=eff_c0,
                    pre_smca_events=pre_smca_list, core_index=core_index,
                )

        # Native C fallback (deterministic FMA/ALU + Ring-0 stretch + SMCA) when external binaries aren't bundled.
        # Pause hold-c0 while bench runs so the native worker gets 100% uncontested execution.
        use_subset_cpus = (core_index < 0) and bool(os_cpus)
        all_c = (core_index < 0) and (not use_subset_cpus)
        paused_here = bool(eff_c0 is not None and not eff_c0.paused)
        if paused_here and eff_c0 is not None:
            eff_c0.pause(settle_ms=0)
        try:
            if use_subset_cpus:
                res = self.bench(
                    core=-1,
                    all_cores=False,
                    duration_sec=max(0.5, duration_sec),
                    watchdog=watchdog,
                    os_cpus=os_cpus,
                )
            else:
                res = self.bench(
                    core=max(0, core_index),
                    all_cores=all_c,
                    duration_sec=max(0.5, duration_sec),
                    watchdog=watchdog,
                )
        finally:
            if paused_here and eff_c0 is not None:
                eff_c0.resume(settle_ms=10)
        res["engine"] = "uv-hwctl-native-fallback"
        return self._finalize_workload(workload, res, pre_events, pre_smca_list, core_index=core_index)

    def _collect_new_smca(
        self,
        pre_events: int,
        pre_smca_events: Sequence[Dict[str, Any]],
    ) -> Tuple[int, Dict[str, Any]]:
        smca_post = self.poll_smca()
        post_events = int(smca_post.get("eventCount", 0))
        post_list = list(smca_post.get("events") or [])
        new_events = diff_smca_events(pre_smca_events, post_list)
        new_count = max(len(new_events), max(0, post_events - pre_events))
        attr = attribute_smca_events(new_events, getattr(self, "_cores_topology", {}))
        # Clear latched SMCA banks once captured so subsequent tests are never blinded by VAL=1!
        if new_count > 0:
            try:
                self.poll_smca(clear=True)
            except Exception:
                pass
        return new_count, attr

    def _finalize_workload(
        self,
        workload: str,
        res: Dict[str, Any],
        pre_events: int,
        pre_smca_events: Sequence[Dict[str, Any]] = (),
        core_index: int = -1,
    ) -> Dict[str, Any]:
        new_smca, smca_attr = self._collect_new_smca(pre_events, pre_smca_events)
        passed = bool(res.get("passed", res.get("ok", False))) and (new_smca == 0)
        reason = "OK" if passed else ("SMCA_ERROR" if new_smca > 0 else str(res.get("error") or "CALC_ERROR"))
        hint = smca_attr.get("failingCoreHint")
        if hint is None and not passed and res.get("failingCoreHint") is not None:
            hint = int(res["failingCoreHint"])
        if hint is None and not passed and core_index >= 0:
            hint = int(core_index)
        out: Dict[str, Any] = {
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
        if hint is not None:
            out["failingCoreHint"] = int(hint)
        attr_cores = list(smca_attr.get("attributedCores") or [])
        if not attr_cores and not passed and isinstance(res.get("attributedCores"), list):
            attr_cores = [int(x) for x in res["attributedCores"] if x is not None]
        if attr_cores:
            out["attributedCores"] = attr_cores
        if smca_attr.get("attributedCcd") is not None:
            out["attributedCcd"] = int(smca_attr["attributedCcd"])
        if smca_attr.get("summary"):
            out["smcaSummary"] = smca_attr["summary"]
        return out

    def _run_linux_ycruncher(
        self, binary: str, workload: str, os_cpus: List[int], duration_sec: float,
        max_temp_c: float, pre_events: int, watchdog: Optional[HardwareWatchdog],
        c0_scope: Optional[C0WarmHandoffScope] = None,
        pre_smca_events: Sequence[Dict[str, Any]] = (),
        core_index: int = -1,
    ) -> Dict[str, Any]:
        work_dir = tempfile.mkdtemp(prefix="uv-yc-")
        try:
            cfg_path = os.path.join(work_dir, "stress_run.cfg")
            with open(cfg_path, "w", encoding="ascii") as f:
                f.write(build_ycruncher_stress_cfg(workload, os_cpus, duration_sec))
            cmd = [binary, "pause:-2", "skip-warnings", "config", cfg_path]
            natural_sec = float(max(5, int(round(duration_sec))))
            res = self._run_external_pinned(
                cmd, workload, "y-cruncher", os_cpus, duration_sec + 25.0,
                max_temp_c, pre_events, watchdog, cwd=os.path.dirname(binary) or None,
                c0_scope=c0_scope, natural_exit_sec=natural_sec,
                pre_smca_events=pre_smca_events, core_index=core_index,
                return_stdout=True,
            )
            stdout_txt = str(res.pop("_stdout", "") or "")
            if not res["passed"]:
                sub = parse_ycruncher_failing_subtest(stdout_txt)
                if sub:
                    res["failedSubtest"] = sub
            return res
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)

    def _infer_mprime_worker_layout(
        self,
        os_cpus: List[int],
        effective_cpus: List[int],
        core_index: int,
    ) -> Tuple[int, int, List[int]]:
        """Return (num_physical_workers, ht_flag, target_logical_cores) for Linux mprime."""
        cpu_map = getattr(self, "_os_cpu_to_core", {}) or {}
        tpc = max(1, int(getattr(self, "_threads_per_core", 2) or 2))

        if core_index >= 0:
            ht = 1 if len(effective_cpus) >= 2 else 0
            return 1, ht, [int(core_index)]

        if cpu_map:
            distinct_cores = sorted({cpu_map[c] for c in effective_cpus if c in cpu_map})
            if distinct_cores:
                ht = 1 if len(effective_cpus) > len(distinct_cores) else 0
                return len(distinct_cores), ht, distinct_cores

        if os_cpus:
            if tpc >= 2 and len(effective_cpus) >= 2 and (len(effective_cpus) % tpc) == 0:
                return max(1, len(effective_cpus) // tpc), 1, []
            return max(1, len(effective_cpus)), 0, []

        # All-core fallback when topology cache wasn't populated yet
        if tpc >= 2 and len(effective_cpus) >= 2 and (len(effective_cpus) % tpc) == 0:
            return max(1, len(effective_cpus) // tpc), 1, []
        return max(1, len(effective_cpus)), 0, []

    def _run_linux_mprime(
        self, binary: str, workload: str, os_cpus: List[int], duration_sec: float,
        max_temp_c: float, pre_events: int, watchdog: Optional[HardwareWatchdog],
        c0_scope: Optional[C0WarmHandoffScope] = None,
        pre_smca_events: Sequence[Dict[str, Any]] = (),
        core_index: int = -1,
    ) -> Dict[str, Any]:
        work_dir = tempfile.mkdtemp(prefix="uv-mprime-")
        is_all_core = (not os_cpus) and (core_index < 0)
        effective_cpus = list(os_cpus) if os_cpus else get_all_online_cpus()
        num_workers, ht_flag, target_cores = self._infer_mprime_worker_layout(os_cpus, effective_cpus, core_index)
        try:
            wl = (workload or "").lower()
            if "sse" in wl:
                min_fft, max_fft, avx, avx2, fma3, avx512, mem_mb = 4096, 8192, 0, 0, 0, 0, 512
            elif "avx2" in wl:
                min_fft, max_fft, avx, avx2, fma3, avx512, mem_mb = 36, 128, 1, 1, 1, 0, 256
            else:
                min_fft, max_fft, avx, avx2, fma3, avx512, mem_mb = 8, 4096, 1, 1, 1, 0, 512

            # CRITICAL: Linux mprime v30.19 reads TortureCores / FFT / memory / affinity from local.txt,
            # and NumCPUs / AffinityVerbosityTorture=2 (hex OS-CPU cpuset masks!) from prime.txt!
            # For single-core & subset runs, EnableSetAffinity=0 MUST be set so hwloc never overrides
            # sched_setaffinity() back onto Core 0! For all-core runs, EnableSetAffinity=1 pins each
            # worker cleanly so 'Affinity set to cpuset 0x...' maps directly to the exact culprit core.
            enable_set_affinity = 1 if is_all_core else 0
            with open(os.path.join(work_dir, "local.txt"), "w", encoding="utf-8") as f:
                f.write(
                    "V24OptionsConverted=1\n"
                    "StressTester=1\n"
                    "UsePrimenet=0\n"
                    f"MinTortureFFT={min_fft}\n"
                    f"MaxTortureFFT={max_fft}\n"
                    f"TortureMem={mem_mb}\n"
                    "TortureWeak=0\n"
                    f"TortureCores={max(1, num_workers)}\n"
                    f"TortureHyperthreading={ht_flag}\n"
                    "TortureTime=1\n"
                    f"EnableSetAffinity={enable_set_affinity}\n"
                    f"CpuSupportsAVX={avx}\n"
                    f"CpuSupportsAVX2={avx2}\n"
                    f"CpuSupportsFMA3={fma3}\n"
                    f"CpuSupportsAVX512F={avx512}\n"
                )
            with open(os.path.join(work_dir, "prime.txt"), "w", encoding="utf-8") as f:
                f.write(
                    "V24OptionsConverted=1\n"
                    "StressTester=1\n"
                    "UsePrimenet=0\n"
                    f"NumCPUs={max(1, num_workers)}\n"
                    "AffinityVerbosityTorture=2\n"
                )
            res_txt_path = os.path.join(work_dir, "results.txt")
            cmd = [binary, "-t", "-W" + work_dir]
            res = self._run_external_pinned(
                cmd, workload, "mprime", os_cpus, duration_sec, max_temp_c,
                pre_events, watchdog, stop_at_duration=True, cwd=work_dir,
                c0_scope=c0_scope, pre_smca_events=pre_smca_events,
                core_index=core_index, return_stdout=True,
                results_path=res_txt_path,
            )
            stdout_txt = str(res.pop("_stdout", "") or "")
            res_txt = ""
            if os.path.exists(res_txt_path):
                with open(res_txt_path, "r", encoding="utf-8", errors="replace") as f:
                    res_txt = f.read()
                if MPRIME_ERROR_RE.search(res_txt):
                    res["passed"] = False
                    if res.get("reason") == "OK":
                        res["reason"] = "CALC_ERROR"
            if not res["passed"]:
                phys_total = len(getattr(self, "_cores_topology", {}) or {}) or (num_workers if is_all_core else 0)
                worker_cores = parse_mprime_failing_cores(
                    stdout_txt,
                    results_text=res_txt,
                    physical_cores=phys_total,
                    is_all_core=is_all_core,
                    target_cores=target_cores,
                    os_cpu_to_core=getattr(self, "_os_cpu_to_core", None),
                )
                if worker_cores:
                    if res.get("failingCoreHint") is None and len(worker_cores) == 1:
                        res["failingCoreHint"] = worker_cores[0]
                        res["attributionSource"] = "mprime_worker"
                    if not res.get("attributedCores"):
                        res["attributedCores"] = list(worker_cores)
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
        pre_smca_events: Sequence[Dict[str, Any]] = (),
        core_index: int = -1,
        return_stdout: bool = False,
        results_path: Optional[str] = None,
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

        # Re-assert CPPC Max_Perf=0xFF on PBO-boosted systems right before launching external stressers
        # so multi-hour back-to-back Phase 4/5/6 runs never silently drift back to stock CPPC ceiling!
        if getattr(self, "_needs_cppc_boost_unlock", False):
            try:
                if os_cpus and len(os_cpus) <= 2:
                    for c_id in os_cpus:
                        self.boost_unlock(cpu=int(c_id))
                else:
                    self.boost_unlock()
            except Exception:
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
        early_calc_abort = False
        terminated_by_us = False
        over_polls = 0
        last_results_sig: Tuple[int, int] = (-1, -1)
        out_scan_offset = 0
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
                t = self._read_fast_tctl_c()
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
                if results_path and os.path.isfile(results_path):
                    try:
                        rst = os.stat(results_path)
                        sig = (int(rst.st_size), int(rst.st_mtime_ns))
                        if rst.st_size > 0 and sig != last_results_sig:
                            last_results_sig = sig
                            with open(results_path, "r", encoding="utf-8", errors="replace") as rf:
                                rtxt = rf.read()
                            if MPRIME_ERROR_RE.search(rtxt):
                                early_calc_abort = True
                                if c0_scope is not None and c0_scope.paused:
                                    c0_scope.resume(settle_ms=20)
                                proc.terminate()
                                break
                    except OSError:
                        pass
                if engine == "mprime" and not early_calc_abort:
                    try:
                        fd_out = out_f.fileno()
                        cur_sz = os.fstat(fd_out).st_size
                        if cur_sz > out_scan_offset:
                            read_from = max(0, out_scan_offset - 64)
                            chunk_b = os.pread(fd_out, min(65536, cur_sz - read_from), read_from)
                            out_scan_offset = read_from + len(chunk_b)
                            if chunk_b and MPRIME_ERROR_RE.search(chunk_b.decode("utf-8", errors="replace")):
                                early_calc_abort = True
                                if c0_scope is not None and c0_scope.paused:
                                    c0_scope.resume(settle_ms=20)
                                proc.terminate()
                                break
                    except (OSError, AttributeError):
                        pass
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

        new_smca, smca_attr = self._collect_new_smca(pre_events, pre_smca_events)
        # Never match benign strings like "Total Errors: 0" or "StopOnError: true"
        # Strip ANSI color sequences first (Linux y-cruncher v0.8.x colors numbers & Failed/Passed!)
        err_re = MPRIME_ERROR_RE if engine == "mprime" else YCRUNCHER_ERROR_RE
        calc_err = bool(err_re.search(strip_ansi_escapes(out or "")))
        rc = proc.returncode
        # Continuous stressers (stop_at_duration=True, e.g. mprime -t) must NEVER exit on their
        # own before limit_sec (even with rc==0); self-terminating stressers (y-cruncher) must
        # exit cleanly with rc==0 and must NOT have been killed by a hang timeout!
        unexpected_exit = (
            (stop_at_duration and (not terminated_by_us) and (not thermal_abort) and (not early_calc_abort))
            or ((not stop_at_duration) and (terminated_by_us or rc != 0))
        )
        if thermal_abort:
            passed, reason = False, "THERMAL_LIMIT"
        elif new_smca > 0:
            passed, reason = False, "SMCA_ERROR"
        elif early_calc_abort:
            passed, reason = False, "CALC_ERROR"
        elif (not stop_at_duration) and terminated_by_us:
            passed, reason = False, "TIMEOUT"
        elif calc_err or unexpected_exit:
            passed, reason = False, "CALC_ERROR"
        else:
            passed, reason = True, "OK"

        result: Dict[str, Any] = {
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
        hint = smca_attr.get("failingCoreHint")
        if hint is None and not passed and core_index >= 0:
            hint = int(core_index)
        if hint is not None:
            result["failingCoreHint"] = int(hint)
            if smca_attr.get("failingCoreHint") is not None:
                result["attributionSource"] = "smca"
        if smca_attr.get("attributedCores"):
            result["attributedCores"] = list(smca_attr["attributedCores"])
        if smca_attr.get("attributedCcd") is not None:
            result["attributedCcd"] = int(smca_attr["attributedCcd"])
        if smca_attr.get("summary"):
            result["smcaSummary"] = smca_attr["summary"]
        if return_stdout:
            result["_stdout"] = out
        return result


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
        unattributed_combined: bool = False,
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
        self.unattributed_combined = bool(unattributed_combined)
        self.current_co: Dict[int, int] = {i: 0 for i in range(n)}
        self.current_cs: Dict[str, Tuple[int, int, int]] = {t: (0, 0, 0) for t in ("Min", "Low", "Med", "High", "Max")}
        self.hard_crash_triggered = False
        self.stress_bins = {"ycruncher": None, "mprime": None}
        self.c0_handoff_events: List[Tuple[str, Any]] = []

    def set_topology_cache(self, *args: Any, **kwargs: Any) -> None:
        return None

    def read_boot_dmesg(self) -> str:
        return ""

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
                "governor": "powersave",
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
              watchdog: Optional[HardwareWatchdog] = None,
              os_cpus: Optional[Sequence[int]] = None) -> Dict[str, Any]:
        n = len(self.true_limits)
        cs_eff = (
            (self.current_cs["Med"][2] * 0.4)
            + (self.current_cs["High"][2] * 0.35)
            + (self.current_cs["Max"][2] * 0.25)
        ) if self.arch_gen == "Zen5" else 0.0
        if all_cores or (os_cpus and (core is None or core < 0)):
            avg_co = (sum(self.current_co.values()) / n) + cs_eff
            gain = 1.0 + max(-0.08, min(0.15, -avg_co * 0.0022))
            ops = 100000.0 * n * gain
            t = 101.0 if self.thermal_trip else max(52.0, 79.0 + avg_co * 0.25)
            eff = 5350.0 + (-avg_co * 7.5)
            return {"ok": True, "passed": True, "totalScoreOpsPerSec": round(ops, 1), "scoreOpsPerSec": round(ops / n, 1), "effectiveMhz": round(eff, 1), "stretchRatio": 0.9998, "stretchPpm": 999800, "peakTempC": round(t, 1), "checksumOk": True, "smcaNewErrors": 0}
        c = int(core or 0)
        st = self.stretch(c)
        co = self.current_co.get(c, 0)
        cs_sc = (
            (self.current_cs["High"][2] * 0.5)
            + (self.current_cs["Max"][2] * 0.5)
            + (self.current_cs["Med"][2] * 0.25)
        ) if self.arch_gen == "Zen5" else 0.0
        eff_co = co + cs_sc
        knee = self.stretch_knees[c]
        if co >= knee:
            ops = 120000.0 * (1.0 + (-eff_co) * 0.0012)
        else:
            ops = 120000.0 * (1.0 + (-knee) * 0.0012) * (1.0 - (knee - co) * 0.012)
        per_ccd = (n + 1) // 2 if self.ccds > 1 else n
        is_ccd1 = (self.ccds > 1 and c >= per_ccd)
        rep_fmax = float(self.fmax_mhz) if self.fmax_mhz is not None else (5950.0 if self.arch_gen == "Zen5" else 5750.0)
        core_ceil = rep_fmax if (not (self.ccds > 1 and self.is_x3d) or is_ccd1) else (rep_fmax - 400.0)
        sc_base_mhz = core_ceil - 120.0 + min(120.0, max(-120.0, -eff_co * 3.5))
        eff_sc = round(sc_base_mhz * st["stretchRatio"], 1)
        peak_sc_rep = round(core_ceil, 1)
        peak_sc_eff = round(max(eff_sc, (core_ceil - 30.0 + min(30.0, max(-40.0, -eff_co * 1.2))) * st["stretchRatio"]), 1)
        sc_temp = round(max(44.0, 62.0 + eff_co * 0.15), 1)
        return {
            "ok": True, "passed": True, "core": c,
            "totalScoreOpsPerSec": round(ops, 1), "scoreOpsPerSec": round(ops, 1),
            "effectiveMhz": eff_sc, "reportedMhz": peak_sc_rep,
            "peakEffectiveMhz": peak_sc_eff, "peakReportedMhz": peak_sc_rep,
            "stretchRatio": st["stretchRatio"], "stretchPpm": st["stretchPpm"],
            "peakTempC": sc_temp, "checksumOk": True, "smcaNewErrors": 0,
        }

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
                    return {"passed": False, "workload": workload, "engine": "sim", "reason": "SMCA_ERROR", "failingCoreHint": core_index, "smcaNewErrors": 1, "peakTempC": 66.0}
                # When multiple COs are active simultaneously (Phase 5/6 rotation or single-core bisect), apply combined_penalty
                other_active = any(k != core_index and v != 0 for k, v in self.current_co.items())
                eff_lim = self.true_limits[core_index] + (self.combined_penalty[core_index] if other_active else 0)
                if co < eff_lim:
                    return {"passed": False, "workload": workload, "engine": "sim", "reason": "CALC_ERROR", "failingCoreHint": core_index, "smcaNewErrors": 0, "peakTempC": 68.0}
                return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 64.0}

            # Combined all-core OR multi-core subset / bisect check (evaluate ONLY cores in os_cpus when non-empty!)
            if os_cpus:
                cpu_set = set(int(x) for x in os_cpus)
                checked_cores = [
                    i for i in sorted(self.current_co.keys())
                    if (i * 2) in cpu_set or (i * 2 + 1) in cpu_set
                ]
                if not checked_cores:
                    checked_cores = sorted(self.current_co.keys())
            else:
                checked_cores = sorted(self.current_co.keys())

            for i in checked_cores:
                co = self.current_co[i]
                eff_lim = self.true_limits[i] + self.combined_penalty[i]
                if co < eff_lim:
                    out_fail: Dict[str, Any] = {
                        "passed": False,
                        "workload": workload,
                        "engine": "sim",
                        "reason": "CALC_ERROR",
                        "smcaNewErrors": 0,
                        "peakTempC": 76.0,
                    }
                    if not (self.unattributed_combined and len(checked_cores) > 1):
                        out_fail["failingCoreHint"] = i
                    return out_fail
            return {"passed": True, "workload": workload, "engine": "sim", "reason": "OK", "smcaNewErrors": 0, "peakTempC": 75.0}
        finally:
            if pause_for_stresser and eff_c0 is not None:
                eff_c0.resume(settle_ms=0)

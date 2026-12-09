#!/usr/bin/python3
"""Persist a conservative clock floor and restore it before journald starts."""

import errno
import fcntl
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time


BUILD_EPOCH = Path("/usr/lib/clock-epoch")
FLOOR = Path("/var/lib/ceralive-clock-floor")
RESTORED = Path("/run/ceralive-clock-floor")
SAVE_LOCK = Path("/run/ceralive-clock-floor.lock")
NANOSECONDS = 1_000_000_000
MAX_EPOCH_ADVANCE = 5 * 366 * 86400


def plausible(floor):
    build = BUILD_EPOCH.stat().st_mtime_ns // NANOSECONDS
    return 0 < build <= floor <= build + MAX_EPOCH_ADVANCE


def read_floor():
    try:
        fd = os.open(FLOOR, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stamp:
            meta = os.fstat(stamp.fileno())
            if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.geteuid() or meta.st_mode & 0o022:
                return None
            payload = stamp.read(13)
    except OSError as error:
        if error.errno in (errno.ENOENT, errno.ELOOP, errno.EISDIR):
            return None
        raise
    if not re.fullmatch(rb"[1-9][0-9]{0,10}\n", payload):
        return None
    floor = int(payload)
    if meta.st_mtime_ns == floor * NANOSECONDS and plausible(floor):
        return floor
    return None


def restore():
    floor = read_floor()
    if floor is None:
        return
    timestamp = floor * NANOSECONDS
    if timestamp <= time.time_ns():
        return
    # Keep calendar timers gated while the system runs on a saved floor.
    RESTORED.write_text(f"{floor}\n", encoding="ascii")
    try:
        if timestamp > time.time_ns():
            time.clock_settime_ns(time.CLOCK_REALTIME, timestamp)
            return
    except OSError:
        RESTORED.unlink()
        raise
    RESTORED.unlink()


def sample_floor():
    monotonic_start = time.monotonic_ns()
    wall_start = time.time_ns()
    try:
        tracking = subprocess.check_output(
            ["chronyc", "-n", "-c", "-h", "/run/chrony/chronyd.sock", "tracking"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2,
        ).strip().split(",")
        # Reject a clock step while chronyc was sampling the reference.
        elapsed = time.monotonic_ns() - monotonic_start
        if abs(time.time_ns() - wall_start - elapsed) > NANOSECONDS // 10:
            return None
        if len(tracking) != 14 or tracking[-1] != "Normal":
            return None
        if not (1 <= int(tracking[2]) <= 15):
            return None
        wall_seconds = wall_start / NANOSECONDS
        if not (-1 <= wall_seconds - float(tracking[3]) <= 3600):
            return None
        # chronyc(1): |system time offset| + root dispersion + half root delay.
        correction, delay, dispersion = map(float, (tracking[4], tracking[10], tracking[11]))
        if not (delay >= 0 and dispersion >= 0):
            return None
        error = abs(correction) + dispersion + delay / 2
        if not (0 <= error <= 1):
            return None
        # Round down and reserve a second for sampling and rounding error.
        floor = math.floor(wall_seconds - error) - 1
        if plausible(floor):
            return floor
    except (subprocess.SubprocessError, FileNotFoundError, ValueError):
        pass
    return None


def save():
    # Serialize the timer and shutdown runs through the rename and directory sync.
    with SAVE_LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        floor = sample_floor()
        if floor is None or floor == read_floor():
            return
        with tempfile.NamedTemporaryFile(dir=FLOOR.parent, prefix=f".{FLOOR.name}.",
                                         delete=False) as stamp:
            temporary = Path(stamp.name)
            try:
                stamp.write(f"{floor}\n".encode("ascii"))
                stamp.flush()
                timestamp = floor * NANOSECONDS
                os.utime(stamp.fileno(), ns=(timestamp, timestamp))
                os.fsync(stamp.fileno())
                temporary.replace(FLOOR)
                directory = os.open(FLOOR.parent, os.O_DIRECTORY)
                try:
                    os.fsync(directory)
                finally:
                    os.close(directory)
            finally:
                temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    action = {"restore": restore, "save": save}[sys.argv[1]]
    try:
        action()
    except OSError as error:
        sys.exit(f"Clock floor {sys.argv[1]} failed: {error}")

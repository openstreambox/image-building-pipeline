#!/usr/bin/python3
"""Persist a conservative clock floor and restore it before journald starts."""

import ctypes
import errno
import fcntl
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time


BUILD_EPOCH = Path("/usr/lib/clock-epoch")
FLOOR = Path("/var/lib/ceralive-clock-floor")
RESTORED = Path("/run/ceralive-clock-floor")
SAVE_LOCK = Path("/run/ceralive-clock-floor.lock")
NANOSECONDS = 1_000_000_000
MAX_EPOCH_ADVANCE = 180 * 86400
ADJ_SETOFFSET = 0x0100
ADJ_NANO = 0x2000


class Timeval(ctypes.Structure):
    _fields_ = [("tv_sec", ctypes.c_long), ("tv_usec", ctypes.c_long)]


class Timex(ctypes.Structure):
    # Linux/glibc struct timex on the image's LP64 architectures. The kernel
    # writes back the whole structure, even when only modes and time are set.
    _fields_ = [
        ("modes", ctypes.c_uint),
        ("offset", ctypes.c_long),
        ("freq", ctypes.c_long),
        ("maxerror", ctypes.c_long),
        ("esterror", ctypes.c_long),
        ("status", ctypes.c_int),
        ("constant", ctypes.c_long),
        ("precision", ctypes.c_long),
        ("tolerance", ctypes.c_long),
        ("time", Timeval),
        ("tick", ctypes.c_long),
        ("ppsfreq", ctypes.c_long),
        ("jitter", ctypes.c_long),
        ("shift", ctypes.c_int),
        ("stabil", ctypes.c_long),
        ("jitcnt", ctypes.c_long),
        ("calcnt", ctypes.c_long),
        ("errcnt", ctypes.c_long),
        ("stbcnt", ctypes.c_long),
        ("tai", ctypes.c_int),
        ("padding", ctypes.c_int * 11),
    ]


def plausible(floor):
    try:
        build = BUILD_EPOCH.stat().st_mtime_ns // NANOSECONDS
    except FileNotFoundError:
        return False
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


def advance_clock(delta_ns):
    if ctypes.sizeof(ctypes.c_long) != 8:
        raise OSError(errno.ENOTSUP, "clock floor adjustment needs the LP64 timex ABI")
    adjustment = Timex()
    adjustment.modes = ADJ_SETOFFSET | ADJ_NANO
    adjustment.time.tv_sec, adjustment.time.tv_usec = divmod(delta_ns, NANOSECONDS)
    if ctypes.CDLL(None, use_errno=True).adjtimex(ctypes.byref(adjustment)) < 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def restore():
    try:
        floor = read_floor()
    except OSError as error:
        print(f"Clock floor unavailable: {error}", file=sys.stderr)
        return
    if floor is None:
        return
    timestamp = floor * NANOSECONDS
    if timestamp <= time.time_ns():
        return
    # Keep calendar timers gated while the system runs on a saved floor.
    RESTORED.write_text(f"{floor}\n", encoding="ascii")
    try:
        delta = timestamp - time.time_ns()
        if delta > 0:
            # Add the positive offset under the kernel's timekeeper lock.
            # An absolute set could go backwards if this process was suspended.
            advance_clock(delta)
            return
    except OSError:
        RESTORED.unlink()
        raise
    RESTORED.unlink()


def chrony_report(report):
    return subprocess.check_output(
        ["chronyc", "-n", "-c", "-h", "/run/chrony/chronyd.sock", report],
        text=True,
        stderr=subprocess.DEVNULL,
        timeout=1,
    )


def corroborated(reference):
    selected = agreeing = False
    for line in chrony_report("sources").splitlines():
        fields = line.split(",")
        if len(fields) != 10 or fields[0] not in ("^", "=") or fields[1] not in ("*", "+"):
            continue
        # LastRx, adjusted offset, and estimated error in seconds.
        age, offset, error = map(float, (fields[6], fields[7], fields[9]))
        if not (0 <= age <= 3600 and error >= 0 and abs(offset) + error <= 1):
            continue
        selected |= fields[1] == "*" and fields[2] == reference
        agreeing |= fields[1] == "+" and fields[2] != reference
    return selected and agreeing


def sample_floor():
    monotonic_start = time.monotonic_ns()
    wall_start = time.time_ns()
    try:
        tracking = chrony_report("tracking").strip().split(",")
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
        if not plausible(floor) or not corroborated(tracking[1]):
            return None
        # Reject a clock step during either of the source queries.
        elapsed = time.monotonic_ns() - monotonic_start
        if abs(time.time_ns() - wall_start - elapsed) <= NANOSECONDS // 10:
            return floor
    except (subprocess.SubprocessError, FileNotFoundError, ValueError):
        pass
    return None


def write_floor(floor, has_previous):
    staging = FLOOR.with_suffix(".new")
    previous = FLOOR.with_suffix(".previous")
    staging.unlink(missing_ok=True)
    previous.unlink(missing_ok=True)
    directory = os.open(FLOOR.parent, os.O_DIRECTORY)
    try:
        fd = os.open(staging, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as stamp:
            stamp.write(f"{floor}\n".encode("ascii"))
            stamp.flush()
            timestamp = floor * NANOSECONDS
            os.utime(stamp.fileno(), ns=(timestamp, timestamp))
            os.fsync(stamp.fileno())
        if has_previous:
            os.link(FLOOR, previous, follow_symlinks=False)
        staging.replace(FLOOR)
        try:
            os.fsync(directory)
        except OSError:
            # Keep the prior file visible if committing the rename fails.
            # Keep the backup path if the rollback rename itself fails.
            if has_previous:
                previous.replace(FLOOR)
            else:
                FLOOR.unlink()
            os.fsync(directory)
            raise
        previous.unlink(missing_ok=True)
    finally:
        os.close(directory)
        staging.unlink(missing_ok=True)


def save():
    # Serialize the timer and shutdown runs through the rename and directory sync.
    with SAVE_LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        floor = sample_floor()
        if floor is not None:
            previous = read_floor()
            if floor != previous:
                write_floor(floor, has_previous=previous is not None)


if __name__ == "__main__":
    action = {"restore": restore, "save": save}[sys.argv[1]]
    try:
        action()
    except OSError as error:
        sys.exit(f"Clock floor {sys.argv[1]} failed: {error}")

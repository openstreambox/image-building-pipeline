#!/usr/bin/python3 -I
"""Install a staged CeraUI package in a system service outside the SSH namespace."""

import fcntl
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid


SUPPORT_DIR = Path("/data/support")
UPDATE_LOCK = "/run/lock/ceralive-update.lock"
DPKG = "/usr/bin/dpkg"


def open_archive(path):
    prefix = f"{SUPPORT_DIR}/"
    parts = path.removeprefix(prefix).split("/")
    message = f"expected a regular .deb under {SUPPORT_DIR} with no symlinks or '..'"
    if not path.startswith(prefix) or not path.endswith(".deb") or set(parts) & {"", ".", ".."}:
        raise ValueError(message)

    # Open components relative to directory descriptors so a rename cannot
    # redirect a checked path to an unchecked one between validation and copy.
    flags = os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        directory = os.open(SUPPORT_DIR.parent, flags)
        try:
            for name in (SUPPORT_DIR.name, *parts[:-1]):
                child = os.open(name, flags, dir_fd=directory)
                os.close(directory)
                directory = child
            fd = os.open(parts[-1], os.O_PATH | os.O_NOFOLLOW, dir_fd=directory)
        finally:
            os.close(directory)
    except OSError as error:
        raise ValueError(f"{message} ({error.strerror})") from error

    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(message)
        return open(f"/proc/self/fd/{fd}", "rb")
    finally:
        os.close(fd)


def install_and_audit(path):
    install = subprocess.run(
        [DPKG, "--force-confdef", "--force-confold", "-i", "--", path],
        env={**os.environ, "DEBIAN_FRONTEND": "noninteractive"},
    )
    audit = subprocess.run([DPKG, "--audit"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if audit.stdout:
        sys.stdout.buffer.write(audit.stdout)
        sys.stdout.buffer.flush()
    audit_failed = audit.returncode != 0 or bool(audit.stdout.strip())
    if audit_failed:
        print("dpkg --audit reported a problem.", file=sys.stderr)
    else:
        print("dpkg --audit is clean")
    if install.returncode:
        code = install.returncode if install.returncode > 0 else 128 - install.returncode
        print(f"dpkg install failed (exit {code}). Correct the error before rerunning.", file=sys.stderr)
        return code
    if audit_failed:
        return 1
    service = subprocess.run(["/usr/bin/systemctl", "is-active", "--quiet", "ceralive.service"])
    if service.returncode:
        print("The package is installed, but ceralive.service is inactive. Check systemctl status ceralive.service.", file=sys.stderr)
        return 1
    return 0


def install(path):
    if not os.environ.get("INVOCATION_ID") or os.statvfs("/usr/local/bin").f_flag & os.ST_RDONLY:
        raise ValueError("installation requires a system service with writable /usr/local/bin")

    with (
        open_archive(path) as source,
        tempfile.TemporaryDirectory(dir=SUPPORT_DIR.parent, prefix=".ceralive-support-") as temp,
    ):
        archive = Path(temp) / "ceralive-device.deb"
        with archive.open("wb") as staged:
            shutil.copyfileobj(source, staged)
        package = subprocess.check_output(["/usr/bin/dpkg-deb", "--field", archive, "Package"])
        if package.strip() != b"ceralive-device":
            raise ValueError("expected package ceralive-device")

        lock = os.open(UPDATE_LOCK, os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o644)
        try:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise ValueError("CeraLive update lock is busy. Retry when the current operation finishes.") from error
            # Use the same power fence as RAUC. Shutdown either sees this
            # worker in the drain's writer list or the fence stops it here.
            admission = subprocess.run(["/usr/lib/rauc/ceralive-pre-install"])
            if admission.returncode:
                return admission.returncode
            return install_and_audit(archive)
        finally:
            os.close(lock)


def run_service(path):
    unit = f"ceralive-support-deb-{uuid.uuid4().hex}.service"
    # Keep dpkg's streams attached to the journal if the SSH session drops.
    result = subprocess.run([
        "/usr/bin/systemd-run", "--system", "--wait", "--collect", "--service-type=exec",
        "--expand-environment=no", f"--unit={unit}", "--property=RequiresMountsFor=/data",
        "--property=Before=ceralive-write-drain.service",
        "--property=StandardOutput=journal", "--property=StandardError=journal",
        "--", Path(__file__).resolve(), "--install", path,
    ])
    subprocess.run(["/usr/bin/journalctl", "--sync"])
    journal = subprocess.run(["/usr/bin/journalctl", "--boot", "--unit", unit, "--output=cat", "--no-pager"])
    return result.returncode or journal.returncode


def main(args):
    if os.geteuid() != 0:
        raise ValueError("run this command with sudo")
    if len(args) == 1:
        return run_service(args[0])
    if len(args) == 2 and args[0] == "--install":
        return install(args[1])
    raise ValueError(f"usage: sudo ceralive-support-deb-install {SUPPORT_DIR}/path/to/package.deb")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"ceralive-support-deb-install: {error}")

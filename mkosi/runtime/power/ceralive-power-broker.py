#!/usr/bin/python3
"""Admission broker for deliberate power-off and reboot requests.

Every supported deliberate power request goes through this one root service:
the power button's completed hold, a local power action CeraUI has admitted,
and an operator's `ceralive-poweroff` / `ceralive-reboot` at a terminal. The
broker is the only caller allowed to skip shutdown block locks (polkit rule
60-ceralive-power-broker.rules matches its exact unit), so CeraUI's stream lock
still refuses every other plain request.

A request is admitted from the peer's socket-bound pidfd, never from what the
client claims:
  - root in ceralive-button.service: power-off only (the hold is the intent);
  - root in ceralive.service: power-off or reboot (CeraUI's gate and dialog);
  - root, or a member of the operator group, on its own foreground controlling
    terminal: the broker opens that terminal itself and reads one typed word.

Admitted intent is held here, upstream of logind, until the writers settle:
  1. the power fence file exists, so RAUC's pre-install handler refuses any
     install that has not started writing (CLI, direct D-Bus, hawkBit alike);
  2. the shared update lock, then dpkg's frontend lock, fence the update units
     and package installs;
  3. no RAUC install is running: Installer.Operation is idle *and* nothing is
     mounted below RAUC's mount prefix in RAUC's own namespace, both read from
     one stable bus owner (an install keeps its bundle mounted until it has
     finished; RAUC can report idle while a rejected competing install
     unwinds), no writer unit is executing, no slot activation runs.
Only then the broker asks logind over D-Bus (PowerOffWithFlags /
RebootWithFlags with SKIP_INHIBITORS). There is no systemctl and no direct
target start. A typed D-Bus refusal is a failure; no reply, a timeout or a lost
connection is uncertain and is never retried. The wait is bounded: a request
still waiting ADMISSION_BOUND_S after its admission goes on to logind anyway,
and says why. The shutdown drain below then waits for the same writers and
decides which of them may be cut; this broker never cuts a write itself.

Its state lives in one record, state.json, which only Broker.publish writes,
whole and atomically: the latest request at the top level, every request of
this boot by id under "requests". An admission is that one write, and a request
changes in memory only after its write happened.

`drain` is the same writer check used at shutdown by ceralive-write-drain.service,
which is ordered after the writer units, so any shutdown path (also logind's own
power-key handling) waits for running writes before they are stopped.

CeraUI's OS-stage guard is a lease on the update lock, not a writer: it holds
the lock for an OS stage and lets go only when CeraUI writes its release token,
ignoring SIGTERM so a CeraUI crash can't drop it mid-install. When CeraUI is
gone (stopped, crashed for good, or stopping with the system), nobody would
write that token. With the install fence in place and RAUC settled, the broker
and the drain write it themselves (StageLease), so neither waits on it forever.
"""
import errno
import fcntl
import fnmatch
import grp
import json
import math
import os
import pwd
import queue
import re
import selectors
import signal
import socket
import stat
import struct
import subprocess
import sys
import termios
import threading
import time
import uuid

RUN_DIR = os.environ.get('CERALIVE_POWER_RUN_DIR', '/run/ceralive-power')
# The broker's one persisted record: the latest request at the top level, and
# every request of this boot under "requests" by id. Written whole, atomically,
# by Broker.publish only.
STATE_FILE = os.path.join(RUN_DIR, 'state.json')
# One fence file per owner: the broker's for its request, the drain's for the
# shutdown. RAUC's pre-install handler refuses while any of them exists.
FENCE_DIR = os.environ.get('CERALIVE_POWER_FENCE_DIR', os.path.join(RUN_DIR, 'fence.d'))
# A finished request's record is kept this long in boot time (CLOCK_BOOTTIME,
# which wall-clock corrections don't move), so whoever submitted it can still
# read its result; one still in progress is never dropped.
KEEP_FINISHED_S = 86400
FINISHED_STATES = ('failed', 'submitted')
BOOT_ID_FILE = '/proc/sys/kernel/random/boot_id'
# Retry delay bounds for restoring the install fence and the update lock of a
# request whose outcome is unknown.
RETRY_MIN_S, RETRY_MAX_S = 1, 30
# `stuck` is no longer written (ADMISSION_BOUND_S replaced it); a record written
# by an earlier broker of this boot is still read as a waiting request.
KNOWN_STATES = ('idle', 'failed', 'admitted', 'waiting', 'stuck', 'submitting', 'submitted', 'uncertain')
SHUTDOWN_TARGETS = ('poweroff.target', 'reboot.target', 'halt.target', 'kexec.target',
                    'shutdown.target', 'final.target')
UPDATE_LOCK = os.environ.get('CERALIVE_UPDATE_LOCK_PATH', '/run/lock/ceralive-update.lock')
DPKG_LOCK = os.environ.get('CERALIVE_DPKG_LOCK_PATH', '/var/lib/dpkg/lock-frontend')
ACTIVATION_LOCK = os.environ.get('CERALIVE_ACTIVATION_LOCK', '/run/lock/ceralive-rauc-activate.lock')
RAUC_SYSTEM_CONF = '/etc/rauc/system.conf'
RAUC_DEFAULT_MOUNT_PREFIX = '/mnt/rauc'
PROC_ROOT = '/proc'
# The kernel's lock table and the processes it names (dpkg's lock holders).
LOCK_PROC = '/proc'
SYSTEM_MOUNT_NS = '/proc/1/ns/mnt'
OPERATOR_GROUP = 'ceralive-power'
BUTTON_UNIT = 'ceralive-button.service'
CERAUI_UNIT = 'ceralive.service'
WRITER_UNITS = ('ceralive-software-update.service', 'ceralive-os-stage-guard.service',
                'ceralive-slot-sync.service', 'ceralive-boot-script-sync.service')
WRITER_UNIT_PATTERNS = ('ceralive-kernel-stage-*.service', 'ceralive-rauc-arm@*.service',
                        'ceralive-support-deb-*.service')
# The shutdown drain warns once after this long (a wall message naming what it
# waits for).
ESCALATE_S = 900
# The drain journals what it waits for when that changes and otherwise at the
# first round at least this long after its last such line.
STATUS_S = 30
# A waiting request's record is written again at the first admission step at
# least this long after the last write, so its `waited` (seconds since
# admission) stays current for a reader of state.json. A step with RAUC hung is
# a 5 s Operation read and a 1 s sleep, so `waited` then moves in ~6 s steps.
WAITED_REFRESH_S = 5
# A deliberate request still waiting this long after its admission goes on to
# logind anyway (docs/power-admission.md, "How long a deliberate request
# waits"). Its writers are then the shutdown drain's: ceralive-write-drain.service
# waits for the same ones, cuts only an inactive-slot write that stalled for
# STALL_S, and the power targets force the action 2 h later at the latest. The
# bound is the broker's former escalation mark: CeraUI already tells the user
# "after 15 minutes", and the drain warns at the same mark. While the broker
# waits, CeraUI and remote access stay up and show what it waits for; a normal
# wait (a slot sync, a package install, an install nearly done) ends well
# before it.
ADMISSION_BOUND_S = 900
# A package install the broker sees through dpkg's lock alone (the update lock
# is already the broker's, so it is no update unit: dpkg by hand in a login
# session, boot-time dpkg recovery) is not ordered before the drain, and a
# shutdown would stop it beside the drain. Such a wait, or one where dpkg's lock
# can't be opened, goes ahead only after the 2 h every package install gets
# from the power targets' backstop.
PACKAGE_BOUND_S = 7200
# The shutdown drain's bound (docs/power-admission.md, "How long a shutdown
# waits"). Writers whose cut costs at most a rewrite of the inactive slot are
# let go after STALL_S without progress: a RAUC install (a cut slot is never
# activated and the next install rewrites it), the slot sync (the script leaves
# the target slot bad), the boot.scr sync (a .new file and a rename), CeraUI's
# OS-stage lease (it writes nothing itself) and an install fence that can't be
# written. Every other writer (dpkg and apt on the booted slot, support
# packages, kernel staging, slot arming and activation, and anything whose
# state can't be read) is never let go by the drain; only the power targets'
# JobTimeoutSec backstop (60-ceralive-wait-for-writes.conf) ends that wait.
STALL_S = 600
RAUC_UNIT = 'rauc.service'
STALL_CUT_UNITS = ('ceralive-slot-sync.service', 'ceralive-boot-script-sync.service',
                   'ceralive-os-stage-guard.service')
STALL_CUT_PREFIXES = ('os-install', 'install fence')
# Units whose own I/O is progress, and the cgroup tree it is read from. Their
# unit files (a drop-in for rauc.service) turn on IOAccounting so io.stat exists.
MEASURED_UNITS = ('ceralive-slot-sync.service', 'ceralive-boot-script-sync.service')
CGROUP_ROOT = os.environ.get('CERALIVE_CGROUP_ROOT', '/sys/fs/cgroup')
# CeraUI's OS-stage guard (deployment/ceralive-os-stage-guard in CeraUI): it runs
# as `flock -x <update lock> ceralive-os-stage-guard <token>` in this transient
# unit and exits once <dir>/release holds its token.
OS_STAGE_GUARD_UNIT = 'ceralive-os-stage-guard.service'
OS_STAGE_DIR = os.environ.get('CERALIVE_OS_STAGE_DIR', '/run/ceralive/os-stage')
STAGE_TOKEN = re.compile(r'[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}')
# RAUC idle with nothing mounted this long, under the fence, before the lease is
# let go; a live CeraUI gets LEASE_GRACE_S more at shutdown to let go itself; the
# guard checks its token every second and gets LEASE_EXIT_S to exit.
LEASE_SETTLE_S = 5
LEASE_GRACE_S = 30
LEASE_EXIT_S = 5
PROMPT_S = 60
FIRST_READ_S = 5
MAX_CONNECTIONS = 32
MAX_PROMPTS = 4
SO_PEERPIDFD = getattr(socket, 'SO_PEERPIDFD', 77)
SKIP_INHIBITORS = 1 << 4
ACTIONS = {'POWEROFF': 'poweroff', 'REBOOT': 'reboot', 'RECOVER': 'recover'}
# Errors that say the call may or may not have reached logind.
UNCERTAIN_ERRORS = ('org.freedesktop.DBus.Error.NoReply', 'org.freedesktop.DBus.Error.Timeout',
                    'org.freedesktop.DBus.Error.TimedOut', 'org.freedesktop.DBus.Error.Disconnected',
                    'org.freedesktop.DBus.Error.IOError', 'org.freedesktop.DBus.Error.NoServer')
ACTIVE_STATES = ('admitted', 'waiting', 'stuck', 'submitting', 'submitted', 'uncertain')


def log(message):
    print(message, flush=True)


def boot_clock():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def boot_id():
    try:
        with open(BOOT_ID_FILE) as source:
            return source.read().strip()
    except OSError:
        return ''


# --- the shared writer check (broker and shutdown drain) ---------------------

def run(argv, timeout):
    return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)


def dbus_property(service, path, interface, name, runner=run):
    """One D-Bus property, read as a Properties.Get call: systemd 257's
    `busctl get-property` ignores --timeout and waits the 25 s D-Bus default,
    a `busctl call` ends at it. The call prints the variant (`v s "idle"`); the
    result's stdout is the value as get-property prints it (`s "idle"`), and
    empty when the answer isn't a variant."""
    out = runner(['busctl', '--system', '--timeout=5', 'call', service, path,
                  'org.freedesktop.DBus.Properties', 'Get', 'ss', interface, name], 10)
    fields = out.stdout.split(None, 1)
    value = fields[1] if out.returncode == 0 and len(fields) == 2 and fields[0] == 'v' else ''
    return subprocess.CompletedProcess(out.args, out.returncode, value, out.stderr)


def rauc_operation_busy(runner=run):
    """RAUC's own answer. An unreadable answer counts as busy; only a missing
    service counts as idle."""
    try:
        out = dbus_property('de.pengutronix.rauc', '/', 'de.pengutronix.rauc.Installer', 'Operation', runner)
    except (OSError, subprocess.SubprocessError):
        return True
    if out.returncode == 0:
        return out.stdout.split() != ['s', '"idle"']
    # Only RAUC's absence from the bus: an error about the call itself (a
    # missing property or interface) is no answer, so busy.
    unknown = ('ServiceUnknown', 'was not provided by any .service', 'not activatable',
               'NameHasNoOwner', 'does not have an owner')
    return not any(text in out.stderr for text in unknown)


def rauc_process(runner=run):
    """PID of the process that owns RAUC's D-Bus name (the packaged unit or a
    manual `rauc service`), None when no RAUC service runs."""
    out = runner(['busctl', '--system', '--timeout=5', 'call', 'org.freedesktop.DBus', '/org/freedesktop/DBus',
                  'org.freedesktop.DBus', 'GetConnectionUnixProcessID', 's', 'de.pengutronix.rauc'], 10)
    if out.returncode == 0:
        fields = out.stdout.split()
        if len(fields) == 2 and fields[0] == 'u' and fields[1].isdigit():
            return int(fields[1])
        raise OSError('unreadable RAUC owner')
    no_owner = ('NameHasNoOwner', 'no such name', 'not have an owner', 'has no owner',
                'was not provided by any .service', 'ServiceUnknown')
    if any(text in out.stderr for text in no_owner):
        return None
    raise OSError(out.stderr.strip() or 'RAUC owner unknown')


def rauc_mount_prefix(pid):
    """RAUC's effective mount prefix: its --mount argument, else system.conf's
    mount-prefix, else the built-in default."""
    with open(f'{PROC_ROOT}/{pid}/cmdline', 'rb') as source:
        args = source.read().decode(errors='replace').split('\0')
    for index, arg in enumerate(args):
        if arg.startswith('--mount='):
            return arg.split('=', 1)[1]
        if arg == '--mount' and index + 1 < len(args):
            return args[index + 1]
    try:
        with open(RAUC_SYSTEM_CONF) as conf:
            for line in conf:
                key, _, value = line.partition('=')
                if key.strip() == 'mount-prefix' and value.strip():
                    return value.strip()
    except OSError:
        pass
    return RAUC_DEFAULT_MOUNT_PREFIX


def process_start(pid):
    """(pid, start time): a process identity that a reused pid doesn't share."""
    with open(f'{PROC_ROOT}/{pid}/stat', 'rb') as source:
        data = source.read()
    return pid, int(data[data.rindex(b')') + 2:].split()[19])


def mounts_of(pid):
    """Mounts below RAUC's prefix in the namespace of process `pid` (the
    packaged unit runs with MountFlags=slave, so they never reach PID 1). An
    install keeps its bundle mounted from before its pre-install handler until
    it has finished. Raises OSError when unreadable."""
    prefix = rauc_mount_prefix(pid).rstrip('/') + '/'
    with open(f'{PROC_ROOT}/{pid}/mountinfo') as source:
        lines = source.read().splitlines()
    # Only mounts below the prefix: systemd bind-mounts the prefix itself
    # (RuntimeDirectory=rauc/mnt) into the namespace for the service's lifetime.
    points = []
    for line in lines:
        fields = line.split()
        if len(fields) > 4 and fields[4].startswith(prefix):
            points.append(fields[4])
    return points


def rauc_mounts(runner=run):
    """Mounts the current RAUC owner holds under its prefix. Anything
    unreadable counts as a mount."""
    try:
        pid = rauc_process(runner)
    except (OSError, subprocess.SubprocessError) as error:
        return [f'(RAUC process unknown: {error})']
    if pid is None:
        return []
    try:
        return mounts_of(pid)
    except OSError:
        return ['(RAUC mount table unreadable)']


def unit_state(unit, runner=run):
    try:
        out = runner(['systemctl', 'show', '--property=ActiveState', '--value', unit], 10)
    except (OSError, subprocess.SubprocessError):
        return 'unknown'
    return out.stdout.strip() if out.returncode == 0 and out.stdout.strip() else 'unknown'


def rauc_unit_state(runner=run):
    return unit_state('rauc.service', runner)


def rauc_busy(runner=run, attempts=3):
    """What says a RAUC install may run, or '' when none can. RAUC's Operation
    and its mount table are read between two lookups of the bus owner, and count
    only when both lookups found the same process (pid and start time); a
    changing owner is looked at again, and one that never holds still is busy.
    Without a bus owner, rauc.service must be inactive: a worker tearing down
    after the name is gone may still hold its bundle. With the fence in place, a
    RAUC that starts later can't write: its install passes the pre-install
    handler after mounting."""
    for _ in range(attempts):
        try:
            pid = rauc_process(runner)
            if pid is None:
                unit = rauc_unit_state(runner)
                if unit in ('inactive', 'failed') and rauc_process(runner) is None:
                    return ''
                if unit in ('inactive', 'failed'):
                    continue  # it came up meanwhile
                return f'os-install (rauc.service {unit} without its bus name)'
            before = process_start(pid)
            operation = rauc_operation_busy(runner)
            mounts = mounts_of(pid)
            again = rauc_process(runner)
            if again is None or process_start(again) != before:
                continue
        except (OSError, ValueError, IndexError, subprocess.SubprocessError) as error:
            return f'os-install (RAUC unreadable: {error})'
        if operation:
            return 'os-install (rauc.service)'
        if mounts:
            return 'os-install (rauc mounts)'
        return ''
    return 'os-install (RAUC owner changing)'


def rauc_installing(runner=run):
    return bool(rauc_busy(runner))


def executing_writer_units(runner=run):
    """Writer units that are executing. A unit kept active after it finished
    (RemainAfterExit=yes, sub-state `exited`) is a receipt, not work."""
    try:
        out = runner(['systemctl', 'list-units', '--no-legend', '--plain', '--all', '--type=service',
                      *WRITER_UNITS, *WRITER_UNIT_PATTERNS], 10)
    except (OSError, subprocess.SubprocessError):
        return ['(unit state unreadable)']
    if out.returncode != 0:
        return ['(unit state unreadable)']
    busy = []
    for line in out.stdout.splitlines():
        fields = line.split()
        if len(fields) < 4:
            continue
        unit, _load, active, sub = fields[:4]
        if active in ('activating', 'deactivating', 'reloading') or (active == 'active' and sub != 'exited'):
            busy.append(unit)
    return busy


def holder_cgroup(pid, proc=None):
    """The cgroup v2 path that holds this process (`/system.slice/x.service`), or None."""
    try:
        with open(os.path.join(proc or LOCK_PROC, str(pid), 'cgroup')) as source:
            for line in source:
                if line.startswith('0::'):
                    return line[3:].strip() or None
    except OSError:
        pass
    return None


def dpkg_held_outside_writer_units(proc=None):
    """dpkg's frontend lock held by a process that no writer unit runs (dpkg in
    a login session, boot-time dpkg recovery), read from the kernel's lock table
    without opening the lock file. Such a holder isn't ordered before the
    shutdown drain. An item per holder; an unreadable table is one item too."""
    try:
        lock = os.stat(DPKG_LOCK)
    except FileNotFoundError:
        return []
    except OSError as error:
        return [f'package-install (dpkg lock: {error.strerror or error})']
    key = f'{os.major(lock.st_dev):02x}:{os.minor(lock.st_dev):02x}:{lock.st_ino}'
    try:
        with open(os.path.join(proc or LOCK_PROC, 'locks')) as source:
            table = source.read().splitlines()
    except OSError as error:
        return [f'package-install (lock table: {error.strerror or error})']
    outside = []
    for line in table:
        fields = line.split()
        if len(fields) < 6 or fields[1] == '->' or key not in fields:
            continue  # another file, or a process waiting for the lock
        pid = fields[fields.index(key) - 1]
        if pid == str(os.getpid()):
            continue
        cgroup = holder_cgroup(pid, proc) if pid.isdigit() else None
        parent, _, unit = (cgroup or '').rpartition('/')
        if parent == '/system.slice' and any(fnmatch.fnmatchcase(unit, name)
                                             for name in WRITER_UNITS + WRITER_UNIT_PATTERNS):
            continue  # an update unit's own apt: a system unit ordered before the drain
        # A unit of that name elsewhere (a user manager's) isn't ordered before it.
        item = f'package-install (dpkg, {unit or "pid " + pid})'
        if item not in outside:
            outside.append(item)
    return outside


def dpkg_lock_holder(path=None):
    """PID holding dpkg's frontend lock (fcntl), else None. It opens and closes
    the lock file, which drops any fcntl lock this process holds on it: only a
    process that holds no such lock may call it (the drain, never the broker)."""
    path = path or DPKG_LOCK
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    except FileNotFoundError:
        return None
    except OSError:
        return -1
    try:
        query = struct.pack('hhqqi', fcntl.F_WRLCK, os.SEEK_SET, 0, 0, 0)
        kind, _, _, _, pid = struct.unpack('hhqqi', fcntl.fcntl(fd, fcntl.F_GETLK, query))
        return None if kind == fcntl.F_UNLCK else pid
    except OSError:
        return -1
    finally:
        os.close(fd)


def activation_busy(path=None):
    """The slot activation lock is a flock: probing it is safe in any process."""
    try:
        fd = os.open(path or ACTIVATION_LOCK, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o644)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


def shutdown_in_flight(runner=run):
    """What says a power action may be under way: logind preparing for
    shutdown (its delay phase), a queued shutdown job, or the manager not
    plainly up. Fails closed: an error or an empty answer counts. It can't see a
    call still waiting for authorization, so it only gates an operator's
    explicit recovery, never clears anything by itself."""
    seen = []
    try:
        out = dbus_property('org.freedesktop.login1', '/org/freedesktop/login1',
                            'org.freedesktop.login1.Manager', 'PreparingForShutdown', runner)
        if out.returncode != 0 or out.stdout.split() != ['b', 'false']:
            seen.append('logind preparing for shutdown' if out.stdout.split() == ['b', 'true']
                        else '(logind state unreadable)')
        out = runner(['systemctl', 'list-jobs', '--no-legend', '--plain'], 10)
        if out.returncode != 0:
            seen.append('(job queue unreadable)')
        else:
            seen += [f'{fields[1]} queued' for fields in (line.split() for line in out.stdout.splitlines())
                     if len(fields) > 1 and fields[1] in SHUTDOWN_TARGETS]
        out = runner(['systemctl', 'is-system-running'], 10)
        # Its exit status is nonzero for `degraded` too: only the named states
        # count, and anything else (also no answer) is not quiet.
        manager = out.stdout.strip()
        if manager == 'stopping':
            seen.append('the system is stopping')
        elif manager not in ('running', 'degraded'):
            seen.append(f'(manager state: {manager or out.stderr.strip() or "no answer"})')
    except (OSError, subprocess.SubprocessError) as error:
        seen.append(f'(shutdown state unreadable: {error})')
    return seen


def busy_writers(runner=run, check_dpkg=True, check_rauc=True):
    busy = []
    rauc = rauc_busy(runner) if check_rauc else ''
    if rauc:
        busy.append(rauc)
    busy.extend(executing_writer_units(runner))
    if check_dpkg:
        holder = dpkg_lock_holder()
        if holder is not None:
            busy.append(f'package-install (dpkg, pid {holder})')
    if activation_busy():
        busy.append('slot activation')
    return busy


def put_fence(owner, content):
    """Create the owner's fence (atomically). Raises when it can't."""
    os.makedirs(FENCE_DIR, exist_ok=True)
    path = os.path.join(FENCE_DIR, owner)
    temp = path + '.new'
    with open(temp, 'w') as out:
        out.write(content + '\n')
    os.replace(temp, path)


def read_fence(owner):
    """The id in the owner's fence, None when there is none, 'unknown' when
    one exists but can't be read."""
    try:
        with open(os.path.join(FENCE_DIR, owner)) as source:
            return source.read().strip() or 'unknown'
    except FileNotFoundError:
        return None
    except OSError:
        return 'unknown'


def failure_marked(request_id):
    """Whether a failure mark exists. One that can't be looked up counts: a
    request whose failure may have been told is never resumed."""
    try:
        os.stat(failure_mark(request_id))
    except FileNotFoundError:
        return False
    except OSError as error:
        log(f'could not look up the failure mark of {request_id}: {error}; not resumed')
    return True


def failure_mark(request_id):
    """An empty file that records a failure the record can't hold yet (a full
    /run): it needs no data block, and a restarted broker reads it before
    resuming the request, so a failure already told is never submitted."""
    return os.path.join(os.path.dirname(STATE_FILE), f'failed.{request_id}')


def drop_fence(owner):
    """Only the owner removes its fence; the drain never removes its own."""
    try:
        os.unlink(os.path.join(FENCE_DIR, owner))
    except FileNotFoundError:
        pass
    except OSError as error:
        # Logged, not raised: a failure must still be recorded and let go.
        log(f'could not remove the {owner} fence: {error}')


# --- CeraUI's OS-stage lease ----------------------------------------------------

def stage_token():
    """The token the running guard waits for, or None. Read only from the
    guard's own private directory, and only once the guard has marked itself
    ready with that token (it is in its release loop)."""
    try:
        info = os.lstat(OS_STAGE_DIR)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o777 != 0o700:
            return None
        values = []
        for name in ('token', 'ready'):
            fd = os.open(os.path.join(OS_STAGE_DIR, name), os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
            with os.fdopen(fd) as source:
                values.append(source.read(128).strip())
    except OSError:
        return None
    token, ready = values
    return token if STAGE_TOKEN.fullmatch(token) and ready == token else None


def write_stage_release(token):
    """<dir>/release with the token, as the guard checks it: a regular root file,
    mode 0600, one link; written whole and renamed into place."""
    temp = os.path.join(OS_STAGE_DIR, f'.release.{uuid.uuid4()}')
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'w') as out:
            out.write(token + '\n')
        os.replace(temp, os.path.join(OS_STAGE_DIR, 'release'))
    except OSError:
        try:
            os.unlink(temp)
        except OSError:
            pass
        raise


def release_stage_lease(runner=run, sleep=time.sleep):
    """Let go of the guard's lease the way CeraUI does, with its release token.
    A guard that doesn't exit on it (no readable token, a foreign directory) is
    killed: it ignores SIGTERM by design. Only called with the install fence in
    place and RAUC settled, so no OS stage can write any more."""
    token = stage_token()
    if token:
        try:
            write_stage_release(token)
        except OSError as error:
            log(f'Could not write the OS-stage release token: {error}')
            token = None
    if token:
        for _ in range(int(LEASE_EXIT_S / 0.2)):
            if OS_STAGE_GUARD_UNIT not in executing_writer_units(runner):
                return 'released with its token'
            sleep(0.2)
    try:
        runner(['systemctl', 'kill', '--signal=SIGKILL', OS_STAGE_GUARD_UNIT], 10)
    except (OSError, subprocess.SubprocessError) as error:
        return f'could not be stopped ({error})'
    return 'stopped (SIGKILL)'


class StageLease:
    """When the guard's lease may be let go for CeraUI: RAUC has been idle with
    nothing mounted for LEASE_SETTLE_S under the install fence, and CeraUI is
    not there to do it (inactive or failed; a restarting CeraUI adopts its guard
    and lets go itself). At shutdown CeraUI is stopped in parallel with the
    drain, so there a CeraUI that is still active gets LEASE_GRACE_S, then the
    lease goes anyway: a lease with no running write never holds a shutdown
    longer than that. A running RAUC install still holds it without a bound."""

    def __init__(self, runner, now, shutdown):
        self.runner, self.now, self.shutdown = runner, now, shutdown
        self.quiet_since = None

    def due(self, rauc_idle):
        t = self.now()
        if not rauc_idle:
            self.quiet_since = None
            return False
        if self.quiet_since is None:
            self.quiet_since = t
        quiet = t - self.quiet_since
        if quiet < LEASE_SETTLE_S:
            return False
        owner = unit_state(CERAUI_UNIT, self.runner)
        if owner in ('inactive', 'failed'):
            return True
        return self.shutdown and (owner != 'active' or quiet >= LEASE_SETTLE_S + LEASE_GRACE_S)

    def let_go(self, sleep=time.sleep):
        outcome = release_stage_lease(self.runner, sleep)
        log(f'CeraUI\'s OS-stage lease held the update lock with RAUC idle and CeraUI '
            f'{unit_state(CERAUI_UNIT, self.runner)}; {outcome}.')
        self.quiet_since = None
        return outcome


# --- the shutdown drain's progress bound --------------------------------------

def stall_cuttable(item):
    """A busy item the drain may let go after STALL_S without progress."""
    return item.startswith(STALL_CUT_PREFIXES) or item in STALL_CUT_UNITS


def writer_identity(item):
    """The writer an item names, without its diagnostic detail: an install whose
    state flips between readable and unreadable, or a fence whose error text
    changes, is still the same writer."""
    return item.split(' (', 1)[0]


def measured_unit(item):
    """The unit whose cgroup I/O is the item's progress, or None."""
    if item.startswith('os-install'):
        return RAUC_UNIT
    return item if item in MEASURED_UNITS else None


def io_bytes(io_stat):
    """rbytes + wbytes over every device line of a cgroup's io.stat."""
    total = 0
    for line in io_stat.splitlines():
        for field in line.split()[1:]:
            key, _, value = field.partition('=')
            if key in ('rbytes', 'wbytes') and value.isdigit():
                total += int(value)
    return total


# Installer.Progress as busctl prints it: percentage, message, nesting depth.
PROGRESS_VALUE = re.compile(r'\(isi\) -?[0-9]+ "(?:[^"\\]|\\.)*" -?[0-9]+')


def rauc_progress(runner=run):
    """RAUC's Installer.Progress as it prints, or None when unreadable."""
    try:
        out = dbus_property('de.pengutronix.rauc', '/', 'de.pengutronix.rauc.Installer', 'Progress', runner)
    except (OSError, subprocess.SubprocessError):
        return None
    text = out.stdout.strip()
    return text if out.returncode == 0 and PROGRESS_VALUE.fullmatch(text) else None


class Progress:
    """How long the cuttable writers have gone without progress. Progress is a
    cuttable writer not seen before in this drain, a change in the summed
    rbytes + wbytes of a measured unit's cgroup (io.stat), or a change in RAUC's
    progress. Each signal is compared with its last successful reading, so a
    missed reading neither counts as progress nor erases the one before it. A
    reading that can't be taken is no progress: the cut costs only a rewrite of
    the inactive slot, and a slow writer that does move keeps its window.

    The clock starts at `since` (the drain's start): the writers of the first
    observation were there then, so they are not progress. RAUC's progress is
    read first (on a hung RAUC the read takes 5 s); the observation is timed
    after it and before the cgroup counters, which are read last. Every reading
    then answers at or after that time, so one that shows no change says
    nothing moved up to it, and a writer that moved during the slow read is
    seen by its counter. Progress counts from the end of the readings that saw
    it."""

    def __init__(self, runner, now, since=None):
        self.runner, self.now = runner, now
        self.seen, self.samples, self.cgroups = set(), {}, {}
        self.moved_at = now() if since is None else since
        self.first = True
        self.unreadable = set()

    def cgroup(self, unit):
        if unit not in self.cgroups:
            try:
                out = self.runner(['systemctl', 'show', '--property=ControlGroup', '--value', unit], 10)
                path = out.stdout.strip() if out.returncode == 0 else ''
            except (OSError, subprocess.SubprocessError):
                path = ''
            if not path.startswith('/'):
                return None
            self.cgroups[unit] = path
        return self.cgroups[unit]

    def unit_bytes(self, unit):
        path = self.cgroup(unit)
        try:
            if path is None:
                raise OSError('no control group')
            with open(os.path.join(CGROUP_ROOT, path.lstrip('/'), 'io.stat')) as source:
                return io_bytes(source.read())
        except OSError as error:
            self.cgroups.pop(unit, None)  # looked up again: the unit may have restarted elsewhere
            if unit not in self.unreadable:
                self.unreadable.add(unit)
                log(f'No I/O reading for {unit} ({error.strerror or error}); its progress is not seen.')
            return None

    def observe(self, cuttable):
        """Seconds since the cuttable writers last made progress."""
        writers = {writer_identity(item) for item in cuttable}
        units = {measured_unit(item) for item in cuttable} - {None}
        moved = bool(writers - self.seen) and not self.first
        self.first = False
        self.seen |= writers
        keys = set(units)
        readings = []
        if 'os-install' in writers:
            keys.add('rauc progress')
            readings.append(('rauc progress', rauc_progress(self.runner)))
        t = self.now()
        readings += [(unit, self.unit_bytes(unit)) for unit in sorted(units)]
        moved = self.compare(readings) or moved
        for key in set(self.samples) - keys:
            # A writer that has left starts from a first reading if it comes back.
            del self.samples[key]
        for unit in set(self.cgroups) - units:
            del self.cgroups[unit]
        if moved:
            # It moved at most when its last reading answered.
            self.moved_at = self.now()
        return max(0.0, t - self.moved_at)

    def compare(self, readings):
        """Store the readings; True when one differs from the last good one."""
        moved = False
        for key, value in readings:
            if value is None:
                continue
            if key in self.samples and value != self.samples[key]:
                moved = True
            self.samples[key] = value
        return moved

    def counters_moved(self, cuttable):
        """Read the cuttable writers' I/O counters once more, right before the
        drain lets go (RAUC's progress is not read again: on a hung RAUC that
        takes 5 s). True, and the stall clock starts over, when one moved since
        the round's readings."""
        units = {measured_unit(item) for item in cuttable} - {None}
        if not self.compare([(unit, self.unit_bytes(unit)) for unit in sorted(units)]):
            return False
        self.moved_at = self.now()
        return True


def hold_dpkg_lock():
    """Take dpkg's frontend lock for the moment the drain lets go, so no package
    install starts between its last check and its return. Returns the open fd
    (close it to release), None when there is no dpkg database to lock (the
    caller then probes it read-only), or False when a package install holds it
    or the lock can't be taken for another reason: the drain then waits and
    tries again, so it never lets go without the lock while dpkg could run."""
    try:
        fd = os.open(DPKG_LOCK, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o640)
    except FileNotFoundError:
        return None
    except OSError as error:
        log(f"Can't take dpkg's lock ({error.strerror or error}); the drain waits and tries again.")
        return False
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except OSError:
        os.close(fd)
        return False


def wall(runner, message):
    log(message)
    try:
        runner(['wall', message], 10)
    except (OSError, subprocess.SubprocessError):
        pass


def shutdown_action(runner=run):
    """What the queued shutdown does, from systemd's job queue, as the drain's
    messages name it: ('Restart', 'restarts'), ('Power-off', 'powers off'),
    ('Halt', 'halts'), or a neutral pair when no target job can be read."""
    try:
        out = runner(['systemctl', 'list-jobs', '--no-legend', '--plain'], 10)
        queued = {fields[1] for fields in (line.split() for line in out.stdout.splitlines()) if len(fields) > 1}
    except (OSError, subprocess.SubprocessError):
        queued = set()
    for targets, action in ((('reboot.target', 'kexec.target', 'soft-reboot.target'), ('Restart', 'restarts')),
                            (('poweroff.target',), ('Power-off', 'powers off')),
                            (('halt.target',), ('Halt', 'halts'))):
        if queued.intersection(targets):
            return action
    return ('Shutdown', 'powers off or restarts')


def let_go_message(busy, stalled):
    """What the drain says when it lets stalled writers go. An OS install or
    slot sync marks the other slot bad shortly before it writes, and a sync marks
    it good again before its last steps. A hung RAUC can't be asked how far it
    got, so the message only says what may have happened."""
    text = (f'Shutdown stops waiting for {", ".join(busy)}: no progress for {int(stalled)} s. '
            'These writes are stopped now.')
    if {writer_identity(item) for item in busy} & {'os-install', 'ceralive-slot-sync.service'}:
        text += (' An interrupted OS install or slot sync may leave the other slot marked bad; '
                 'the next update writes it again. One stopped during its bundle check leaves that slot as it was.')
    return text


def drain(sleep=time.sleep, now=time.monotonic, runner=run):
    """ExecStop of ceralive-write-drain.service: wait for running writes while
    the system is shutting down. Only a state that says the system is up counts
    as a manual stop; an empty or unreadable answer waits like a shutdown.

    The wait is bounded by progress, not by a timer: once only cuttable writers
    are left (stall_cuttable) and none has made progress for STALL_S, the drain
    names them and returns, and systemd stops them like any other unit. A
    writer that isn't cuttable keeps the drain waiting as long as it runs; the
    power targets' JobTimeoutSec backstop is the only bound on that.

    The stall clock starts with the drain and is compared once per round, so a
    writer that stalled before the shutdown is let go at most one round plus
    the last check's unit query after STALL_S (about 611 s with RAUC hung: two
    5 s reads and the 1 s sleep). The last check before letting go reads no
    RAUC state: with the drain's fence in place no install can start writing."""
    try:
        state = runner(['systemctl', 'is-system-running'], 10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        state = ''
    if state in ('running', 'degraded', 'starting', 'initializing', 'maintenance'):
        return 0
    started, last, last_print, escalated, fenced = now(), None, None, False, False
    lease = StageLease(runner, now, shutdown=True)
    progress = Progress(runner, now, since=started)
    while True:
        unfenced = []
        if not fenced:
            # No install that hasn't started writing may begin now. Without the
            # fence the shutdown doesn't go ahead: it keeps trying, and counts
            # as a cuttable writer that never progresses.
            try:
                put_fence('shutdown', 'shutdown')
                fenced = True
            except OSError as error:
                unfenced = [f'install fence ({error.strerror or error})']
        busy = unfenced + busy_writers(runner=runner)
        if fenced and OS_STAGE_GUARD_UNIT in busy and \
                lease.due(not any(item.startswith('os-install') for item in busy)):
            lease.let_go(sleep)
            continue
        if not busy:
            if last:
                log('All writes finished; shutdown continues.')
            return 0
        waited = now() - started
        if busy != last or waited - last_print >= STATUS_S:
            log(f'Shutdown waits for: {", ".join(busy)} ({int(waited)} s)')
            last, last_print = busy, waited
        cuttable = [item for item in busy if stall_cuttable(item)]
        stalled = progress.observe(cuttable)
        if len(cuttable) == len(busy) and stalled >= STALL_S:
            # The checks above and the progress readings take time; a package
            # install that started meanwhile must not be let go. Hold dpkg's lock
            # and look again. Only while the lock is held is the dpkg probe left
            # out (it would drop that lock); without a dpkg database it is
            # probed read-only like on every other pass. A writer that first
            # shows up now has had no window of its own yet. RAUC isn't read
            # again while the fence is in place: an install that hadn't started
            # writing can't start now, and one that had is a writer seen before
            # (a read of a hung RAUC would only add 5 s to the cut). The I/O
            # counters are read once more: a sync that wrote since the round's
            # readings keeps its window.
            held = hold_dpkg_lock()
            holding = held is not None and held is not False
            again = [] if held is False else busy_writers(runner=runner, check_dpkg=not holding,
                                                          check_rauc=not fenced)
            fresh = {writer_identity(item) for item in again} - progress.seen
            if held is not False and not fresh and all(stall_cuttable(item) for item in again) \
                    and not progress.counters_moved(again):
                wall(runner, let_go_message(busy, stalled))
                if holding:
                    os.close(held)
                return 0
            if holding:
                os.close(held)
            log('A write started or moved, or dpkg\'s lock could not be taken, while the drain was about '
                'to let go; it waits.')
        if waited >= ESCALATE_S and not escalated:
            escalated = True
            action, forced = shutdown_action(runner)
            wall(runner, f'{action} is still waiting for a system write ({", ".join(busy)}). '
                 'It continues when the write finishes. An OS install or slot sync that stops making '
                 'progress is stopped after 10 minutes; a package install on the running system is '
                 f'never stopped early. At the latest 2 hours after the shutdown started the box {forced} '
                 'by force. Holding the power button until the board turns off (about 6 s on ROCK 5B+) '
                 'cuts power and may damage the update.')
        sleep(1)


# --- peer identity from the socket-bound pidfd ---------------------------------

class PeerError(Exception):
    pass


def pidfd_pid(pidfd):
    with open(f'/proc/self/fdinfo/{pidfd}') as info:
        for line in info:
            if line.startswith('Pid:'):
                return int(line.split()[1])
    raise PeerError('pidfd has no pid')


def peer_identity(conn):
    """Credentials and the socket-bound peer pidfd. There is no fallback to a
    bare PID: without SO_PEERPIDFD the caller is unverifiable."""
    pid, uid, gid = struct.unpack('3i', conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    try:
        pidfd = struct.unpack('i', conn.getsockopt(socket.SOL_SOCKET, SO_PEERPIDFD, 4))[0]
    except OSError as error:
        raise PeerError(f'no peer pidfd ({error.strerror})') from error
    if pidfd < 0:
        raise PeerError('no peer pidfd')
    return pid, uid, gid, pidfd


def read_bracketed(pidfd, name):
    """Read /proc/<pid>/<name> only while the pidfd still names that pid."""
    pid = pidfd_pid(pidfd)
    if pid <= 0:
        raise PeerError('peer exited')
    try:
        with open(f'/proc/{pid}/{name}', 'rb') as source:
            data = source.read()
    except OSError as error:
        raise PeerError(f'peer {name} unreadable') from error
    if pidfd_pid(pidfd) != pid:
        raise PeerError('peer exited')
    return pid, data


def parse_stat(data):
    text = data.decode(errors='replace')
    fields = text[text.rindex(')') + 2:].split()
    # state ppid pgrp session tty_nr tpgid
    return {'pgrp': int(fields[2]), 'session': int(fields[3]), 'tty_nr': int(fields[4]), 'tpgid': int(fields[5])}


def system_unit(pidfd):
    _, data = read_bracketed(pidfd, 'cgroup')
    for line in data.decode(errors='replace').splitlines():
        if line.startswith('0::'):
            parts = line[3:].strip('/').split('/')
            # Only a unit directly under system.slice counts; user units and
            # nested scopes never match a service name here.
            if len(parts) == 2 and parts[0] == 'system.slice':
                return parts[1]
            return None
    return None


def is_operator(uid, gid):
    if uid == 0:
        return True
    try:
        name = pwd.getpwuid(uid).pw_name
        return grp.getgrnam(OPERATOR_GROUP).gr_gid in os.getgrouplist(name, gid)
    except KeyError:
        return False


def same_mount_namespace(pid):
    # The system's namespace, not the broker's: PrivateTmp/ProtectHome give the
    # broker its own, but its /dev (and devpts instance) is still the system's.
    return os.readlink(f'/proc/{pid}/ns/mnt') == os.readlink(SYSTEM_MOUNT_NS)


def tty_path(rdev):
    major, minor = os.major(rdev), os.minor(rdev)
    if 136 <= major <= 143:
        return f'/dev/pts/{(major - 136) * 256 + minor}'
    if major == 4 and 1 <= minor <= 63:
        return f'/dev/tty{minor}'
    if major == 4 and minor >= 64:
        return f'/dev/ttyS{minor - 64}'
    return None


def check_terminal(uid, pidfd, fd=None, expected_rdev=None):
    """The caller's own foreground controlling terminal, in the system's mount
    namespace; with an opened fd, also that fd's device and owner."""
    pid, data = read_bracketed(pidfd, 'stat')
    proc = parse_stat(data)
    if proc['tty_nr'] == 0:
        raise PeerError('no controlling terminal')
    if expected_rdev is not None and proc['tty_nr'] != expected_rdev:
        raise PeerError('terminal changed')
    if proc['tpgid'] != proc['pgrp']:
        raise PeerError('not in the foreground of its terminal')
    if not same_mount_namespace(pid):
        raise PeerError('terminal in another mount namespace')
    if fd is not None:
        info = os.fstat(fd)
        if not stat.S_ISCHR(info.st_mode) or info.st_rdev != proc['tty_nr']:
            raise PeerError('terminal changed')
        # A root shell that shares the login user's terminal is refused: the
        # operator connects directly, root only from its own terminal.
        if info.st_uid != uid:
            raise PeerError('terminal owned by another account')
    if pidfd_pid(pidfd) != pid:
        raise PeerError('peer exited')
    return proc


def open_terminal(uid, pidfd):
    proc = check_terminal(uid, pidfd)
    path = tty_path(proc['tty_nr'])
    if path is None:
        raise PeerError('unsupported terminal')
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    try:
        proc = check_terminal(uid, pidfd, fd, proc['tty_nr'])
    except BaseException:
        os.close(fd)
        raise
    return fd, proc


# --- logind submission ----------------------------------------------------------

def submit_to_logind(action, runner=run):
    """('submitted'|'failed'|'uncertain', detail). Direct logind D-Bus call with
    typed error names; no manager fallback, no retry."""
    method = 'RebootWithFlags' if action == 'reboot' else 'PowerOffWithFlags'
    argv = ['dbus-send', '--system', '--print-reply', '--reply-timeout=25000',
            '--dest=org.freedesktop.login1', '/org/freedesktop/login1',
            f'org.freedesktop.login1.Manager.{method}', f'uint64:{SKIP_INHIBITORS}']
    try:
        out = runner(argv, 40)
    except subprocess.TimeoutExpired:
        return 'uncertain', 'logind did not answer'
    except OSError as error:
        return 'failed', f'dbus-send unavailable ({error.strerror})'
    if out.returncode == 0:
        return 'submitted', ''
    text = (out.stderr or '') + (out.stdout or '')
    for line in text.splitlines():
        if line.startswith('Error '):
            name, _, message = line[len('Error '):].partition(': ')
            if name.strip() in UNCERTAIN_ERRORS:
                return 'uncertain', f'{name.strip()}: {message}'.strip()
            return 'failed', f'{name.strip()}: {message}'.strip()
    return 'uncertain', (text.strip().splitlines() or ['no error name'])[-1]


# --- the broker ------------------------------------------------------------------

def write_json(path, record):
    """Replace `path` atomically. Raises unless the rename happened; after it,
    the new content is what anyone (also a restarted broker) reads."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temp = path + '.new'
    with open(temp, 'w') as out:
        json.dump(record, out)
        out.flush()
        os.fsync(out.fileno())
    os.chmod(temp, 0o644)
    os.replace(temp, path)
    try:
        directory = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except OSError as error:
        log(f'state directory not synced: {error}')


def kept_records(records, boot, now, current=None):
    """Finished requests of this boot are kept for KEEP_FINISHED_S of boot
    time; the rest always (also a record without boot time)."""
    def keep(key, value):
        if key == current or value.get('state') not in FINISHED_STATES or 'boottime' not in value:
            return True
        if value.get('boot_id') != boot:
            return False
        return now - float(value['boottime']) < KEEP_FINISHED_S
    return {key: value for key, value in records.items() if keep(key, value)}


def valid_record(record):
    """A broker record whose state can be trusted; anything else is treated as
    unreadable (lost evidence), never as idle."""
    if not isinstance(record, dict) or not isinstance(record.get('requests', {}), dict):
        return False
    # `cleared` releases a fence: only a literal true counts, anywhere.
    entries = [record, *record.get('requests', {}).values()]
    if any(not isinstance(e, dict) or ('cleared' in e and e['cleared'] is not True) for e in entries):
        return False
    state = record.get('state')
    if state not in KNOWN_STATES:
        return False
    if state == 'idle':
        return True
    if not isinstance(record.get('id'), str) or not record['id']:
        return False
    if state in ACTIVE_STATES and not record.get('cleared'):
        return record.get('action') in ('poweroff', 'reboot') or (state == 'uncertain' and record.get('action') == 'unknown')
    return True


class Request:
    def __init__(self, conn, now):
        self.conn = conn
        self.buffer = b''
        self.deadline = now + FIRST_READ_S
        self.action = None
        self.origin = None
        self.pidfd = None
        self.uid = None
        self.tty = None  # [fd, rdev, proc, answer bytes]
        self.confirmed = False  # an operator's typed word, checked on its own terminal
        self.target = None  # for a recovery: the request its prompt showed
        self.closed = False


def shutdown_outcome(bound):
    """What the shutdown does with the writers a request went ahead past."""
    if bound == PACKAGE_BOUND_S:
        return ('a package install outside the update units (a login session, boot-time recovery) is stopped '
                'with its session or unit when the shutdown starts; the shutdown still waits for the update '
                'units\' writes')
    return ('the shutdown still waits for running writes (an OS install or slot sync with no progress for 10 '
            'minutes is stopped, a package install only by the forced action 2 hours after the shutdown starts)')


class Committer(threading.Thread):
    """Fences, waits for writers and submits one committed action. Runs apart
    from the socket and terminal I/O, so slow probes never delay admission."""

    def __init__(self, broker, runner, clock, interval=1.0):
        super().__init__(daemon=True)
        self.broker, self.runner, self.clock, self.interval = broker, runner, clock, interval
        self.lease = StageLease(runner, clock, shutdown=False)
        self.locks = {}
        self.wake = threading.Event()
        self.stop_requested = False

    def take_update(self):
        self.update_lock_error = None
        if 'update' in self.locks:
            return True
        try:
            fd = os.open(UPDATE_LOCK, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o644)
        except OSError as error:
            # Waited for like a holder, so the bound applies: every unit that
            # takes this lock is ordered before the shutdown drain.
            self.update_lock_error = f'update lock ({error.strerror or error})'
            return False
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return False
        except OSError as error:
            os.close(fd)
            self.update_lock_error = f'update lock ({error.strerror or error})'
            return False
        self.locks['update'] = fd
        return True

    def update_lock_freed(self):
        """The update lock is held. When CeraUI's OS-stage guard holds it with
        no CeraUI to let go and RAUC settled (the fence is already in place), let
        go of the lease and take the lock."""
        if OS_STAGE_GUARD_UNIT not in executing_writer_units(self.runner):
            self.lease.quiet_since = None
            self.update_lock_holder = 'update lock (an update or slot sync is running)'
            return False
        self.update_lock_holder = "update lock (CeraUI's OS update stage)"
        if not self.lease.due(not rauc_busy(self.runner)):
            return False
        self.lease.let_go()
        return self.take_update()

    def take_dpkg(self):
        """One owned fd for the fcntl lock; nothing in this process opens the
        file again while it is held."""
        if 'dpkg' in self.locks:
            return True
        self.dpkg_holder = 'package-install (dpkg)'
        try:
            fd = os.open(DPKG_LOCK, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o640)
        except FileNotFoundError:
            self.locks['dpkg'] = None
            return True
        except OSError as error:
            # A read-only or failing file system: whether dpkg runs is unknown,
            # so this is waited for like dpkg (PACKAGE_BOUND_S).
            self.dpkg_holder = f'package-install (dpkg lock: {error.strerror or error})'
            return False
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            os.close(fd)
            if error.errno not in (errno.EACCES, errno.EAGAIN):
                self.dpkg_holder = f'package-install (dpkg lock: {error.strerror or error})'
            return False
        self.locks['dpkg'] = fd
        return True

    def release(self, *names):
        for name in names or list(self.locks):
            fd = self.locks.pop(name, None)
            if fd is not None:
                os.close(fd)

    def step(self):
        broker = self.broker
        with broker.lock:
            c = broker.committed
            if c and c['stage'] == 'failing':
                return broker.fail(c['failure'])  # not recorded yet: try again
            if c and c['stage'] in ('recovered', 'uncertain'):
                pass
            elif not c or c['stage'] not in ('fence', 'drain'):
                return False
        if c['stage'] in ('recovered', 'uncertain'):
            return self.hold_unknown(c)
        waiting = []
        if c['stage'] == 'fence':
            try:
                put_fence('broker', c['id'])
            except OSError as error:
                # Waited for like a writer (retried every step), so the bound
                # below applies: the drain writes its own fence at shutdown.
                waiting.append(f'install fence ({error.strerror or error})')
            else:
                with broker.lock:
                    if broker.committed is c:
                        c['stage'] = 'drain'
        bound = ADMISSION_BOUND_S
        upstream = bool(waiting)  # no locks are taken before the fence is in place
        if not upstream and not self.take_update() and (self.update_lock_error or not self.update_lock_freed()):
            waiting.append(self.update_lock_error or self.update_lock_holder)
            upstream = True
        if upstream:
            # dpkg's lock isn't the broker's yet, so it is only looked at: a
            # package install outside the writer units keeps the package bound.
            outside = dpkg_held_outside_writer_units()
            if outside:
                waiting += outside
                bound = PACKAGE_BOUND_S
        elif not self.take_dpkg():
            waiting.append(self.dpkg_holder)
            bound = PACKAGE_BOUND_S
        else:
            # The broker holds dpkg's lock, so dpkg isn't probed (probing would
            # open the lock file and drop that lock).
            waiting = busy_writers(runner=self.runner, check_dpkg=False)
        went_ahead = {}
        with broker.lock:
            if broker.committed is not c:
                return False
            waited = self.clock() - c['since']
            if waiting:
                detail = ', '.join(waiting)
                if waited < bound:
                    if c.get('detail') != detail:
                        # Kept as told only once recorded: a failed write is
                        # tried again on the next step, and then notifies.
                        if broker.publish('waiting', detail=detail, waited=int(waited)):
                            c['detail'], c['refreshed'] = detail, waited
                    elif waited - c.get('refreshed', waited) >= WAITED_REFRESH_S:
                        # The same wait, recorded again so `waited` stays current
                        # for a reader; clients were told WAITING already.
                        broker.publish('waiting', notify=False, quiet=True, detail=detail, waited=int(waited))
                        c['refreshed'] = waited
                    return False
                # The bound: go on to logind anyway. The shutdown drain waits
                # for these writers and cuts only a stalled inactive-slot write.
                went_ahead = {'went_ahead': detail, 'waited': int(waited),
                              'detail': f'went ahead after {int(waited)} s waiting for {detail}; '
                                        + shutdown_outcome(bound)}
            # Durable before logind is asked: a restart after the call must find
            # "submitting" (reported uncertain, never resubmitted).
            c['stage'] = 'submitting'
            if not broker.publish('submitting', **went_ahead):
                if went_ahead or waited >= ADMISSION_BOUND_S:
                    # Never submitted unrecorded (a restart must find it), and
                    # never waited on past the bound: a definite failure.
                    self.release()
                    drop_fence('broker')
                    reason = f' for {went_ahead["went_ahead"]}' if went_ahead else ''
                    broker.fail(f'not submitted: the submission could not be recorded after waiting '
                                f'{int(waited)} s{reason}', mark=True)
                    return True
                c['stage'] = 'drain'
                log('could not record the submission; not submitting yet')
                return False
        outcome, detail = submit_to_logind(c['action'], self.runner)
        with broker.lock:
            if outcome == 'submitted':
                c['stage'] = 'submitted'
                # The shutdown transaction is queued; new units can no longer
                # start. dpkg's lock goes so the shutdown drain doesn't wait on us.
                self.release('dpkg')
                broker.publish('submitted', **went_ahead)
            elif outcome == 'uncertain':
                c['stage'] = 'uncertain'
                broker.publish('uncertain', detail=detail + '; not retried')
            else:
                self.release()
                drop_fence('broker')
                broker.fail(detail)
        if went_ahead and outcome == 'submitted':
            outcome_text = shutdown_outcome(bound)
            wall(self.runner, f'The {c["action"]} request {c["id"]} waited {went_ahead["waited"] // 60} minutes for '
                 f'{went_ahead["went_ahead"]} and went ahead. {outcome_text[0].upper()}{outcome_text[1:]}.')
        return True

    def hold_unknown(self, c):
        """A request whose outcome is unknown (no answer from logind, or its
        record lost): it may have reached logind, and nothing observable proves
        it won't still act. It keeps the install fence and the update lock
        (restored and retried with backoff until both hold) until the box
        restarts or an operator clears it with a typed `recover`."""
        broker = self.broker
        now = self.clock()
        if now >= c.get('retry_at', 0):
            missing = []
            if read_fence('broker') != c['id']:
                try:
                    put_fence('broker', c['id'])
                except OSError as error:
                    missing.append(f'install fence ({error.strerror or error})')
            if not self.take_update():
                missing.append('update lock (an update holds it)')
            with broker.lock:
                c['missing'] = missing
                c['backoff'] = min(RETRY_MAX_S, c.get('backoff', RETRY_MIN_S / 2) * 2) if missing else RETRY_MIN_S / 2
                c['retry_at'] = now + (c['backoff'] if missing else RETRY_MAX_S)
            if missing:
                log(f'request {c["id"]}: still restoring {", ".join(missing)}')
        with broker.lock:
            request = c.get('recovering')
        if request is None:
            return False
        seen = shutdown_in_flight(self.runner)
        with broker.lock:
            if c.get('recovering') is not request:
                return False
            c['recovering'] = None
            if broker.committed is not c:
                broker.answer(request, 'REFUSED the uncertain request changed; run --recover again')
                return False
            if seen:
                broker.answer(request, f'REFUSED a shutdown may be in flight ({", ".join(seen)}); not cleared')
                return False
            detail = f'{c.get("why", "outcome unknown")}; cleared by an operator, not resubmitted'
            if not broker.publish('uncertain', detail=detail, replace_unreadable=True, cleared=True):
                broker.answer(request, 'REFUSED could not record the recovery; not cleared')
                return False
            broker.state_unreadable = False
            broker.committed = None
            self.release()
            drop_fence('broker')
            log(f'request {c["id"]} cleared by an operator (uid {request.uid})')
            broker.answer(request, f'RECOVERED {c["id"]}')
        return True

    def run(self):
        while not self.stop_requested:
            try:
                self.step()
            except Exception as error:  # keep the fence; report and retry later
                log(f'commit step failed: {error!r}')
            self.wake.wait(self.interval)
            self.wake.clear()


class Broker:
    def __init__(self, listener, sel=None, runner=run, clock=boot_clock, start_committer=True):
        self.listener = listener
        self.sel = sel or selectors.DefaultSelector()
        self.runner = runner
        self.clock = clock
        self.lock = threading.RLock()
        self.requests = {}
        self.prompts = {}  # tty rdev -> Request
        self.committed = None
        self.records = {}  # what state.json holds under "requests"
        self.state_unreadable = False  # never written over until resolved
        self.waiters = []
        self.outbox = queue.Queue()
        self.wake_r, self.wake_w = os.pipe()
        os.set_blocking(self.wake_r, False)
        os.set_blocking(self.wake_w, False)
        listener.setblocking(False)
        self.sel.register(listener, selectors.EVENT_READ, ('accept', None))
        self.sel.register(self.wake_r, selectors.EVENT_READ, ('wake', None))
        self.committer = Committer(self, runner, clock)
        self.recover()
        if start_committer:
            self.committer.start()

    @property
    def locks(self):
        return self.committer.locks

    def release(self):
        self.committer.release()

    # state published for CeraUI, the button light and operators
    def publish(self, state, request=None, notify=True, replace_unreadable=False, quiet=False, **extra):
        """The one writer of the broker's record (call with the lock held): the
        new state of `request` (default: the committed one) becomes the latest
        and its entry under "requests", in one atomic replacement of
        state.json. Nothing in memory changes unless that write happened, so
        what a client is told and what a restarted broker reads agree. Returns
        False when it couldn't be recorded."""
        if self.state_unreadable and not replace_unreadable:
            log(f'state not recorded ({state}): the earlier record was unreadable and is kept')
            return False
        request = request if request is not None else self.committed
        boot, uptime = boot_id(), boot_clock()
        record = {'state': state, 'time': int(time.time()), 'boot_id': boot, 'boottime': int(uptime)}
        if request:
            record.update({k: request[k] for k in ('id', 'action', 'origin', 'admitted') if k in request})
        record.update(extra)
        records = dict(self.records)
        if record.get('id'):
            records[record['id']] = record
        records = kept_records(records, boot, uptime, record.get('id'))
        try:
            write_json(STATE_FILE, dict(record, requests=records))
        except OSError as error:
            log(f'state not recorded ({state}): {error}')
            return False
        self.records = records
        if notify:
            self.notify(state, extra.get('detail'))
        if not quiet:
            log(f'state {record}')
        return True

    def notify(self, state, detail=None):
        line = state.upper() + (' ' + detail if detail else '')
        for request in list(self.waiters):
            self.outbox.put((request, line))
        self.poke()

    def recover(self):
        """A restarted broker never forgets an admitted request: one not yet
        submitted keeps waiting; one that may have reached logind is reported
        uncertain, keeps its fence and is not submitted again."""
        fence = read_fence('broker')
        try:
            with open(STATE_FILE) as source:
                record = json.load(source)
        except FileNotFoundError:
            record = {'state': 'idle'}  # no record at all; a fence below still counts
        except (OSError, ValueError):
            record = None
        if not valid_record(record):
            # Never written over: it may hold a request that reached logind.
            self.state_unreadable = True
            known = record.get('id') if isinstance(record, dict) and isinstance(record.get('id'), str) else None
            return self.recover_unknown(fence or known or 'unknown', "the broker's record is unreadable")
        requests = record.get('requests')
        if isinstance(requests, dict):
            self.records = {k: v for k, v in requests.items() if isinstance(v, dict)}
        state = record.get('state')
        if state in ACTIVE_STATES and not record.get('cleared') and record.get('action') == 'unknown':
            return self.recover_unknown(record['id'], record.get('why') or "an earlier request's outcome is unknown")
        if state in ACTIVE_STATES and not record.get('cleared'):
            self.committed = {'id': record['id'], 'action': record['action'], 'origin': record.get('origin', 'unknown'),
                              'since': self.clock()}
            admitted = record.get('admitted')
            if record.get('boot_id') == boot_id() and isinstance(admitted, (int, float)) and \
                    not isinstance(admitted, bool) and math.isfinite(admitted):
                # The bound counts from the admission, not from this restart:
                # a broker that keeps restarting must not wait forever.
                self.committed['admitted'] = admitted
                self.committed['since'] -= max(0.0, boot_clock() - admitted)
            else:
                # Counted from now, and recorded, so the next restart keeps it.
                self.committed['admitted'] = round(boot_clock(), 3)
            if state in ('admitted', 'waiting', 'stuck') and failure_marked(record['id']):
                # Its failure was told before this restart and couldn't be recorded.
                self.committed['marked'] = True
                self.fail('not submitted: the submission could not be recorded at its bound '
                          '(failure recorded after a broker restart)')
            elif state in ('admitted', 'waiting', 'stuck'):
                self.committed['stage'] = 'fence'
                self.publish('waiting', detail='resumed after a broker restart',
                             waited=int(max(0.0, self.clock() - self.committed['since'])))
            else:
                self.committed['stage'] = 'uncertain'
                try:
                    put_fence('broker', record['id'])
                except OSError as error:
                    log(f'install fence not restored: {error}')
                self.committer.take_update()
                self.publish('uncertain', detail='the broker restarted after submitting; not resubmitted')
            return
        if fence is not None and not self.settled(fence):
            # The fence is written after admission: a request got this far, and
            # its record is gone.
            return self.recover_unknown(fence, 'an install fence survived without its record')
        drop_fence('broker')
        self.publish('idle')

    def recover_unknown(self, request_id, why):
        """Evidence of a request without its record: it may have reached logind.
        Keep the fence and the update lock (hold_unknown restores and retries
        them), report uncertain where the record can be written, and admit
        nothing until a reboot or an operator's typed recovery."""
        self.committed = {'id': request_id, 'action': 'unknown', 'origin': 'unknown', 'since': self.clock(),
                          'stage': 'recovered', 'why': why, 'missing': [], 'retry_at': 0}
        self.publish('uncertain', why=why, detail=f'{why}; held until the box restarts or an operator recovers it')
        self.committer.hold_unknown(self.committed)

    def settled(self, request_id):
        """The fence of this request may go: its record says it failed, or an
        operator's recovery of exactly this request was recorded."""
        record = self.records.get(request_id) or {}
        if record.get('id') != request_id:
            return False
        return record.get('state') == 'failed' or (record.get('state') == 'uncertain' and record.get('cleared') is True)

    def answer(self, request, line):
        """A final line for one client, delivered by the I/O thread."""
        self.outbox.put((request, line))
        self.outbox.put((request, None))
        self.poke()

    def unknown_reason(self, c):
        missing = f'; still restoring {", ".join(c["missing"])}' if c.get('missing') else ''
        return (f"an earlier power request's outcome is unknown ({c.get('why', 'no answer from the system')}); a "
                'shutdown may still be in flight. Nothing new is taken until an operator runs '
                '`ceralive-poweroff --recover` at a terminal, or the box restarts: root `systemctl poweroff` or '
                '`systemctl reboot`, the power key once the button daemon has stopped, or holding the button until '
                f'the power cuts{missing}')

    def fail(self, detail, mark=False):
        """A definite failure. The request is let go only once its failure is
        recorded under its id; until then it stays (stage `failing`, retried by
        the committer) and no newer request can replace it. With `mark`, the
        failure of a request whose record still says waiting is also marked
        (failure_mark) before anyone is told; a mark that can't be made is
        tried again with each retry, and while neither the mark nor the record
        exists, clients are told the outcome is uncertain, since a broker
        restart would resume the request."""
        failed = self.committed
        failed['stage'], failed['failure'] = 'failing', detail
        if mark or failed.get('marked') is False:
            try:
                os.close(os.open(failure_mark(failed['id']), os.O_WRONLY | os.O_CREAT | os.O_CLOEXEC, 0o600))
                failed['marked'] = True
            except OSError as error:
                failed['marked'] = False
                log(f'could not mark the failure of {failed["id"]}: {error}')
        if not self.publish('failed', notify=False, detail=detail):
            if not failed.get('told'):
                # Whoever waits learns the outcome now, not only once it is written.
                failed['told'] = True
                if failed.get('marked') is False:
                    # Nothing durable says it failed: a restart would resume it.
                    self.notify('uncertain', f'{detail} (neither the failure nor a mark could be recorded; '
                                             'a broker restart would resume the request)')
                else:
                    self.notify('failed', f'{detail} (not recorded yet; the broker keeps this request until it is)')
                for request in list(self.waiters):
                    self.outbox.put((request, None))
                self.poke()
            return False
        if failed.get('marked'):
            try:
                os.unlink(failure_mark(failed['id']))
            except OSError:
                pass
        self.committed = None
        self.notify('failed', detail)
        for request in list(self.waiters):
            self.outbox.put((request, None))
        self.poke()
        return True

    def poke(self):
        try:
            os.write(self.wake_w, b'.')
        except OSError:
            pass

    def send(self, request, line):
        if request.closed:
            return
        try:
            request.conn.send((line + '\n').encode())
        except OSError:
            self.close(request)

    def close(self, request):
        if request.closed:
            return
        request.closed = True
        if request in self.waiters:
            self.waiters.remove(request)
        self.close_tty(request)
        for fileobj in (request.conn, request.pidfd):
            if fileobj is None:
                continue
            try:
                self.sel.unregister(fileobj)
            except (KeyError, ValueError):
                pass
        if request.pidfd is not None:
            os.close(request.pidfd)
            request.pidfd = None
        self.requests.pop(request.conn, None)
        request.conn.close()

    def close_tty(self, request):
        if not request.tty:
            return
        fd, rdev = request.tty[0], request.tty[1]
        if self.prompts.get(rdev) is request:
            self.prompts.pop(rdev, None)
        try:
            self.sel.unregister(fd)
        except (KeyError, ValueError):
            pass
        os.close(fd)
        request.tty = None

    def refuse(self, request, reason):
        log(f'refused {request.action or "request"} from uid {request.uid}: {reason}')
        self.send(request, f'REFUSED {reason}')
        self.close(request)

    def service_peer(self, conn):
        try:
            _, uid, _, pidfd = peer_identity(conn)
        except (PeerError, OSError):
            return False
        try:
            return uid == 0 and system_unit(pidfd) in (BUTTON_UNIT, CERAUI_UNIT)
        except (PeerError, OSError):
            return False
        finally:
            os.close(pidfd)

    def accept(self):
        try:
            conn, _ = self.listener.accept()
        except BlockingIOError:
            return
        if len(self.requests) >= MAX_CONNECTIONS and not self.service_peer(conn):
            # Operators flooding the socket can't take the button's capacity.
            conn.close()
            return
        conn.setblocking(False)
        request = Request(conn, self.clock())
        self.requests[conn] = request
        self.sel.register(conn, selectors.EVENT_READ, ('client', request))

    def on_client(self, request):
        try:
            data = request.conn.recv(64)
        except OSError:
            data = b''
        if not data:
            # A client that leaves after commit does not cancel the action.
            self.close(request)
            return
        if request.action:
            return  # nothing else is read after the request line
        request.buffer += data
        if len(request.buffer) > 32:
            return self.refuse(request, 'bad request')
        if b'\n' not in request.buffer:
            return
        line = request.buffer.split(b'\n', 1)[0].decode(errors='replace').strip()
        if line not in ACTIONS:
            return self.refuse(request, 'bad request')
        request.action = ACTIONS[line]
        self.admit(request)

    def admit(self, request):
        try:
            _pid, uid, gid, pidfd = peer_identity(request.conn)
            request.pidfd, request.uid = pidfd, uid
            self.sel.register(pidfd, selectors.EVENT_READ, ('peer-exit', request))
            unit = system_unit(pidfd)
        except (PeerError, OSError) as error:
            return self.refuse(request, f'unverifiable caller: {error}')
        if request.action == 'recover':
            return self.admit_recovery(request, uid, gid, unit)
        if uid == 0 and unit == BUTTON_UNIT:
            if request.action != 'poweroff':
                return self.refuse(request, 'the button may only power off')
            request.origin = 'button'
            return self.commit(request)
        if uid == 0 and unit == CERAUI_UNIT:
            request.origin = 'ceraui'
            return self.commit(request)
        if not is_operator(uid, gid):
            return self.refuse(request, 'not an operator')
        with self.lock:
            # Looked up and joined under one lock. Joining only follows a request
            # already admitted; it never creates one.
            if self.committed is not None:
                return self.join_committed(request)
        what = 'power off' if request.action == 'poweroff' else 'restart'
        self.prompt(request, pidfd, f'This will {what} the box. A stream or carried connection ends; a running '
                                    'update finishes first.')

    def admit_recovery(self, request, uid, gid, unit):
        """`ceralive-poweroff --recover`: an operator at their own terminal clears
        a request whose outcome is unknown, after typing `recover`."""
        if unit in (BUTTON_UNIT, CERAUI_UNIT) or not is_operator(uid, gid):
            return self.refuse(request, 'recovery needs an operator at their own terminal')
        with self.lock:
            c = self.committed
            if not c or c['stage'] not in ('recovered', 'uncertain'):
                return self.refuse(request, 'nothing to recover')
            if c.get('recovering'):
                return self.refuse(request, f'a recovery of {c["id"]} is already being checked; wait for its answer')
            request.target = c  # the confirmation clears exactly this request
            why = c.get('why', 'no answer from the system')
        self.prompt(request, request.pidfd,
                    f"The outcome of power request {c['id']} ({c['action']}) is unknown ({why}). A shutdown may "
                    'still be in flight. Clearing it lets updates and new power requests go ahead; it is not '
                    'resubmitted.')

    def prompt(self, request, pidfd, text):
        if len(self.prompts) >= MAX_PROMPTS:
            return self.refuse(request, 'too many confirmations pending')
        try:
            fd, proc = open_terminal(request.uid, pidfd)
        except (PeerError, OSError) as error:
            return self.refuse(request, f'needs your own terminal ({error})')
        rdev = proc['tty_nr']
        request.tty = [fd, rdev, proc, b'']
        if rdev in self.prompts:
            return self.refuse(request, 'a confirmation is already pending on this terminal')
        self.prompts[rdev] = request
        request.origin = 'terminal'
        request.deadline = self.clock() + PROMPT_S
        prompt = f'\r\n{text}\r\nType {request.action} and press Enter within {PROMPT_S} s: '
        try:
            termios.tcflush(fd, termios.TCIFLUSH)  # input typed before the prompt never counts
            os.write(fd, prompt.encode())
        except (termios.error, OSError):
            return self.refuse(request, 'terminal not usable')
        self.sel.register(fd, selectors.EVENT_READ, ('tty', request))

    def on_tty(self, request):
        if self.clock() >= request.deadline:
            return self.refuse(request, 'timed out')
        fd, rdev, proc, answer = request.tty
        try:
            data = os.read(fd, 64)
        except BlockingIOError:
            return
        except OSError:
            return self.refuse(request, 'terminal closed')
        if not data:
            return self.refuse(request, 'terminal closed')
        answer += data
        if len(answer) > 64:
            return self.refuse(request, 'answer too long')
        request.tty[3] = answer
        if b'\n' not in answer and b'\r' not in answer:
            return
        typed = answer.replace(b'\r', b'\n').split(b'\n', 1)[0].decode(errors='replace').strip()
        try:
            # The peer, its foreground group, namespace and the opened terminal,
            # once more, right before committing.
            now = check_terminal(request.uid, request.pidfd, fd, rdev)
            if now['pgrp'] != proc['pgrp'] or now['session'] != proc['session']:
                raise PeerError('terminal or foreground changed')
        except (PeerError, OSError) as error:
            return self.refuse(request, f'not confirmed ({error})')
        if typed != request.action:
            return self.refuse(request, 'not confirmed')
        self.close_tty(request)
        request.confirmed = True
        if request.action == 'recover':
            return self.confirm_recovery(request)
        self.commit(request)

    def confirm_recovery(self, request):
        """The committer checks that no shutdown is visibly under way, then
        clears the request and answers."""
        with self.lock:
            c = self.committed
            if c is None or c is not getattr(request, 'target', None) or c['stage'] not in ('recovered', 'uncertain'):
                return self.refuse(request, 'the uncertain request changed; run --recover again')
            if c.get('recovering'):
                return self.refuse(request, f'a recovery of {c["id"]} is already being checked; wait for its answer')
            c['recovering'] = request
            request.deadline = self.clock() + 120
            self.waiters.append(request)  # answered by the committer
        self.committer.wake.set()

    def join_committed(self, request):
        """Follow the pending request, or refuse. Never creates one."""
        with self.lock:
            c = self.committed
            if c is None:
                return self.refuse(request, 'nothing pending to join')
            if c['stage'] == 'failing':
                return self.refuse(request, f'the last request was refused by logind ({c["failure"]}) and could not be '
                                            'recorded yet; nothing is submitted until it is')
            if c['stage'] in ('recovered', 'uncertain'):
                return self.refuse(request, self.unknown_reason(c))
            if c['action'] != request.action:
                return self.refuse(request, f'{c["action"]} already pending')
            self.send(request, f'PENDING {c["action"]} {c["id"]}')
            self.waiters.append(request)

    def commit(self, request):
        """Create the request: only for a service origin or an operator whose
        typed word was checked on their own terminal."""
        if request.origin not in ('button', 'ceraui') and not request.confirmed:
            return self.refuse(request, 'not confirmed')
        with self.lock:
            if self.committed:
                return self.join_committed(request)
            # `admitted` (boot time) lets a restarted broker keep the bound.
            c = {'id': uuid.uuid4().hex[:12], 'action': request.action, 'origin': request.origin,
                 'since': self.clock(), 'admitted': round(boot_clock(), 3), 'stage': 'fence'}
            # Recorded (one atomic write) before it exists here or is acknowledged.
            if not self.publish('admitted', request=c, detail=f'{request.action} {c["id"]}'):
                return self.refuse(request, 'could not record the request')
            self.committed = c
            log(f'admitted {request.action} from {request.origin} (uid {request.uid}) as {c["id"]}')
            self.waiters.append(request)
            self.outbox.put((request, f'ADMITTED {request.action} {self.committed["id"]}'))
            self.poke()
        self.committer.wake.set()

    def deliver(self):
        try:
            while os.read(self.wake_r, 4096):
                pass
        except BlockingIOError:
            pass
        while True:
            try:
                request, line = self.outbox.get_nowait()
            except queue.Empty:
                return
            if line is None:
                self.close(request)
            else:
                self.send(request, line)

    def tick(self):
        now = self.clock()
        for request in list(self.requests.values()):
            if not request.closed and request not in self.waiters and now >= request.deadline:
                self.refuse(request, 'timed out')

    def step(self, timeout=1.0):
        for key, _ in self.sel.select(timeout):
            kind, request = key.data
            if kind == 'accept':
                self.accept()
            elif kind == 'wake':
                self.deliver()
            elif request.closed:
                continue
            elif kind == 'client':
                self.on_client(request)
            elif kind == 'tty':
                self.on_tty(request)
            elif kind == 'peer-exit':
                if request.tty:
                    self.refuse(request, 'caller exited')
                else:
                    try:
                        self.sel.unregister(request.pidfd)
                    except (KeyError, ValueError):
                        pass
        self.deliver()
        self.tick()


def listener_from_systemd():
    if os.environ.get('LISTEN_PID') == str(os.getpid()) and os.environ.get('LISTEN_FDS') == '1':
        return socket.socket(fileno=3)
    raise SystemExit('ceralive-power-broker must be started by its socket unit')


def main(argv):
    if argv[1:] == ['drain']:
        return drain()
    if argv[1:]:
        print('usage: ceralive-power-broker [drain]', file=sys.stderr)
        return 64
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    broker = Broker(listener_from_systemd())
    while True:
        broker.step()


if __name__ == '__main__':
    sys.exit(main(sys.argv))

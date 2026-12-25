#!/usr/bin/python3
"""Recover a failed A/B trial even if the data partition never came up."""

import configparser
import fcntl
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess
from types import SimpleNamespace
import uuid

BOOT = Path('/boot')
CONFIG = Path('/etc/rauc/system.conf')
CMDLINE = Path('/proc/cmdline')
VERSION = Path('/etc/ceralive/os-release-version')
CONFIRMED = Path('/etc/ceralive/boot-confirmed')
STREAM = Path('/run/ceralive/streaming')
LOGIN = ['org.freedesktop.login1', '/org/freedesktop/login1', 'org.freedesktop.login1.Manager']


def read(*args):
    return subprocess.check_output(args, text=True, timeout=10).strip()


def present(path):
    try:
        path.lstat()
        return True
    except FileNotFoundError:
        return False


def trial():
    # Only the bundle gets the neutral filesystem UUID (lib/disk/slot-image.sh).
    # A fresh card spends attempts too, but is never a trial upgrade.
    config = configparser.ConfigParser(interpolation=None)
    with CONFIG.open() as source:
        config.read_file(source)
    seed = config['system']['compatible'] + '-rootfs'
    expected = uuid.UUID(bytes=hashlib.sha256(seed.encode()).digest()[:16])
    if read('findmnt', '-nro', 'UUID', '-M', '/') != str(expected):
        return False
    if read('findmnt', '-nro', 'FSTYPE', '-M', str(BOOT)) != 'vfat':
        return False
    slots = [token.split('=', 1)[1] for token in CMDLINE.read_text().split()
             if token.startswith(('cera_slot=', 'rauc.slot='))]
    if not slots or slots[0] not in ('A', 'B') or len(set(slots)) != 1:
        return False
    slot = slots[0]
    other = 'B' if slot == 'A' else 'A'
    # dump rejects a corrupt checksum. Reject the adapter's missing-file
    # defaults too. An exhausted trial still needs the final reboot.
    if not present(BOOT / 'boot_state.txt'):
        return False
    state = dict(line.split('=', 1) for line in read('ceralive-boot-state', 'dump').splitlines())
    # A late confirmation error may already have restored all three tries.
    # Require the adapter's actual state file and an independent failure.
    return (state['STATE_FILE'] == str(BOOT / 'boot_state.txt')
            and state['BOOT_ORDER'] == f'{slot} {other}'
            and state[f'BOOT_{slot}_LEFT'] in ('3', '2', '1', '0')
            and state[f'BOOT_{other}_LEFT'] in ('3', '2', '1'))


def failed(unit_state):
    health = unit_state('ceralive-healthcheck.service')
    mark = unit_state('ceralive-mark-good.service')
    if mark not in ('failed', 'inactive') or health not in ('failed', 'inactive', 'active'):
        return False
    if 'failed' in (health, mark):
        return True
    # Without data the units can both be skipped by dependency failure.
    if health != 'inactive':
        return False
    ready = unit_state('ceralive-data-ready.service')
    return ready == 'failed' or (ready == 'inactive' and unit_state('data.mount') == 'failed')


def reserve(version, boot):
    # Never reset the count on a new boot, a slot change or mark-good.
    # An interrupted write costs a try. A corrupt record stops recovery.
    for index in range(3):
        path = BOOT / f'trial-{version}-{index}'
        try:
            with path.open('x') as out:
                out.write(boot + '\n')
                out.flush()
                os.fsync(out.fileno())
        except FileExistsError:
            previous = path.read_text().strip()
            if str(uuid.UUID(previous)) != previous or previous == boot:
                return False
            continue
        directory = os.open(BOOT, os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
        return True
    return False


def recover(power):
    if present(CONFIRMED) or not failed(power.unit_state) or not trial():
        return
    version = VERSION.read_text().strip()
    if not re.fullmatch(r'[0-9]{4}\.[0-9]+\.[0-9]+', version):
        return
    boot = str(uuid.UUID(power.boot_id()))
    # Fence incoming RAUC installs before looking for existing writers.
    # Hold the same locks as the shutdown path until logind replies.
    with open(power.UPDATE_LOCK, 'a') as update, open(power.ACTIVATION_LOCK, 'a') as activation:
        for lock in (update, activation):
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        dpkg = power.hold_dpkg_lock()
        if dpkg is None or dpkg is False:
            return
        try:
            power.put_fence('trial', boot)
            if power.shutdown_in_flight() or power.rauc_busy() or power.executing_writer_units():
                return
            if present(STREAM) or present(CONFIRMED) or not failed(power.unit_state) or not trial():
                return
            # The encoder and phone traffic both own shutdown inhibitors.
            # A late owner also wins at logind. Never bypass it or fall back
            # to a direct manager reboot if logind cannot answer.
            blocked = read('busctl', 'get-property', *LOGIN, 'BlockInhibited')
            if not re.fullmatch(r's "[a-z:-]*"', blocked) or 'shutdown' in blocked:
                return
            if reserve(version, boot):
                print(f'Retrying unconfirmed system {version}', flush=True)
                read('busctl', 'call', *LOGIN, 'RebootWithFlags', 't', '0')
        finally:
            os.close(dpkg)
            power.drop_fence('trial')


if __name__ == '__main__':
    broker = runpy.run_path('/usr/libexec/ceralive/ceralive-power-broker')
    try:
        recover(SimpleNamespace(**broker))
    except (OSError, ValueError, KeyError, configparser.Error, subprocess.SubprocessError) as error:
        print(f'Trial restart deferred: {error}')

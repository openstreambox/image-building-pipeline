"""Run the trial timer against the real slot adapter and recorded power requests."""

import hashlib
import importlib.util
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import uuid

MKOSI = Path(__file__).resolve().parents[1] / 'mkosi'
SPEC = importlib.util.spec_from_file_location('retry', MKOSI / 'runtime/ceralive-trial-retry.py')
retry = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(retry)


class Trial(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        retry.BOOT = root
        retry.CONFIG = root / 'system.conf'
        retry.CMDLINE = root / 'cmdline'
        retry.VERSION = root / 'os-release-version'
        retry.CONFIRMED = root / 'confirmed'
        retry.STREAM = root / 'stream'
        self.state = root / 'boot_state.txt'
        self.env = dict(os.environ, CERALIVE_BOOT_STATE_FILE=str(self.state))
        self.adapter('init')
        self.adapter('set-primary', 'B')
        self.assertEqual(self.adapter('boot-select'), 'B rootfs_b')
        (root / 'cmdline').write_text('cera_slot=B rauc.slot=B')
        (root / 'system.conf').write_text('[system]\ncompatible=fixture\n')
        (root / 'os-release-version').write_text('2026.1.5\n')
        self.root_id = str(uuid.UUID(hashlib.sha256(b'fixture-rootfs').hexdigest()[:32]))
        self.inhibited = 's ""'
        self.requests = []
        self.units = {'ceralive-healthcheck.service': 'failed', 'ceralive-mark-good.service': 'inactive'}
        self.power = SimpleNamespace(
            unit_state=self.units.get, boot_id=Mock(return_value=str(uuid.uuid4())),
            UPDATE_LOCK=root / 'update', ACTIVATION_LOCK=root / 'activation',
            hold_dpkg_lock=lambda: os.open(root / 'dpkg', os.O_CREAT | os.O_RDWR, 0o600),
            put_fence=Mock(), drop_fence=Mock(), shutdown_in_flight=Mock(return_value=[]),
            rauc_busy=Mock(return_value=''), executing_writer_units=Mock(return_value=[]))
        reader = patch.object(retry, 'read', self.read)
        reader.start()
        self.addCleanup(reader.stop)

    def adapter(self, *args):
        return subprocess.check_output(['bash', MKOSI / 'platform/boot/ceralive-boot-state.sh', *args],
                                       env=self.env, text=True).strip()

    def read(self, *args):
        if args == ('ceralive-boot-state', 'dump'):
            return self.adapter('dump')
        if args[:2] == ('findmnt', '-nro'):
            return self.root_id if args[2] == 'UUID' else 'vfat'
        if args == ('busctl', 'get-property', *retry.LOGIN, 'BlockInhibited'):
            return self.inhibited
        self.assertEqual(args, ('busctl', 'call', *retry.LOGIN, 'RebootWithFlags', 't', '0'))
        self.requests.append(self.power.boot_id())

    def test_trial_retries_once_per_boot_until_fallback(self):
        for i in range(3):
            self.power.boot_id.return_value = str(uuid.uuid4())
            retry.recover(self.power)
            retry.recover(self.power)
            self.assertEqual(len(self.requests), i + 1)
            self.assertEqual(self.adapter('boot-select'), 'B rootfs_b' if i < 2 else 'A rootfs_a')

    def test_counter_survives_replenished_attempts_without_data(self):
        self.units.update({'ceralive-healthcheck.service': 'inactive', 'ceralive-data-ready.service': 'failed'})
        for i in range(5):
            self.power.boot_id.return_value = str(uuid.uuid4())
            retry.recover(self.power)
            self.assertEqual(len(self.requests), min(i + 1, 3))
            self.adapter('mark-good', 'B')
            self.adapter('boot-select')

    def test_late_confirmation_failure_with_full_budget_is_bounded(self):
        self.units.update({'ceralive-healthcheck.service': 'active', 'ceralive-mark-good.service': 'failed'})
        self.adapter('mark-good', 'B')
        for _ in range(4):
            self.power.boot_id.return_value = str(uuid.uuid4())
            retry.recover(self.power)
        self.assertEqual(len(self.requests), 3)

    def test_both_units_skipped_needs_evidence_of_a_data_failure(self):
        self.units.update({'ceralive-healthcheck.service': 'inactive', 'ceralive-data-ready.service': 'inactive'})
        retry.recover(self.power)
        self.assertEqual(self.requests, [])
        self.units['data.mount'] = 'failed'
        retry.recover(self.power)
        self.assertEqual(len(self.requests), 1)

    def test_confirmed_or_checking(self):
        for state in ('active', 'activating', 'unknown'):
            self.units['ceralive-mark-good.service'] = state
            retry.recover(self.power)
        self.units['ceralive-mark-good.service'] = 'failed'
        retry.CONFIRMED.touch()
        retry.recover(self.power)
        self.assertEqual(self.requests, [])

    def test_busy_or_unreadable_does_not_consume_a_try(self):
        retry.STREAM.touch()
        retry.recover(self.power)
        retry.STREAM.unlink()
        for blocker in ('s "sleep:shutdown"', '', 'unknown'):
            self.inhibited = blocker
            retry.recover(self.power)
        self.inhibited = 's ""'
        for check in (self.power.rauc_busy, self.power.executing_writer_units, self.power.shutdown_in_flight):
            check.return_value = ['busy']
            retry.recover(self.power)
            check.return_value = []
        self.assertEqual(self.requests, [])
        self.assertFalse(list(retry.BOOT.glob('trial-*')))
        self.assertEqual(self.power.put_fence.call_count, self.power.drop_fence.call_count)
        retry.recover(self.power)
        self.assertEqual(len(self.requests), 1)

    def test_no_retry_with_a_corrupt_counter_or_inconsistent_slot_names(self):
        retry.CMDLINE.write_text('rauc.slot=A cera_slot=B')
        retry.recover(self.power)
        retry.CMDLINE.write_text('rauc.slot=B')
        (retry.BOOT / 'trial-2026.1.5-0').write_text('partial')
        with self.assertRaises(ValueError):
            retry.recover(self.power)
        self.assertEqual(self.requests, [])

    def test_factory_no_spare_and_unreadable_state(self):
        original, self.root_id = self.root_id, str(uuid.uuid4())
        retry.recover(self.power)
        self.root_id = original
        self.adapter('set-state', 'A', 'bad')
        retry.recover(self.power)
        self.state.write_text('broken')
        with self.assertRaises(subprocess.CalledProcessError):
            retry.recover(self.power)
        self.assertEqual(self.requests, [])

    def test_installed_broker_exports_the_writer_checks(self):
        broker = runpy.run_path(str(MKOSI / 'runtime/power/ceralive-power-broker.py'))
        for key in vars(self.power):
            self.assertIn(key, broker)


if __name__ == '__main__':
    unittest.main()

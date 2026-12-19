#!/usr/bin/env python3
"""ceralive-modem-capture against a fake ModemManager, journal, sysfs and procfs.

Runs the shipped script as a subprocess, one run per simulated 30 s tick, with
fake mmcli/journalctl/mbimcli/qmicli on PATH. Every fake records its argv so
the tests can prove the script never talks to an AT port and always goes
through the ModemManager proxy.
"""

import gzip
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, '..', 'mkosi', 'runtime', 'ceralive-modem-capture.py')

FAKE_MMCLI = r'''#!/usr/bin/env python3
import os, sys
d = os.environ['FAKE_MM']
with open(os.path.join(d, 'calls'), 'a') as fh:
    fh.write('mmcli ' + ' '.join(sys.argv[1:]) + '\n')
a = sys.argv[1:]
if a[:1] == ['-L']:
    if os.path.exists(os.path.join(d, 'down')):
        sys.stderr.write('error: couldn\'t find the ModemManager process\n'); sys.exit(1)
    paths = open(os.path.join(d, 'list')).read().split()
    print(f'modem-list.length : {len(paths)}')
    for i, p in enumerate(paths, 1):
        print(f'modem-list.value[{i}] : {p}')
    sys.exit(0)
kind, ref = a[0], a[1].rsplit('/', 1)[-1]
if '--signal-get' in a:
    print('modem.signal.lte.rsrp : -101.00'); print('modem.signal.lte.rsrq : -12.00'); sys.exit(0)
f = os.path.join(d, ('m' if kind == '-m' else 'b') + ref + '.kv')
if not os.path.exists(f):
    sys.stderr.write('error: modem not found\n'); sys.exit(1)
sys.stdout.write(open(f).read())
'''

FAKE_JOURNALCTL = r'''#!/usr/bin/env python3
import os, sys
d = os.environ['FAKE_MM']
with open(os.path.join(d, 'calls'), 'a') as fh:
    fh.write('journalctl ' + ' '.join(sys.argv[1:]) + '\n')
if '-k' in sys.argv:
    print('2026-12-01T16:51:30.000000+0000 box kernel: usb 3-1.4: USB disconnect, device number 4')
    print('2026-12-01T16:51:31.000000+0000 box kernel: rk_gmac-dwmac fe1b0000.ethernet end0: Link is Up')
    print('2026-12-01T16:51:32.000000+0000 box kernel: fusb302 4-0022: Vbus off')
    print('2026-12-01T16:51:50.000000+0000 box kernel: usb 3-1.4: SerialNumber: 8c3a9f00aa')
else:
    print('2026-12-01T16:51:36.000000+0000 box ModemManager[810]: <msg> [modem0] 3GPP registration state changed (home -> searching)')
    print('2026-12-01T16:51:37.000000+0000 box NetworkManager[700]: <info> device (wwan0): state change, ip 198.51.100.23')
'''

FAKE_MBIM = r'''#!/usr/bin/env python3
import os, sys
d = os.environ['FAKE_MM']
with open(os.path.join(d, 'calls'), 'a') as fh:
    fh.write(os.path.basename(sys.argv[0]) + ' ' + ' '.join(sys.argv[1:]) + '\n')
print("[/dev/cdc-wdm0] Registration status:")
print("        Register state: 'searching'")
print("           Provider ID: '311480'")
print("               Cell ID: '0x1a2b3c'")
print("    Tracking Area Code: '0x4d5e'")
print("               NwError: 'serving-network-not-authorized'")
'''


def modem_kv(idx, port, model='FM350-GL', plugin='fm350gl', state='connected', reg='home',
             ps='attached', ports=('enx0011 (net)', 'ttyUSB11 (at)'), bearers=(), sim=True):
    lines = [
        f'modem.dbus-path : /org/freedesktop/ModemManager1/Modem/{idx}',
        f'modem.generic.model : {model}',
        f'modem.generic.plugin : {plugin}',
        'modem.generic.equipment-identifier : 357000000000017',
        f'modem.generic.physdev : /sys/devices/platform/fc000000.usb/usb3/3-1/{port}',
        f'modem.generic.ports.length : {len(ports)}',
    ]
    lines += [f'modem.generic.ports.value[{i}] : {p}' for i, p in enumerate(ports, 1)]
    lines += [
        'modem.generic.own-numbers.value[1] : +15125550123',
        f'modem.generic.state : {state}',
        'modem.generic.state-failed-reason : --',
        'modem.generic.power-state : on',
        'modem.generic.access-technologies.length : 1',
        'modem.generic.access-technologies.value[1] : lte',
        'modem.generic.signal-quality.value : 61',
        'modem.3gpp.imei : 357000000000017',
        'modem.3gpp.operator-code : 311480',
        f'modem.3gpp.registration-state : {reg}',
        f'modem.3gpp.packet-service-state : {ps}',
        f"modem.generic.sim : {'/org/freedesktop/ModemManager1/SIM/%d' % idx if sim else '--'}",
        f'modem.generic.bearers.length : {len(bearers)}',
    ]
    lines += [f'modem.generic.bearers.value[{i}] : /org/freedesktop/ModemManager1/Bearer/{b}'
              for i, b in enumerate(bearers, 1)]
    return '\n'.join(lines) + '\n'


def bearer_kv(idx, connected=True, error=None):
    lines = [f'bearer.dbus-path : /org/freedesktop/ModemManager1/Bearer/{idx}',
             f"bearer.status.connected : {'yes' if connected else 'no'}",
             'bearer.properties.apn : vzwinternet',
             'bearer.ipv4-config.address : 198.51.100.23']
    if error:
        lines += [f'bearer.status.connection-error.name : {error}',
                  f'bearer.status.connection-error.message : {error} from network']
    return '\n'.join(lines) + '\n'


def load_module():
    spec = importlib.util.spec_from_file_location('capture', SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Box:
    """A fake box: two modems, an MBIM Dell on 3-1.4 and an FM350 on 3-1.3."""

    def __init__(self, root):
        self.root = root
        self.mm = os.path.join(root, 'mm')
        self.bin = os.path.join(root, 'bin')
        self.sys = os.path.join(root, 'sys')
        self.proc = os.path.join(root, 'proc')
        self.log = os.path.join(root, 'log')
        self.run_dir = os.path.join(root, 'run')
        for d in (self.mm, self.bin, self.log):
            os.makedirs(d)
        for name, body in (('mmcli', FAKE_MMCLI), ('journalctl', FAKE_JOURNALCTL),
                           ('mbimcli', FAKE_MBIM), ('qmicli', FAKE_MBIM)):
            path = os.path.join(self.bin, name)
            with open(path, 'w') as fh:
                fh.write(body)
            os.chmod(path, 0o755)
        self.write(os.path.join(self.proc, 'sys/kernel/random/boot_id'), 'b0b0b0b0-0000-4000-8000-123456789012')
        self.write(os.path.join(self.proc, 'device-tree/model'), 'Radxa ROCK 5B+')
        self.write(os.path.join(self.sys, 'class/thermal/thermal_zone0/temp'), '48250')
        self.write(os.path.join(self.sys, 'class/thermal/thermal_zone1/temp'), '51100')
        adc = os.path.join(self.sys, 'bus/iio/devices/iio:device0')
        self.write(f'{adc}/name', 'fec10000.saradc')
        self.write(f'{adc}/in_voltage6_raw', '1000')
        self.write(f'{adc}/in_voltage_scale', '0.439453125')
        self.write(os.path.join(self.sys, 'bus/usb/devices/3-1/speed'), '5000')
        self.usb('3-1.4', '413c', '81d7', devnum='4', intfs=(('ff', '00', '00', 'cdc_mbim'),))
        self.usb('3-1.3', '0e8d', '7127', devnum='5', intfs=(('e0', '01', '03', 'rndis_host'),))
        self.dell(reg='home', state='connected', bearer_ok=True)
        self.fm(reg='home', state='connected')
        self.set_list(0, 1)
        self.t = 1_800_000_000

    @staticmethod
    def write(path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'w') as fh:
            fh.write(text + '\n')

    def usb(self, port, vid, pid, devnum, intfs=()):
        base = os.path.join(self.sys, 'bus/usb/devices', port)
        shutil.rmtree(base, ignore_errors=True)
        for k, v in (('idVendor', vid), ('idProduct', pid), ('speed', '5000'), ('devnum', devnum)):
            self.write(f'{base}/{k}', v)
        for i, (c, s, p, drv) in enumerate(intfs):
            intf = f'{base}:1.{i}'
            shutil.rmtree(intf, ignore_errors=True)
            for k, v in (('bInterfaceClass', c), ('bInterfaceSubClass', s), ('bInterfaceProtocol', p)):
                self.write(f'{intf}/{k}', v)
            os.makedirs(os.path.join(self.root, 'drivers', drv), exist_ok=True)
            os.symlink(os.path.join(self.root, 'drivers', drv), f'{intf}/driver')

    def unplug(self, port):
        for d in [d for d in os.listdir(os.path.join(self.sys, 'bus/usb/devices')) if d.startswith(port)]:
            shutil.rmtree(os.path.join(self.sys, 'bus/usb/devices', d))

    def dell(self, reg, state, bearer_ok=True, error=None):
        self.write(os.path.join(self.mm, 'm0.kv'), modem_kv(
            0, '3-1.4', model='DW5821e Snapdragon X20 LTE', plugin='dell', state=state, reg=reg,
            ports=('cdc-wdm0 (mbim)', 'wwan0 (net)', 'ttyUSB0 (gps)'), bearers=(0,)))
        self.write(os.path.join(self.mm, 'b0.kv'), bearer_kv(0, connected=bearer_ok, error=error))

    def fm(self, reg, state, idx=1):
        self.write(os.path.join(self.mm, f'm{idx}.kv'), modem_kv(idx, '3-1.3', state=state, reg=reg))

    def set_list(self, *idx):
        self.write(os.path.join(self.mm, 'list'),
                   ' '.join(f'/org/freedesktop/ModemManager1/Modem/{i}' for i in idx))

    def tick(self, seconds=30, disabled=False):
        self.t += seconds
        env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}', FAKE_MM=self.mm,
                   CERALIVE_MODEM_CAPTURE_RUN=self.run_dir, CERALIVE_MODEM_CAPTURE_LOG=self.log,
                   CERALIVE_MODEM_CAPTURE_SYSFS=self.sys, CERALIVE_MODEM_CAPTURE_PROC=self.proc,
                   CERALIVE_MODEM_CAPTURE_NOW=str(self.t),
                   CERALIVE_MODEM_CAPTURE_DISABLED=os.path.join(self.root, 'disabled'))
        if disabled:
            self.write(env['CERALIVE_MODEM_CAPTURE_DISABLED'], '')
        p = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True, timeout=60)
        if p.returncode != 0:
            raise AssertionError(f'capture exited {p.returncode}: {p.stderr}')
        return p.stdout

    def snapshots(self, kind=None):
        names = sorted(n for n in os.listdir(self.log) if n.endswith('.json.gz'))
        return [n for n in names if kind is None or f'-{kind}-' in n]

    def read(self, name):
        with gzip.open(os.path.join(self.log, name), 'rt') as fh:
            return fh.read()

    def calls(self):
        path = os.path.join(self.mm, 'calls')
        return open(path).read().splitlines() if os.path.exists(path) else []


class CaptureTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='modem-capture.')
        self.box = Box(self.tmp)

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def test_steady_state_logs_each_modem_once_and_writes_no_snapshot(self):
        first = self.box.tick()
        self.assertIn('modem 3-1.4 (DW5821e Snapdragon X20 LTE, mm0): state=connected reg=home', first)
        self.assertIn('modem 3-1.3 (FM350-GL, mm1)', first)
        self.assertIn('streaming=False', first)
        self.assertEqual(self.box.tick(), '')
        self.assertEqual(self.box.snapshots(), [])
        ring = json.load(open(os.path.join(self.box.run_dir, 'ring.json')))
        self.assertEqual(len(ring), 2)
        self.assertEqual(ring[-1]['vin_mv'], round(1000 * 0.439453125 * 13.2))
        self.assertEqual(ring[-1]['temp_c'], 51.1)
        self.assertEqual(ring[-1]['usb_known']['3-1.4']['name'], 'DW5821e')

    def test_registration_loss_with_connect_error_snapshots_once_with_followup(self):
        self.box.tick()
        self.box.tick()
        self.box.dell(reg='searching', state='enabled', bearer_ok=False, error='Failure')
        out = self.box.tick()
        self.assertIn('capture ', out)
        snaps = self.box.snapshots('trigger')
        self.assertEqual(len(snaps), 1)
        snap = json.loads(self.box.read(snaps[0]))
        self.assertEqual(sorted(snap['triggers']), sorted(
            ['3-1.4:registration_lost', '3-1.4:data_lost', '3-1.4:connect_error']))
        self.assertEqual(len(snap['ring']), 3)
        self.assertEqual(snap['ring'][-1]['modems']['3-1.4']['bearers'][0]['error'], 'Failure')
        tree = snap['modems']['3-1.4']['usb_tree']
        self.assertEqual(tree['device']['id'], '413c:81d7')
        self.assertEqual(tree['interfaces'][0]['driver'], 'cdc_mbim')
        self.assertEqual(tree['hubs'][0], {'port': '3-1', 'speed': '5000'})
        deep = snap['modems']['3-1.4']['deep']
        self.assertIn("NwError: 'serving-network-not-authorized'", deep['query-registration-state'])
        self.assertIn('rsrp', deep['signal'])
        kernel = snap['journal']['kernel']
        self.assertIn('USB disconnect', kernel)
        self.assertNotIn('Link is Up', kernel)              # filtered to USB, modem drivers and power
        self.assertIn('fusb302 4-0022: Vbus off', kernel)
        self.assertIn('registration state changed', snap['journal']['modemmanager'])
        # Same condition again within the rate window: no second trigger snapshot.
        self.box.dell(reg='home', state='connected')
        self.box.tick()
        self.box.dell(reg='searching', state='enabled', bearer_ok=False, error='Failure')
        self.box.tick()
        self.assertEqual(len(self.box.snapshots('trigger')), 1)
        self.box.tick()
        self.assertEqual(self.box.snapshots('followup'), [])
        self.box.tick()                                      # 120 s after the trigger
        self.assertEqual(len(self.box.snapshots('followup')), 1)
        self.box.tick()
        self.assertEqual(len(self.box.snapshots('followup')), 1)

    def test_snapshots_and_journal_lines_carry_no_identifiers(self):
        self.box.tick()
        self.box.dell(reg='searching', state='enabled', bearer_ok=False, error='Failure')
        out = self.box.tick()
        text = self.box.read(self.box.snapshots('trigger')[0]) + out
        text += open(os.path.join(self.box.run_dir, 'ring.json')).read()
        for secret in ('357000000000017', '15125550123', '0x1a2b3c', '0x4d5e', '198.51.100.23', '8c3a9f00aa'):
            self.assertNotIn(secret, text)
        self.assertIn('198.51.x.x', text)
        self.assertIn('311480', text)                        # operator codes stay

    def test_never_uses_an_at_port_and_only_the_proxy(self):
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        calls = self.box.calls()
        self.assertTrue(any(c.startswith('mbimcli ') for c in calls))
        for c in calls:
            self.assertNotIn('--command', c)
            self.assertNotIn('ttyUSB', c)
            self.assertNotIn('--reset', c)
            self.assertNotIn('--disable', c)
            if c.startswith(('mbimcli ', 'qmicli ')):
                self.assertIn(' -p ', f' {c} ')

    def test_both_modems_unregistered_in_one_sample(self):
        self.box.tick()
        self.box.dell(reg='idle', state='enabled')
        self.box.fm(reg='idle', state='enabled')
        self.box.tick()
        snap = json.loads(self.box.read(self.box.snapshots('trigger')[0]))
        self.assertIn('*:all_unregistered', snap['triggers'])
        self.assertEqual(set(snap['modems']), {'3-1.3', '3-1.4'})

    def test_fm350_usb_drop_exception_mode_return_and_missing_from_mm(self):
        self.box.tick()
        self.box.unplug('3-1.3')
        self.box.set_list(0)
        self.box.tick()
        trig = json.loads(self.box.read(self.box.snapshots('trigger')[0]))['triggers']
        self.assertIn('3-1.3:usb_gone', trig)
        self.assertIn('3-1.3:modem_gone', trig)
        self.box.usb('3-1.3', '0e8d', '7101', devnum='6')
        out = self.box.tick()
        self.assertIn('abnormal_usb_mode', out)
        self.box.usb('3-1.3', '0e8d', '7127', devnum='7', intfs=(('e0', '01', '03', 'rndis_host'),))
        out = self.box.tick()
        self.assertIn('3-1.3:usb_reenumerated', out)
        self.assertNotIn('modem_missing', out)               # one sample is just MM probing
        out = self.box.tick()
        self.assertIn('3-1.3:modem_missing', out)
        snap = json.loads(self.box.read(self.box.snapshots('trigger')[-1]))
        self.assertEqual(snap['modems']['3-1.3']['deep'], {})
        self.assertEqual(snap['modems']['3-1.3']['usb_tree']['interfaces'][0]['driver'], 'rndis_host')

    def test_unregistered_long_fires_once(self):
        self.box.dell(reg='searching', state='searching')
        outs = [self.box.tick() for _ in range(14)]
        fired = [i for i, o in enumerate(outs) if '3-1.4:unregistered_long' in o]
        self.assertEqual(fired, [9])

    def test_modemmanager_gone_is_one_trigger_not_one_per_modem(self):
        self.box.tick()
        open(os.path.join(self.box.mm, 'down'), 'w').close()
        out = self.box.tick()
        self.assertIn('*:mm_unavailable', out)
        self.assertNotIn('modem_gone', out)
        self.assertNotIn('modem_missing', self.box.tick())

    def test_disk_limits_drop_oldest_files_first(self):
        for i in range(40):
            Box.write(os.path.join(self.box.log, f'20200101T0000{i:02d}Z-trigger-old.json.gz'), 'x')
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual(len(names), 30)
        self.assertNotIn('20200101T000000Z-trigger-old.json.gz', names)
        self.assertIn('20200101T000039Z-trigger-old.json.gz', names)
        self.assertEqual(len([n for n in names if 'old' not in n]), 1)
        big = os.path.join(self.box.log, '20200101T000039Z-trigger-old.json.gz')
        with open(big, 'wb') as fh:
            fh.write(b'x' * (4 * 1024 * 1024))
        self.box.fm(reg='searching', state='enabled')
        self.box.tick()
        self.assertFalse(os.path.exists(big))
        total = sum(os.path.getsize(os.path.join(self.box.log, n)) for n in self.box.snapshots())
        self.assertLessEqual(total, 4 * 1024 * 1024)

    def test_disabled_flag_does_nothing(self):
        self.assertEqual(self.box.tick(disabled=True), '')
        self.assertFalse(os.path.exists(self.box.run_dir))
        self.assertEqual(self.box.calls(), [])

    def test_streaming_marker(self):
        Box.write(os.path.join(self.box.proc, '4242/comm'), 'srtla_send')
        self.assertIn('streaming=True', self.box.tick())


class RateTest(unittest.TestCase):
    def test_per_key_window_and_global_hourly_cap(self):
        allowed = load_module().allowed
        state = {'last': {}, 'recent': []}
        self.assertTrue(allowed(state, '3-1.4', 'data_lost', 0))
        self.assertFalse(allowed(state, '3-1.4', 'data_lost', 599))
        self.assertTrue(allowed(state, '3-1.4', 'data_lost', 600))
        got = [allowed(state, f'3-1.{i}', 'usb_gone', 700 + i) for i in range(6)]
        self.assertEqual(got, [True, True, True, True, False, False])
        self.assertTrue(allowed(state, '3-1.9', 'usb_gone', 3601))   # the first one aged out


class RedactTest(unittest.TestCase):
    def test_redact(self):
        r = load_module().redact
        cases = {
            'imei 357000000000017 own +1 512 555 0123': 'imei <redacted> own <redacted>',
            "Location Area Code: '0x1234'": 'Location Area Code: <redacted>',
            'addr 2607:fb90:1234:5678::1 local fe80::1': 'addr 2607:fb90:x local fe80::1',
            'a 10.20.30.40 b 203.0.113.7 c 192.0.0.2': 'a 10.20.30.40 b 203.0.x.x c 192.0.0.2',
            '2026-12-01T16:51:36.000+0000 fw 81600.0000.00.29.18.01': '2026-12-01T16:51:36.000+0000 fw 81600.0000.00.29.18.01',
            'mac 00:11:22:33:44:55 op 310260': 'mac 00:11:22:33:44:55 op 310260',
        }
        for given, want in cases.items():
            self.assertEqual(r(given), want, given)

    def test_parse_kv(self):
        kv = load_module().parse_kv(textwrap.dedent('''\
            modem.generic.ports.length : 2
            modem.generic.ports.value[1] : cdc-wdm0 (mbim)
            modem.generic.ports.value[2] : wwan0 (net)
            modem.generic.state : failed
            modem.generic.sim : --
            bearer.ipv6-config.address : 2607:fb90::1
            '''))
        self.assertEqual(kv['modem.generic.ports'], ['cdc-wdm0 (mbim)', 'wwan0 (net)'])
        self.assertIsNone(kv['modem.generic.sim'])
        self.assertEqual(kv['bearer.ipv6-config.address'], '2607:fb90::1')
        self.assertNotIn('modem.generic.ports.length', kv)


if __name__ == '__main__':
    unittest.main(verbosity=1)

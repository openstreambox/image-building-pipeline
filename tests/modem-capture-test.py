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
big = os.path.join(d, 'bigjournal')
if os.path.exists(big):
    sys.stdout.write(open(big, encoding='utf-8').read())
    sys.exit(0)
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


# The shape of a real FM350-GL `mmcli -m N -K` before it registers (ModemManager
# 1.24): every empty list is one `key : --` line, with no .length or .value[] rows.
EMPTY_LISTS_KV = '''\
modem.dbus-path                                 : /org/freedesktop/ModemManager1/Modem/1
modem.generic.model                             : FM350-GL
modem.generic.plugin                            : fm350gl
modem.generic.physdev                           : /sys/devices/platform/fc000000.usb/usb3/3-1/3-1.3
modem.generic.ports                             : --
modem.generic.own-numbers                       : --
modem.generic.state                             : enabled
modem.generic.state-failed-reason               : --
modem.generic.power-state                       : on
modem.generic.access-technologies               : --
modem.generic.signal-quality.value              : 0
modem.3gpp.operator-code                        : --
modem.3gpp.registration-state                   : --
modem.3gpp.packet-service-state                 : --
modem.3gpp.network-rejection-error              : --
modem.generic.sim                               : /org/freedesktop/ModemManager1/SIM/1
modem.generic.bearers                           : --
'''


def bearer_kv(idx, connected=True, error=None, apn='vzwinternet'):
    lines = [f'bearer.dbus-path : /org/freedesktop/ModemManager1/Bearer/{idx}',
             f"bearer.status.connected : {'yes' if connected else 'no'}",
             f'bearer.properties.apn : {apn}',
             'bearer.ipv4-config.address : 198.51.100.23']
    if error:
        lines += [f'bearer.status.connection-error.name : {error}',
                  f'bearer.status.connection-error.message : {error} from network']
    return '\n'.join(lines) + '\n'


def jload(path):
    with open(path) as fh:
        return json.load(fh)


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
        self.mono = 1000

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

    def dell(self, reg, state, bearer_ok=True, error=None, bearer=0):
        self.write(os.path.join(self.mm, 'm0.kv'), modem_kv(
            0, '3-1.4', model='DW5821e Snapdragon X20 LTE', plugin='dell', state=state, reg=reg,
            ports=('cdc-wdm0 (mbim)', 'wwan0 (net)', 'ttyUSB0 (gps)'), bearers=(bearer,)))
        self.write(os.path.join(self.mm, f'b{bearer}.kv'), bearer_kv(bearer, connected=bearer_ok, error=error))

    def fm(self, reg, state, idx=1):
        self.write(os.path.join(self.mm, f'm{idx}.kv'), modem_kv(idx, '3-1.3', state=state, reg=reg))

    def set_list(self, *idx):
        self.write(os.path.join(self.mm, 'list'),
                   ' '.join(f'/org/freedesktop/ModemManager1/Modem/{i}' for i in idx))

    def tick(self, seconds=30, disabled=False, wall=None):
        """One run, `seconds` after the last on the monotonic clock. `wall` moves
        the wall clock by that much instead (an NTP step), default the same."""
        self.t += seconds if wall is None else wall
        self.mono += seconds
        env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}', FAKE_MM=self.mm,
                   CERALIVE_MODEM_CAPTURE_RUN=self.run_dir, CERALIVE_MODEM_CAPTURE_LOG=self.log,
                   CERALIVE_MODEM_CAPTURE_SYSFS=self.sys, CERALIVE_MODEM_CAPTURE_PROC=self.proc,
                   CERALIVE_MODEM_CAPTURE_NOW=str(self.t), CERALIVE_MODEM_CAPTURE_MONO=str(self.mono),
                   CERALIVE_MODEM_CAPTURE_DISABLED=os.path.join(self.root, 'disabled'))
        if disabled:
            self.write(env['CERALIVE_MODEM_CAPTURE_DISABLED'], '')
        p = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True, timeout=60)
        if p.returncode != 0:
            raise AssertionError(f'capture exited {p.returncode}: {p.stderr}')
        return p.stdout

    def pad_ring(self, pads):
        """Replace the ring with copies of its last sample, one per entry of `pads`,
        each carrying that many bytes of random hex (which gzip cannot shrink much)."""
        path = os.path.join(self.run_dir, 'ring.json')
        last = jload(path)[-1]
        ring = [dict(last, pad=os.urandom(n // 2).hex()) for n in pads]
        with open(path, 'w') as fh:
            json.dump(ring, fh)

    def seed(self, seq, size=1, stamp='20261201T000000Z'):
        """An older snapshot file of `size` bytes with sequence number `seq`."""
        path = os.path.join(self.log, f'{seq:06d}-{stamp}-trigger-old.json.gz')
        with open(path, 'wb') as fh:
            fh.write(b'x' * size)
        return path

    def fill_hour(self):
        """Four incidents, eight files: the hourly cap is full afterwards. Returns
        the mono time of the first file, which ages out 3600 s later."""
        self.tick()
        first = None
        for _ in range(4):
            self.dell(reg='home', state='connected')
            self.tick(seconds=610)
            self.dell(reg='searching', state='enabled')
            out = self.tick()
            assert 'capture ' in out, out
            first = first or self.mono
            for _ in range(4):
                self.tick()
        assert len(self.snapshots()) == 8, self.snapshots()
        return first

    def snapshots(self, kind=None):
        names = sorted(n for n in os.listdir(self.log) if n.endswith('.json.gz'))   # sequence order
        return [n for n in names if kind is None or f'-{kind}-' in n]

    def read(self, name):
        with gzip.open(os.path.join(self.log, name), 'rt') as fh:
            return fh.read()

    def calls(self):
        path = os.path.join(self.mm, 'calls')
        if not os.path.exists(path):
            return []
        with open(path) as fh:
            return fh.read().splitlines()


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
        ring = jload(os.path.join(self.box.run_dir, 'ring.json'))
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
        text += json.dumps(jload(os.path.join(self.box.run_dir, 'ring.json')))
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
        outs = [out] + [self.box.tick() for _ in range(3)]
        # ModemManager may probe an FM350 for over a minute: only the 4th sample counts.
        self.assertEqual([i for i, o in enumerate(outs) if 'modem_missing' in o], [3])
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
            Box.write(os.path.join(self.box.log, f'{i + 1:06d}-20200101T000000Z-trigger-old.json.gz'), 'x')
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual(len(names), 30)
        self.assertNotIn('000001-20200101T000000Z-trigger-old.json.gz', names)
        self.assertIn('000040-20200101T000000Z-trigger-old.json.gz', names)
        self.assertTrue(names[-1].startswith('000041-'))
        big = os.path.join(self.box.log, '000040-20200101T000000Z-trigger-old.json.gz')
        with open(big, 'wb') as fh:
            fh.write(b'x' * (4 * 1024 * 1024))
        self.box.fm(reg='searching', state='enabled')
        self.box.tick()
        self.assertFalse(os.path.exists(big))
        total = sum(os.path.getsize(os.path.join(self.box.log, n)) for n in self.box.snapshots())
        self.assertLessEqual(total, 4 * 1024 * 1024)

    def test_capture_before_clock_sync_is_not_pruned_first(self):
        # 30 files written with a correct clock, then a boot whose clock starts in 1970.
        for i in range(30):
            Box.write(os.path.join(self.box.log, f'{i + 1:06d}-20271201T0000{i:02d}Z-trigger-old.json.gz'), 'x')
        self.box.t = 100
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual(len(names), 30)
        self.assertTrue(names[-1].startswith('000031-19700101T'))
        self.assertNotIn('000001-20271201T000000Z-trigger-old.json.gz', names)

    def test_interrupted_write_leftovers_are_removed(self):
        tmp = os.path.join(self.box.log, '.000007-20261201T000000Z-trigger-usb_gone.json.gz.tmp')
        Box.write(tmp, 'x' * 1000)
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        self.assertFalse(os.path.exists(tmp))

    def test_empty_lists_from_a_real_unregistered_modem(self):
        self.box.tick()
        Box.write(os.path.join(self.box.mm, 'm1.kv'), EMPTY_LISTS_KV)
        out = self.box.tick()
        self.assertIn('modem 3-1.3 (FM350-GL, mm1): state=enabled reg=None', out)
        self.assertIn('3-1.3:registration_lost', out)
        self.assertIn('3-1.3:data_lost', out)
        snap = json.loads(self.box.read(self.box.snapshots('trigger')[0]))
        m = snap['ring'][-1]['modems']['3-1.3']
        self.assertEqual((m['bearers'], m['tech'], m['control']), ([], None, None))
        self.assertEqual(snap['modems']['3-1.3']['deep'].keys(), {'signal'})

    def test_bearer_drop_while_modem_stays_connected(self):
        self.box.tick()
        self.box.dell(reg='home', state='connected', bearer_ok=False)
        self.assertIn('3-1.4:data_lost', self.box.tick())

    def test_unreadable_bearer_keeps_its_last_status(self):
        self.box.tick()
        os.unlink(os.path.join(self.box.mm, 'b0.kv'))      # still listed, query fails
        out = self.box.tick()
        self.assertNotIn('data_lost', out)
        ring = jload(os.path.join(self.box.run_dir, 'ring.json'))
        b = ring[-1]['modems']['3-1.4']['bearers'][0]
        self.assertEqual((b['connected'], b['unread']), (True, True))
        self.box.dell(reg='home', state='connected', bearer_ok=False)
        self.assertIn('3-1.4:data_lost', self.box.tick())

    def test_bearer_replaced_between_samples_is_a_drop(self):
        self.box.tick()
        self.box.dell(reg='home', state='connected', bearer=3)
        self.assertIn('3-1.4:data_lost', self.box.tick())

    def test_connect_error_on_a_modem_that_reappears(self):
        self.box.tick()
        self.box.set_list(1)
        self.box.tick(seconds=700)
        self.box.dell(reg='home', state='enabled', bearer_ok=False, error='ServiceOptionNotSubscribed')
        self.box.set_list(0, 1)
        self.assertIn('3-1.4:connect_error', self.box.tick(seconds=700))

    def test_one_incident_is_two_files_and_the_hour_holds_four(self):
        # Dual loss plus a connect error: one trigger file and one follow-up, not six slots.
        self.box.tick()
        self.box.dell(reg='searching', state='enabled', bearer_ok=False, error='Failure')
        self.box.fm(reg='searching', state='enabled')
        self.box.tick()
        for _ in range(4):
            self.box.tick()
        self.assertEqual((len(self.box.snapshots('trigger')), len(self.box.snapshots('followup'))), (1, 1))
        # Three more incidents fit in the hour (8 files); a fifth does not.
        for i in range(4):
            self.box.dell(reg='home', state='connected')
            self.box.fm(reg='home', state='connected')
            self.box.tick(seconds=610)
            self.box.dell(reg='searching', state='enabled')
            self.box.tick()
            for _ in range(4):
                self.box.tick()
        self.assertEqual(len(self.box.snapshots()), 8)
        self.assertEqual(len(self.box.snapshots('trigger')), 4)

    def test_overdue_followups_are_merged_not_dropped(self):
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        self.box.fm(reg='searching', state='enabled')
        self.box.tick()
        self.assertEqual(len(self.box.snapshots('trigger')), 2)
        self.box.tick(seconds=600)                           # the timer was late
        fu = self.box.snapshots('followup')
        self.assertEqual(len(fu), 1)
        trig = json.loads(self.box.read(fu[0]))['triggers']
        self.assertIn('3-1.4:registration_lost', trig)
        self.assertIn('3-1.3:registration_lost', trig)
        state = jload(os.path.join(self.box.run_dir, 'state.json'))
        self.assertEqual(state['followups'], [])

    def test_wall_clock_step_back_does_not_stall_followups_or_cooldowns(self):
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        self.box.tick(seconds=120, wall=-3600)               # NTP steps the clock back an hour
        self.assertEqual(len(self.box.snapshots('followup')), 1)
        self.box.dell(reg='home', state='connected')
        self.box.tick(seconds=600, wall=-3600)
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        self.assertEqual(len(self.box.snapshots('trigger')), 2)

    def test_new_boot_starts_clean(self):
        self.box.tick()
        self.box.tick()
        Box.write(os.path.join(self.box.proc, 'sys/kernel/random/boot_id'), 'c1c1c1c1-0000-4000-8000-123456789012')
        self.box.mono = 60
        self.box.tick()
        ring = jload(os.path.join(self.box.run_dir, 'ring.json'))
        self.assertEqual(len(ring), 1)
        state = jload(os.path.join(self.box.run_dir, 'state.json'))
        self.assertEqual(state['boot'], 'c1c1c1c1-0000-4000-8000-123456789012')

    def test_no_missing_modem_while_booting(self):
        Box.write(os.path.join(self.box.proc, 'uptime'), '75.10 120.00')
        self.box.set_list(0)
        outs = [self.box.tick() for _ in range(5)]
        self.assertFalse(any('modem_missing' in o for o in outs))

    def test_journal_excerpts_masked_before_cut_and_capped_in_bytes(self):
        line = 'box kernel: usb 3-1.3: ' + '\u00e9' * 300 + ' TAC=0x4567 Cell ID=0x7654321 from 203.0.113.12.\n'
        Box.write(os.path.join(self.box.mm, 'bigjournal'), line * 600)
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        snap = json.loads(self.box.read(self.box.snapshots('trigger')[0]))
        for text in snap['journal'].values():
            self.assertLessEqual(len(text.encode('utf-8')), 64 * 1024)
            for secret in ('0x4567', '7654321', '203.0.113.12'):
                self.assertNotIn(secret, text)
        self.assertIn('TAC= <redacted>', snap['journal']['kernel'])

    def test_disabled_flag_does_nothing(self):
        self.assertEqual(self.box.tick(disabled=True), '')
        self.assertFalse(os.path.exists(self.box.run_dir))
        self.assertEqual(self.box.calls(), [])

    def test_streaming_marker(self):
        Box.write(os.path.join(self.box.proc, '4242/comm'), 'srtla_send')
        self.assertIn('streaming=True', self.box.tick())

    # The hourly cap.

    def test_hourly_cap_refusal_logs_one_line(self):
        first = self.box.fill_hour()
        self.box.dell(reg='home', state='connected')
        self.box.tick(seconds=610)
        self.box.dell(reg='searching', state='enabled')
        out = self.box.tick()
        self.assertEqual(len(self.box.snapshots()), 8)
        refused = [ln for ln in out.splitlines() if ln.startswith('capture refused')]
        self.assertEqual(refused, ['capture refused, hourly cap of 8 files reached (8 written, 0 follow-up pending): '
                                   '3-1.4:registration_lost 3-1.4:data_lost'])
        # The same drop again inside RATE_PER_KEY_S: no second line for it.
        self.box.dell(reg='home', state='connected')
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.assertNotIn('capture refused', self.box.tick())
        # Another modem refused in the same stretch gets its own line, naming only itself.
        self.box.fm(reg='searching', state='enabled')
        out = self.box.tick()
        self.assertIn('refused', out)
        self.assertTrue(out.rstrip().endswith(': 3-1.3:registration_lost 3-1.3:data_lost'), out)
        # Once both files of the first incident have aged out, the next drop is written.
        self.box.dell(reg='home', state='connected')
        self.box.fm(reg='home', state='connected')
        self.box.tick(seconds=first + 120 + 3600 - self.box.mono)
        self.box.dell(reg='searching', state='enabled')
        out = self.box.tick()
        self.assertNotIn('refused', out)
        self.assertIn('capture 000009-', out)

    def test_refusal_line_names_a_key_again_after_the_cooldown(self):
        mod = load_module()
        state = {'refused': {}, 'writes': [0] * 8, 'followups': []}
        key = [('3-1.4', 'usb_gone')]
        self.assertIn('3-1.4:usb_gone', mod.refusal_line(state, key, 100))
        self.assertIsNone(mod.refusal_line(state, key, 100 + mod.RATE_PER_KEY_S - 1))
        self.assertIsNone(mod.refusal_line(state, [], 100 + mod.RATE_PER_KEY_S))
        self.assertIn('3-1.4:usb_gone', mod.refusal_line(state, key, 100 + mod.RATE_PER_KEY_S + 1))

    # Size caps and retention, against the shipped values.

    def test_shipped_limits(self):
        mod = load_module()
        self.assertEqual((mod.SNAP_BYTES, mod.KEEP_BYTES, mod.KEEP_FILES), (1024 * 1024, 4 * 1024 * 1024, 30))

    def test_snapshot_over_one_mib_drops_journal_and_older_ring_samples(self):
        self.box.tick()
        self.box.pad_ring([24 * 1024] * 119)       # about 1.4 MiB of gzip for the full ring
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        name = self.box.snapshots('trigger')[0]
        self.assertLessEqual(os.path.getsize(os.path.join(self.box.log, name)), 1024 * 1024)
        snap = json.loads(self.box.read(name))
        self.assertEqual(snap['trimmed'], 'over the size cap')
        self.assertEqual((snap['journal'], len(snap['ring'])), ({}, 6))
        self.assertEqual(sorted(snap['triggers']), ['3-1.4:data_lost', '3-1.4:registration_lost'])
        self.assertIn('3-1.4', snap['modems'])              # the modem record stays
        self.assertNotIn('pad', snap['ring'][-1])           # the newest sample is this run's

    def test_snapshot_still_over_one_mib_leaves_a_stub(self):
        self.box.tick()
        self.box.pad_ring([16] * 114 + [512 * 1024] * 5)   # the last six alone are over 1 MiB of gzip
        self.box.dell(reg='searching', state='enabled')
        out = self.box.tick()
        name = self.box.snapshots('trigger')[0]
        self.assertIn(f'capture {name}:', out)
        self.assertLessEqual(os.path.getsize(os.path.join(self.box.log, name)), 1024 * 1024)
        snap = json.loads(self.box.read(name))
        self.assertEqual(set(snap), {'kind', 'triggers', 't', 'trimmed'})
        self.assertEqual((snap['kind'], snap['trimmed']), ('trigger', 'over the size cap'))
        self.assertEqual(sorted(snap['triggers']), ['3-1.4:data_lost', '3-1.4:registration_lost'])
        # The stub takes its slot at once, and its follow-up comes FOLLOWUP_S later, not before.
        writes = lambda: len(jload(os.path.join(self.box.run_dir, 'state.json'))['writes'])
        self.assertEqual(writes(), 1)
        for _ in range(3):
            self.box.tick()
            self.assertEqual((writes(), len(self.box.snapshots('followup'))), (1, 0))
        self.box.tick()
        self.assertEqual((writes(), len(self.box.snapshots('followup'))), (2, 1))

    def test_directory_over_four_mib_drops_oldest_by_sequence(self):
        # Five 900 KiB files (4.4 MiB). The oldest by sequence carries the newest
        # date and mtime, so only the sequence can put it first.
        paths = [self.box.seed(i, 900 * 1024, stamp=f'2026120{9 - i}T000000Z') for i in range(1, 6)]
        for i, p in enumerate(paths):
            os.utime(p, (2_000_000_000 - i, 2_000_000_000 - i))
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual([n[:6] for n in names], ['000002', '000003', '000004', '000005', '000006'])
        total = sum(os.path.getsize(os.path.join(self.box.log, n)) for n in names)
        self.assertLessEqual(total, 4 * 1024 * 1024)

    def test_keep_files_boundary(self):
        for i in range(1, 30):
            self.box.seed(i)
        self.box.tick()
        self.box.dell(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual((len(names), names[0][:6], names[-1][:6]), (30, '000001', '000030'))
        self.box.fm(reg='searching', state='enabled')
        self.box.tick()
        names = self.box.snapshots()
        self.assertEqual((len(names), names[0][:6], names[-1][:6]), (30, '000002', '000031'))

    def test_prune_keeps_the_newest_file_even_alone_over_the_cap(self):
        mod = load_module()
        mod.LOG_DIR = self.box.log
        old = self.box.seed(1, 10)
        new = self.box.seed(2, mod.KEEP_BYTES + 1)
        mod.prune()
        self.assertEqual((os.path.exists(old), os.path.exists(new)), (False, True))

    # modem_missing: a known modem on USB that ModemManager does not list.

    def test_modem_missing_fires_once_on_the_fourth_sample(self):
        self.box.set_list(0)                                # the FM350 on 3-1.3 never shows up
        outs = [self.box.tick() for _ in range(9)]
        # The first sample has no previous one, so counting starts on the second.
        self.assertEqual([i for i, o in enumerate(outs) if '3-1.3:modem_missing' in o], [4])
        self.assertIn('capture 000001-', outs[4])
        snap = json.loads(self.box.read(self.box.snapshots('trigger')[0]))
        self.assertEqual(snap['triggers'], ['3-1.3:modem_missing'])
        self.assertEqual(snap['modems']['3-1.3']['deep'], {})
        self.assertEqual(snap['modems']['3-1.3']['usb_tree']['device']['id'], '0e8d:7127')
        self.assertEqual(set(snap['modems']), {'3-1.3'})

    def test_modem_missing_count_restarts_when_listed_or_mm_down(self):
        self.box.tick()
        self.box.set_list(0)
        outs = [self.box.tick() for _ in range(3)]
        self.box.set_list(0, 1)                             # listed again before the 4th sample
        outs.append(self.box.tick())
        self.box.set_list(0)
        outs += [self.box.tick() for _ in range(3)]
        open(os.path.join(self.box.mm, 'down'), 'w').close()
        outs.append(self.box.tick())                        # ModemManager down: no count
        os.unlink(os.path.join(self.box.mm, 'down'))
        outs += [self.box.tick() for _ in range(4)]         # first sample back has no mm_ok before it
        self.assertEqual([i for i, o in enumerate(outs) if '3-1.3:modem_missing' in o], [])
        outs.append(self.box.tick())
        self.assertIn('3-1.3:modem_missing', outs[-1])

    def test_modem_missing_waits_for_boot_probing(self):
        self.box.set_list(0)
        uptime = os.path.join(self.box.proc, 'uptime')
        outs = []
        for up in (90, 120, 150, 179, 180, 210, 240, 270):
            Box.write(uptime, f'{up}.00 100.00')
            outs.append(self.box.tick())
        self.assertEqual([i for i, o in enumerate(outs) if '3-1.3:modem_missing' in o], [7])

    def test_no_modem_missing_for_a_modem_in_an_abnormal_usb_mode(self):
        self.box.tick()
        self.box.set_list(0)
        self.box.usb('3-1.3', '0e8d', '7101', devnum='6')
        outs = [self.box.tick() for _ in range(8)]
        self.assertIn('3-1.3:abnormal_usb_mode', outs[0])
        self.assertFalse(any('3-1.3:modem_missing' in o for o in outs))


class Rates:
    """main()'s order of work, without the box: plan, write the trigger file,
    queue its follow-up, then write every due follow-up as one file."""

    def __init__(self):
        self.mod = load_module()
        self.state = {'last': {}, 'writes': [], 'followups': []}
        self.files = []

    def run(self, t, fired=(), followup_after=None):
        got, _ = self.mod.plan(self.state, list(fired), t)
        if got:
            self.files.append(t)
            self.state['writes'].append(t)
            self.state['followups'].append({'due': t + (followup_after or 120), 'fired': got})
        due = [f for f in self.state['followups'] if f['due'] <= t]
        self.state['followups'] = [f for f in self.state['followups'] if f['due'] > t]
        if due:
            self.files.append(t)
            self.state['writes'].append(t)
        return got

    def busiest_hour(self):
        return max(sum(1 for x in self.files if s <= x < s + 3600) for s in self.files)


class RateTest(unittest.TestCase):
    def test_per_key_window_and_hourly_file_budget(self):
        r = Rates()
        three = [('3-1.4', 'registration_lost'), ('3-1.4', 'data_lost'), ('*', 'all_unregistered')]
        self.assertEqual(r.run(0, three), three)
        self.assertEqual(len(r.state['followups']), 1)       # one file plus its follow-up
        r.run(120)
        self.assertEqual(r.run(599, [('3-1.4', 'data_lost')]), [])
        self.assertEqual(r.run(600, [('3-1.4', 'data_lost')]), [('3-1.4', 'data_lost')])
        got = [bool(r.run(700 + i, [(f'3-1.{i}', 'usb_gone')])) for i in range(4)]
        self.assertEqual(got, [True, True, False, False])
        for t in (720, 820, 821):                            # each follow-up on its own run
            r.run(t)
        self.assertEqual(len(r.files), 8)
        self.assertFalse(r.run(3601, [('3-1.9', 'usb_gone')]))   # 120 and 600 to 900 still count
        self.assertTrue(r.run(3721, [('3-1.9', 'usb_gone')]))    # the first incident aged out

    def test_late_followups_count_when_written(self):
        # A follow-up written late must still count in the hour after it: a
        # trigger at 0 whose follow-up comes at 240, then incidents from 3600.
        r = Rates()
        r.run(0, [('3-1.4', 'data_lost')], followup_after=240)
        r.run(240)
        for i, t in enumerate((3600, 3630, 3660, 3690)):
            r.run(t, [(f'3-1.{i}', 'usb_gone')])
        for t in range(3700, 4000, 30):
            r.run(t)
        self.assertLessEqual(r.busiest_hour(), 8)
        self.assertEqual(len(r.files), 8)

    def test_hourly_cap_holds_under_random_incidents(self):
        import random
        rnd = random.Random(4404)
        for _ in range(50):
            r = Rates()
            for t in range(0, 4 * 3600, 30):
                fired = [(f'3-1.{rnd.randrange(4)}', 'usb_gone')] if rnd.random() < 0.3 else []
                r.run(t, fired, followup_after=rnd.choice((120, 150, 240, 600)))
            self.assertLessEqual(r.busiest_hour(), 8)

    def test_a_cooled_trigger_among_hot_ones_still_snapshots_alone(self):
        plan = load_module().plan
        state = {'last': {}, 'writes': [], 'followups': []}
        plan(state, [('3-1.4', 'data_lost')], 0)
        self.assertEqual(plan(state, [('3-1.4', 'data_lost'), ('3-1.4', 'connect_error')], 30),
                         ([('3-1.4', 'connect_error')], []))

    def test_errors_compared_per_bearer_and_apn(self):
        new_errors = load_module().new_errors
        before = [{'path': '0', 'apn': 'a', 'error': 'Failure'}]
        after = before + [{'path': '1', 'apn': 'b', 'error': 'Failure'}]
        self.assertEqual([x['path'] for x in new_errors(before, after)], ['1'])

    def test_time_budget_skips_commands(self):
        mod = load_module()
        mod.DEADLINE = 0
        rc, out = mod.run(['true'])
        self.assertEqual(rc, 124)
        self.assertIn('budget', out)

    def test_journal_read_holds_only_the_tail(self):
        mod = load_module()
        rc, out = mod.run_tail([sys.executable, '-c', 'print("a" * 3000000); print("b" * 50); print("end")'],
                               10, 4096)
        self.assertEqual(rc, 0)
        self.assertLessEqual(len(out.encode('utf-8')), 4096)
        self.assertEqual(out, 'b' * 50 + '\nend\n')

    def test_journal_read_stops_at_its_timeout(self):
        mod = load_module()
        rc, out = mod.run_tail([sys.executable, '-c', 'import time; print("x", flush=True); time.sleep(30)'],
                               1, 4096)
        self.assertNotEqual(rc, 0)
        self.assertEqual(out, 'x\n')

    def test_a_snapshot_stays_under_its_size_cap(self):
        mod = load_module()
        mod.SNAP_BYTES = 4096
        noise = os.urandom(8192).hex()
        snap = {'kind': 'trigger', 'triggers': ['3-1.4:data_lost'], 't': 1, 'modems': {},
                'ring': [{'n': i} for i in range(120)], 'journal': {'kernel': noise}}
        data = mod.packed(snap)
        self.assertLessEqual(len(data), 4096)
        got = json.loads(gzip.decompress(data))
        self.assertEqual((got['journal'], len(got['ring']), got['trimmed']), ({}, 6, 'over the size cap'))
        snap['modems'] = {'3-1.4': {'deep': {'signal': noise}}}
        got = json.loads(gzip.decompress(mod.packed(snap)))
        self.assertEqual(set(got), {'kind', 'triggers', 't', 'trimmed'})
        small = dict(snap, modems={}, journal={'kernel': 'usb 3-1.4: reset'})
        self.assertNotIn('trimmed', json.loads(gzip.decompress(mod.packed(small))))

    def test_tail_bytes_counts_utf8_bytes(self):
        tail = load_module().tail_bytes
        text = ('\u00e9' * 100 + '\n') * 1000
        self.assertLessEqual(len(tail(text, 4096).encode('utf-8')), 4096)
        self.assertTrue(tail(text, 4096).startswith('\u00e9'))


class RedactTest(unittest.TestCase):
    def test_redact(self):
        r = load_module().redact
        cases = {
            'imei 357000000000017 own +1 512 555 0123': 'imei <redacted> own <redacted>',
            "Location Area Code: '0x1234'": 'Location Area Code: <redacted>',
            'addr 2607:fb90:1234:5678::1 local fe80::1': 'addr 2607:fb90:x local fe80::1',
            'a 10.20.30.40 b 203.0.113.7 c 192.0.0.2': 'a 10.20.30.40 b 203.0.x.x c 192.0.0.2',
            'gw 192.0.43.8 end': 'gw 192.0.x.x end',
            'peer 203.0.113.12.': 'peer 203.0.x.x.',
            'TAC=0x4567 Cell ID=0x7654321': 'TAC= <redacted>',
            'call (202) 555-0123 or 202-555-0199': 'call <redacted> or <redacted>',
            'call (202) 555-0123.': 'call <redacted>.',
            'number 202.555.0123, then': 'number <redacted>, then',
            'serving cell id changed to 0x1a2b3c': 'serving cell id changed to <redacted>',
            'usb 3-1.4: new high-speed USB device number 4 using xhci-hcd': 'usb 3-1.4: new high-speed USB device number 4 using xhci-hcd',
            'fw 11.617.05.00.00 rev 1.024.0123': 'fw 11.617.05.00.00 rev 1.024.0123',
            '2026-12-01T16:51:36.000+0000 fw 81600.0000.00.29.18.01': '2026-12-01T16:51:36.000+0000 fw 81600.0000.00.29.18.01',
            'mac 00:11:22:33:44:55 op 310260': 'mac 00:11:22:33:44:55 op 310260',
        }
        for given, want in cases.items():
            self.assertEqual(r(given), want, given)

    def test_ten_digit_quantities_stay_and_phone_numbers_go(self):
        r = load_module().redact
        kept = [
            # mbimcli on a DW5821e: a 10-digit downlink speed.
            "\t        Downlink speed: '1200000000 bps'",
            "\t          Uplink speed: '150000000 bps'",
            'rate 2500000000 bit/s',
            'link 1000000000bps',
            'counter 12345678901 bytes',
            'rx_bytes=12345678901 tx_packets: 2025550123',
            'rx_packets     = 2025550123',                 # aligned counter output
            'bearer.stats.bytes-rx                     : 12345678901',
            '        RX packets 1234567890  bytes 12345678901 (11.4 GiB)',
            '        TX packets 2025550123  errors 0  dropped 0',
            '"downlink_speed": 2025550123',
            "bitrate='4294967296'",
            # NetworkManager stamps each line with epoch seconds and a fraction.
            '<info>  [1766129334.4562] device (ttyUSB7): state change',
        ]
        for text in kept:
            self.assertEqual(r(text), text, text)
        redacted = {
            'own number 5125550123': 'own number <redacted>',
            'callback 2025550123.': 'callback <redacted>.',
            'msisdn: 15125550123': 'msisdn: <redacted>',
            'from +15125550123 bps': 'from <redacted> bps',      # a + always means a number
            'sim 89012601234567890123F bytes': 'sim <redacted> bytes',
            'number 310260123456789 then': 'number <redacted> then',
            'peer 2025550123 at speed 1200000000 bps': 'peer <redacted> at speed 1200000000 bps',
            'call (202) 555-0123 at 1200000000 bps': 'call <redacted> at 1200000000 bps',
            'imsi 310260123456789 bytes': 'imsi <redacted> bytes',
            'phone 2025550123 bps': 'phone <redacted> bps',
            # Digits that only sit near a quantity word, or that are part of a name.
            'bitrate 4294967296': 'bitrate <redacted>',
            "connection 'high-speed-2025550123'": "connection 'high-speed-<redacted>'",
            "starting connection 'SIM-89012601234567890123.5G'": "starting connection 'SIM-<redacted>.5G'",
            'apn : 310260123456789.5g.example': 'apn : <redacted>.5g.example',
            'sim 2025550123.5 here': 'sim <redacted>.5 here',
            '[2025550123.4562] not an epoch': '[<redacted>.4562] not an epoch',
            "starting connection 'High-Speed:    2025550123-5G'": "starting connection 'High-Speed:    <redacted>-5G'",
            "starting connection 'High-Speed: 2025550123'": "starting connection 'High-Speed: <redacted>'",
            "connection 'RX packets 2025550123'": "connection 'RX packets <redacted>'",
            'own 2025550123\nbytes 5': 'own <redacted>\nbytes 5',
        }
        for given, want in redacted.items():
            self.assertEqual(r(given), want, given)

    def test_snapshot_keeps_the_speed_and_masks_the_number(self):
        box = Box(tempfile.mkdtemp(prefix='modem-capture.'))
        self.addCleanup(shutil.rmtree, box.root)
        with open(os.path.join(box.bin, 'mbimcli'), 'a') as fh:
            fh.write("print(\"          Downlink speed: '1200000000 bps'\")\n"
                     "print('       Callback number: 5125550123')\n"
                     "print(\"  Activation: starting connection 'SIM-89012601234567890123.5G'\")\n"
                     "print('                   APN: 310260123456789.5g.example')\n")
        Box.write(os.path.join(box.mm, 'bigjournal'),
                  "2026-12-01T16:51:37.000000+0000 box NetworkManager[700]: <info>  [1766129334.4562] "
                  "device (wwan0): Activation: starting connection 'SIM-89012601234567890123.5G'")
        box.tick()
        box.dell(reg='searching', state='enabled')
        box.tick()
        snap = json.loads(box.read(box.snapshots('trigger')[0]))
        journal = json.dumps(snap['journal'])
        self.assertIn('[1766129334.4562]', journal)
        self.assertIn("connection 'SIM-<redacted>.5G'", journal)
        self.assertNotIn('89012601234567890123', journal)
        deep = snap['modems']['3-1.4']['deep']
        text = deep['query-packet-service-state']
        self.assertIn("Downlink speed: '1200000000 bps'", text)
        self.assertIn('Callback number: <redacted>', text)
        self.assertIn("connection 'SIM-<redacted>.5G'", text)
        self.assertIn('APN: <redacted>.5g.example', text)
        for secret in ('5125550123', '89012601234567890123', '310260123456789'):
            self.assertNotIn(secret, json.dumps(deep))

    def test_parse_kv(self):
        kv = load_module().parse_kv(textwrap.dedent('''\
            modem.generic.ports.length : 2
            modem.generic.ports.value[1] : cdc-wdm0 (mbim)
            modem.generic.ports.value[2] : wwan0 (net)
            modem.generic.state : failed
            modem.generic.sim : --
            modem.generic.bearers : --
            bearer.ipv6-config.address : 2607:fb90::1
            '''))
        self.assertEqual(kv['modem.generic.ports'], ['cdc-wdm0 (mbim)', 'wwan0 (net)'])
        self.assertIsNone(kv['modem.generic.sim'])
        self.assertEqual(kv['bearer.ipv6-config.address'], '2607:fb90::1')
        self.assertNotIn('modem.generic.ports.length', kv)
        as_list = load_module().as_list
        self.assertEqual(as_list(kv, 'modem.generic.bearers'), [])
        self.assertEqual(as_list(kv, 'modem.generic.missing'), [])
        self.assertEqual(as_list({'k': 'one'}, 'k'), ['one'])


if __name__ == '__main__':
    unittest.main(verbosity=1)

#!/usr/bin/python3
"""Record what a cellular modem was doing when it stopped carrying data.

Why: a modem that drops registration, loses its data bearer or falls off USB on
a box in the field usually recovers or gets rebooted before anyone looks, and a
reboot takes the evidence with it (ModemManager's view, the bearer's last
connection error, the USB tree). The journal keeps ModemManager's own state
messages, but keyed by modem index only, without the USB port, the bearer
error, the board voltage or whether a stream was live.

ceralive-modem-capture.timer runs this script every 30 s. Each run:

  1. Samples every modem ModemManager lists (`mmcli -K`, read only: no AT
     command, no hold, no reset), keyed by USB port: state, registration,
     packet service, access technology, signal, operator code, SIM present,
     and each bearer's connected flag and last connection error. It adds the
     USB id, speed and device number from sysfs, known modem USB ids that are
     present but missing from ModemManager, the hottest thermal zone, the input
     voltage on a ROCK 5B board, and whether a stream is live.
  2. Keeps the last RING_SAMPLES samples (about an hour) in RAM under
     /run/ceralive/modem-capture. Nothing here survives a reboot.
  3. Prints one line to the journal when a modem's state tuple changes. These
     lines are few, persist across reboots and ride along in support bundles.
  4. When a trigger fires (TRIGGERS below), writes a gzip JSON snapshot to
     /var/log/ceralive/modem-capture: the ring, deeper read-only queries for
     the affected modem (signal, MBIM or QMI registration and packet service
     through the ModemManager proxy), the sysfs USB tree of its port, and
     short kernel, ModemManager and NetworkManager journal excerpts. A smaller
     follow-up snapshot is written FOLLOWUP_S later.

Limits: one snapshot per port and trigger per RATE_PER_KEY_S, at most
RATE_GLOBAL_PER_H per hour, at most KEEP_FILES files and KEEP_BYTES on disk
(oldest removed first). Every command has a timeout; journal excerpts are
capped. Identifiers are masked before anything is written (IMEI, IMSI, ICCID,
phone numbers, cell and area ids, public addresses).

`touch /data/ceralive/modem-capture.disabled` stops sampling and snapshots.
"""

import glob
import gzip
import json
import os
import re
import subprocess
import sys
import time

ENV = os.environ.get
RUN_DIR = ENV('CERALIVE_MODEM_CAPTURE_RUN', '/run/ceralive/modem-capture')
LOG_DIR = ENV('CERALIVE_MODEM_CAPTURE_LOG', '/var/log/ceralive/modem-capture')
DISABLED = ENV('CERALIVE_MODEM_CAPTURE_DISABLED', '/data/ceralive/modem-capture.disabled')
SYSFS = ENV('CERALIVE_MODEM_CAPTURE_SYSFS', '/sys')
PROC = ENV('CERALIVE_MODEM_CAPTURE_PROC', '/proc')

RING_SAMPLES = 120
UNREGISTERED_LONG = 10      # samples (about 5 min) with a SIM and no registration
MISSING_SAMPLES = 2         # samples a known modem is on USB but not in ModemManager
RATE_PER_KEY_S = 600
RATE_GLOBAL_PER_H = 6
FOLLOWUP_S = 120
KEEP_FILES = 30
KEEP_BYTES = 4 * 1024 * 1024
EXCERPT_BYTES = 64 * 1024
EXCERPT_S = 15 * 60
CMD_TIMEOUT_S = 5

# USB ids of the modems the image supports, and the modes that mean trouble.
KNOWN_USB = {
    '2c7c:0801': 'RM520N',
    '2c7c:0800': 'RM5xx',
    '0e8d:7126': 'FM350-GL',
    '0e8d:7127': 'FM350-GL',
    '0e8d:7101': 'FM350-GL exception mode',
    '413c:81d7': 'DW5821e',
    '413c:81d6': 'DW5821e fastboot',
}
ABNORMAL_USB = {'0e8d:7101', '413c:81d6'}

REGISTERED = {'home', 'roaming'}
DATA_STATES = {'connected'}
TRIGGERS = (
    'registration_lost', 'data_lost', 'connect_error', 'modem_gone', 'usb_gone',
    'usb_reenumerated', 'modem_missing', 'abnormal_usb_mode', 'all_unregistered',
    'unregistered_long', 'mm_unavailable',
)
# Kernel lines kept in a snapshot: USB and modem drivers, plus Type-C power, over-current, voltage and thermal.
KERNEL_KEEP = re.compile(r'usb|xhci|ehci|cdc|option|qmi|mbim|wwan|rndis|mhi|t7xx|ttyUSB'
                         r'|fusb302|tcpm|typec|over-?current|voltage|brownout|thermal', re.I)


def now():
    return float(ENV('CERALIVE_MODEM_CAPTURE_NOW') or time.time())


def run(argv, timeout=CMD_TIMEOUT_S):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, errors='replace',
                           timeout=timeout, check=False)
        return p.returncode, p.stdout + p.stderr
    except (OSError, subprocess.SubprocessError) as exc:
        return 127, f'{argv[0]}: {exc.__class__.__name__}'


def readf(path, default=None):
    try:
        with open(path, encoding='utf-8', errors='replace') as fh:
            return fh.read().strip()
    except OSError:
        return default


def parse_kv(text):
    """mmcli -K output -> dict; `x.value[N]` keys become lists, `--` is None."""
    out = {}
    for line in text.splitlines():
        key, sep, val = line.partition(':')
        if not sep:
            continue
        key, val = key.strip(), val.strip()
        val = None if val in ('', '--') else val
        m = re.fullmatch(r'(.+)\.value\[\d+\]', key)
        if m:
            if val is not None:
                out.setdefault(m.group(1), []).append(val)
        elif not key.endswith('.length'):
            out[key] = val
    return out


IMSI_LIKE = re.compile(r'(?<![0-9A-Za-z])\+?\d{10,}[Ff]?(?![0-9A-Za-z])')
PHONE = re.compile(r'\+\d[\d ().-]{7,}\d')
CELL_KEY = re.compile(r'^(.*\b(imei|imsi|iccid|equipment-identifier|own-numbers|msisdn|'
                      r'cell[ _-]?id|tracking[ _-]?area|location[ _-]?area|lac|tac|eid|serialnumber)\b[^:=]*[:=]).*$',
                      re.I | re.M)
IPV4 = re.compile(r'(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])')
IPV6 = re.compile(r'(?<![0-9A-Fa-f:.])[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![0-9A-Fa-f:])')


def _mask_v4(m):
    a, b = int(m.group(1)), int(m.group(2))
    special = (a in (10, 127) or (a, b) in ((192, 168), (169, 254), (192, 0))
               or (a == 100 and 64 <= b <= 127) or (a == 172 and 16 <= b <= 31))
    return m.group(0) if special else f'{a}.{b}.x.x'


def _mask_v6(m):
    addr = m.group(0)
    groups = addr.split(':')
    if ('::' not in addr and len(groups) < 8) or addr.lower().startswith(('fe80', 'fd')):
        return addr     # a clock time, a MAC address, or a local address
    return ':'.join(groups[:2]).lower() + ':x'


def redact(text):
    text = CELL_KEY.sub(r'\1 <redacted>', text)
    text = PHONE.sub('<redacted>', text)
    text = IMSI_LIKE.sub('<redacted>', text)
    text = IPV4.sub(_mask_v4, text)
    return IPV6.sub(_mask_v6, text)


def redact_obj(obj):
    if isinstance(obj, str):
        return redact(obj)
    if isinstance(obj, list):
        return [redact_obj(v) for v in obj]
    if isinstance(obj, dict):
        return {k: v if k == 'boot' else redact_obj(v) for k, v in obj.items()}
    return obj


def usb_info(port):
    base = os.path.join(SYSFS, 'bus/usb/devices', port)
    vid, pid = readf(f'{base}/idVendor'), readf(f'{base}/idProduct')
    if not vid:
        return None
    return {'id': f'{vid}:{pid}', 'speed': readf(f'{base}/speed'), 'devnum': readf(f'{base}/devnum')}


def known_usb():
    found = {}
    for dev in sorted(glob.glob(os.path.join(SYSFS, 'bus/usb/devices/*'))):
        port = os.path.basename(dev)
        info = usb_info(port) if ':' not in port else None
        if info and info['id'] in KNOWN_USB:
            found[port] = dict(info, name=KNOWN_USB[info['id']])
    return found


def streaming():
    for comm in glob.glob(os.path.join(PROC, '[0-9]*/comm')):
        if readf(comm) == 'srtla_send':
            return True
    return False


def board_extras():
    extras = {}
    temps = [readf(p) for p in glob.glob(os.path.join(SYSFS, 'class/thermal/thermal_zone*/temp'))]
    temps = [int(t) for t in temps if t and t.lstrip('-').isdigit()]
    if temps:
        extras['temp_c'] = round(max(temps) / 1000, 1)
    if 'ROCK 5B' in (readf(os.path.join(PROC, 'device-tree/model'), '') or ''):
        for name in glob.glob(os.path.join(SYSFS, 'bus/iio/devices/*/name')):
            if readf(name) in ('fec10000.adc', 'fec10000.saradc'):
                d = os.path.dirname(name)
                try:
                    raw = float(readf(f'{d}/in_voltage6_raw'))
                    scale = float(readf(f'{d}/in_voltage_scale'))
                    extras['vin_mv'] = round(raw * scale * 13.2)   # J9 divider
                except (TypeError, ValueError):
                    pass
    return extras


def sample_modem(dbus_path):
    rc, out = run(['mmcli', '-m', dbus_path, '-K'])
    if rc:
        return None
    kv = parse_kv(out)
    physdev = kv.get('modem.generic.physdev') or kv.get('modem.generic.device') or ''
    port = os.path.basename(physdev) or f"mm{dbus_path.rsplit('/', 1)[-1]}"
    bearers = []
    for bpath in kv.get('modem.generic.bearers', []):
        brc, bout = run(['mmcli', '-b', bpath, '-K'])
        if brc:
            continue
        b = parse_kv(bout)
        bearers.append({
            'connected': b.get('bearer.status.connected') == 'yes',
            'apn': b.get('bearer.properties.apn'),
            'error': b.get('bearer.status.connection-error.name'),
            'error_message': b.get('bearer.status.connection-error.message'),
        })
    ports = kv.get('modem.generic.ports', [])
    return {
        'port': port, 'mm_index': dbus_path.rsplit('/', 1)[-1],
        'model': kv.get('modem.generic.model'), 'plugin': kv.get('modem.generic.plugin'),
        'control': next((p.split()[0] for p in ports if p.endswith(('(mbim)', '(qmi)'))), None),
        'control_type': next((p.split()[1].strip('()') for p in ports if p.endswith(('(mbim)', '(qmi)'))), None),
        'state': kv.get('modem.generic.state'), 'failed': kv.get('modem.generic.state-failed-reason'),
        'power': kv.get('modem.generic.power-state'),
        'tech': ','.join(kv.get('modem.generic.access-technologies', [])) or None,
        'signal': kv.get('modem.generic.signal-quality.value'),
        'reg': kv.get('modem.3gpp.registration-state'), 'ps': kv.get('modem.3gpp.packet-service-state'),
        'operator': kv.get('modem.3gpp.operator-code'), 'sim': bool(kv.get('modem.generic.sim')),
        'bearers': bearers, 'usb': usb_info(port),
    }


def take_sample():
    s = {'t': round(now(), 1), 'boot': readf(os.path.join(PROC, 'sys/kernel/random/boot_id')),
         'streaming': streaming(), 'modems': {}}
    s.update(board_extras())
    rc, out = run(['mmcli', '-L', '-K'])
    s['mm_ok'] = rc == 0
    for path in (parse_kv(out).get('modem-list', []) if rc == 0 else []):
        m = sample_modem(path)
        if m:
            s['modems'][m['port']] = m
    s['usb_known'] = known_usb()
    return s


def tuple_of(m):
    b = m['bearers']
    return [m['state'], m['reg'], m['ps'], any(x['connected'] for x in b),
            next((x['error'] for x in b if x['error']), None), m['tech'], m['operator']]


def detect(prev, cur, state):
    """Return [(port or '*', trigger)] for this sample; updates counters in state."""
    fired = []
    prev = prev or {}
    if prev.get('mm_ok') and not cur['mm_ok']:
        fired.append(('*', 'mm_unavailable'))
    lost = []
    pmods = prev.get('modems', {})
    for port, m in cur['modems'].items():
        p = pmods.get(port)
        n = state['unreg'].get(port, 0) + 1 if m['sim'] and m['reg'] not in REGISTERED else 0
        state['unreg'][port] = n
        if n == UNREGISTERED_LONG:
            fired.append((port, 'unregistered_long'))
        if not p:
            continue
        if p['reg'] in REGISTERED and m['reg'] not in REGISTERED:
            fired.append((port, 'registration_lost'))
            lost.append(port)
        if p['state'] in DATA_STATES and m['state'] not in DATA_STATES:
            fired.append((port, 'data_lost'))
        perr = {x['error'] for x in p['bearers']}
        if any(x['error'] and x['error'] not in perr for x in m['bearers']):
            fired.append((port, 'connect_error'))
    for k in [k for k in state['unreg'] if k not in cur['modems']]:
        del state['unreg'][k]
    if len(lost) >= 2:
        fired.append(('*', 'all_unregistered'))
    if cur['mm_ok']:
        fired += [(port, 'modem_gone') for port in pmods if port not in cur['modems']]
    pusb, cusb = prev.get('usb_known', {}), cur['usb_known']
    for port, u in pusb.items():
        if port not in cusb:
            fired.append((port, 'usb_gone'))
    for port, u in cusb.items():
        p = pusb.get(port)
        if u['id'] in ABNORMAL_USB and (not p or p['id'] != u['id']):
            fired.append((port, 'abnormal_usb_mode'))
        elif p and (p['devnum'], p['id']) != (u['devnum'], u['id']):
            fired.append((port, 'usb_reenumerated'))
        n = state['missing'].get(port, 0) + 1 if cur['mm_ok'] and port not in cur['modems'] \
            and u['id'] not in ABNORMAL_USB else 0
        state['missing'][port] = n
        if n == MISSING_SAMPLES:
            fired.append((port, 'modem_missing'))
    for k in [k for k in state['missing'] if k not in cusb]:
        del state['missing'][k]
    return fired


def allowed(state, port, trig, t):
    key = f'{port}:{trig}'
    if t - state['last'].get(key, -1e12) < RATE_PER_KEY_S:
        return False
    state['recent'] = [x for x in state['recent'] if t - x < 3600]
    if len(state['recent']) >= RATE_GLOBAL_PER_H:
        return False
    state['last'][key] = t
    state['recent'].append(t)
    return True


def excerpt(argv, since, filt=None):
    rc, out = run(argv + [f'--since=@{int(since)}', '--no-pager', '-o', 'short-iso-precise',
                          '-n', '4000'], timeout=10)
    lines = [ln for ln in out.splitlines() if not filt or filt.search(ln)]
    text = '\n'.join(lines)
    return text[-EXCERPT_BYTES:] if len(text) > EXCERPT_BYTES else text


def usb_tree(port):
    base = os.path.join(SYSFS, 'bus/usb/devices', port)
    tree = {'device': usb_info(port), 'hubs': [], 'interfaces': []}
    parts = port.split('.')
    for i in range(len(parts) - 1, 0, -1):
        hub = '.'.join(parts[:i])
        tree['hubs'].append({'port': hub, 'speed': readf(os.path.join(SYSFS, 'bus/usb/devices', hub, 'speed'))})
    for intf in sorted(glob.glob(f'{base}:*')):
        drv = os.path.realpath(f'{intf}/driver') if os.path.exists(f'{intf}/driver') else None
        tree['interfaces'].append({
            'if': os.path.basename(intf),
            'class': '/'.join(readf(f'{intf}/bInterface{k}', '?') for k in ('Class', 'SubClass', 'Protocol')),
            'driver': os.path.basename(drv) if drv else None,
        })
    return tree


def deep(m):
    d = {}
    if m.get('mm_index') is not None:
        d['signal'] = run(['mmcli', '-m', m['mm_index'], '--signal-get', '-K'])[1][-4096:]
    dev = f"/dev/{m['control']}" if m.get('control') else None
    if dev and m.get('control_type') == 'mbim':
        for q in ('--query-registration-state', '--query-packet-service-state', '--query-signal-state'):
            d[q[2:]] = run(['mbimcli', '-p', '-d', dev, q])[1][-4096:]
    elif dev and m.get('control_type') == 'qmi':
        for q in ('--nas-get-serving-system', '--nas-get-system-info', '--wds-get-packet-service-status'):
            d[q[2:]] = run(['qmicli', '-p', '-d', dev, q])[1][-4096:]
    return d


def snapshot(kind, fired, cur, ring, prev, t):
    ports = sorted({p for p, _ in fired if p != '*'} or set(cur['modems']) | set((prev or {}).get('modems', {})))
    since = t - EXCERPT_S if kind == 'trigger' else t - FOLLOWUP_S - 60
    snap = {
        'kind': kind, 'triggers': [f'{p}:{tr}' for p, tr in fired], 't': t,
        'ring': ring if kind == 'trigger' else ring[-6:],
        'modems': {}, 'journal': {
            'kernel': excerpt(['journalctl', '-k'], since, KERNEL_KEEP),
            'modemmanager': excerpt(['journalctl', '-u', 'ModemManager.service'], since),
            'networkmanager': excerpt(['journalctl', '-u', 'NetworkManager.service'], since),
        },
    }
    for port in ports:
        m = cur['modems'].get(port) or (prev or {}).get('modems', {}).get(port) or {}
        snap['modems'][port] = {'usb_tree': usb_tree(port),
                                'deep': deep(m) if port in cur['modems'] else {}}
    name = f"{time.strftime('%Y%m%dT%H%M%SZ', time.gmtime(t))}-{kind}-{fired[0][1]}.json.gz"
    os.makedirs(LOG_DIR, exist_ok=True)
    tmp = os.path.join(LOG_DIR, f'.{name}.tmp')
    with gzip.open(tmp, 'wt', encoding='utf-8') as fh:
        json.dump(redact_obj(snap), fh, separators=(',', ':'))
    os.replace(tmp, os.path.join(LOG_DIR, name))
    prune()
    return name


def prune():
    files = sorted(glob.glob(os.path.join(LOG_DIR, '*.json.gz')))
    sizes = {f: os.path.getsize(f) for f in files}
    while files and (len(files) > KEEP_FILES or sum(sizes[f] for f in files) > KEEP_BYTES):
        os.unlink(files.pop(0))


def load(path, default):
    try:
        with open(path, encoding='utf-8') as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default


def save(path, obj):
    tmp = f'{path}.tmp'
    with open(tmp, 'w', encoding='utf-8') as fh:
        json.dump(obj, fh, separators=(',', ':'))
    os.replace(tmp, path)


def main():
    if os.path.exists(DISABLED):
        return 0
    os.makedirs(RUN_DIR, exist_ok=True)
    state_path, ring_path = os.path.join(RUN_DIR, 'state.json'), os.path.join(RUN_DIR, 'ring.json')
    state = load(state_path, {})
    for k, v in (('unreg', {}), ('missing', {}), ('last', {}), ('recent', []), ('followups', []),
                 ('tuples', {})):
        state.setdefault(k, v)
    ring = load(ring_path, [])
    cur = take_sample()
    prev = ring[-1] if ring and ring[-1].get('boot') == cur['boot'] else None
    ring = (ring + [redact_obj(cur)])[-RING_SAMPLES:]
    save(ring_path, ring)
    t = cur['t']

    for port, m in cur['modems'].items():
        tup = tuple_of(m)
        if state['tuples'].get(port) != tup:
            state['tuples'][port] = tup
            print(redact(f"modem {port} ({m['model']}, mm{m['mm_index']}): state={m['state']} "
                         f"reg={m['reg']} ps={m['ps']} data={tup[3]} error={tup[4]} "
                         f"tech={m['tech']} op={m['operator']} signal={m['signal']} "
                         f"usb={(m['usb'] or {}).get('speed')}/{(m['usb'] or {}).get('devnum')} "
                         f"streaming={cur['streaming']}"), flush=True)
    for port in [p for p in state['tuples'] if p not in cur['modems']]:
        del state['tuples'][port]
        print(f'modem {port}: gone from ModemManager', flush=True)

    fired = [f for f in detect(prev, cur, state) if allowed(state, f[0], f[1], t)]
    if fired:
        name = snapshot('trigger', fired, cur, ring, prev, t)
        print(f"capture {name}: {' '.join(f'{p}:{tr}' for p, tr in fired)}", flush=True)
        state['followups'].append({'due': t + FOLLOWUP_S, 'fired': fired})
    due = [f for f in state['followups'] if f['due'] <= t]
    state['followups'] = [f for f in state['followups'] if f['due'] > t][-4:]
    for f in due[:1]:
        name = snapshot('followup', [tuple(x) for x in f['fired']], cur, ring, prev, t)
        print(f'capture {name}: follow-up', flush=True)
    save(state_path, state)
    return 0


if __name__ == '__main__':
    sys.exit(main())

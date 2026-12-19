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

Limits: one snapshot per port and trigger per RATE_PER_KEY_S, and at most
RATE_GLOBAL_PER_H files in any hour counting follow-ups: files are counted when
they are written, and a trigger snapshot only goes ahead when it and every
pending follow-up, its own included, still fit. A trigger the cap refuses gets
a `capture refused` journal line instead, naming each port and trigger at most
once per RATE_PER_KEY_S. One file is at most SNAP_BYTES
(journal excerpts and older ring samples go first), and at most KEEP_FILES
files and KEEP_BYTES stay on disk, oldest by sequence number removed first. Cooldowns and
follow-ups run on the monotonic clock, so a wall-clock jump at NTP sync changes
nothing. Every command has a timeout and the whole run a RUN_BUDGET_S budget;
journal reads hold at most JOURNAL_KEEP bytes, and excerpts and query outputs
are capped in bytes. Identifiers are masked
before anything is cut or written (IMEI, IMSI, ICCID, phone numbers, cell and
area ids, public addresses); long digit runs that are clearly quantities (a
speed with its unit, a byte counter, a bracketed epoch timestamp) stay.

`touch /data/ceralive/modem-capture.disabled` stops sampling and snapshots.
"""

import glob
import gzip
import json
import os
import re
import select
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
MISSING_SAMPLES = 4         # samples (about 2 min) a known modem is on USB but not in ModemManager
MISSING_AFTER_BOOT_S = 180  # ModemManager is still probing before this much uptime
RATE_PER_KEY_S = 600
RATE_GLOBAL_PER_H = 8       # files per hour, follow-ups included
FOLLOWUP_S = 120
KEEP_FILES = 30
KEEP_BYTES = 4 * 1024 * 1024
SNAP_BYTES = KEEP_BYTES // 4   # one compressed snapshot
EXCERPT_BYTES = 64 * 1024   # per journal excerpt, after masking
QUERY_BYTES = 4096          # per deep query output, after masking
EXCERPT_S = 15 * 60
JOURNAL_LINES = 2000
JOURNAL_KEEP = 1024 * 1024  # raw journal bytes held while reading, newest kept
CMD_TIMEOUT_S = 5
JOURNAL_TIMEOUT_S = 6
RUN_BUDGET_S = 30           # the unit's TimeoutStartSec is 45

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


def mono():
    """Seconds since boot; steady across runs within one boot, unlike the wall clock."""
    return float(ENV('CERALIVE_MODEM_CAPTURE_MONO') or time.monotonic())


DEADLINE = time.monotonic() + RUN_BUDGET_S


def run(argv, timeout=CMD_TIMEOUT_S):
    left = DEADLINE - time.monotonic()
    if left < 1:
        return 124, f'{argv[0]}: skipped, run time budget spent'
    try:
        p = subprocess.run(argv, capture_output=True, text=True, errors='replace',
                           timeout=min(timeout, left), check=False)
        return p.returncode, p.stdout + p.stderr
    except (OSError, subprocess.SubprocessError) as exc:
        return 127, f'{argv[0]}: {exc.__class__.__name__}'


def run_tail(argv, timeout, keep):
    """Like run(), but holds only the last `keep` bytes of output while reading,
    so a journal with huge entries cannot fill the unit's memory."""
    left = DEADLINE - time.monotonic()
    if left < 1:
        return 124, f'{argv[0]}: skipped, run time budget spent'
    end = time.monotonic() + min(timeout, left)
    try:
        p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    except OSError as exc:
        return 127, f'{argv[0]}: {exc.__class__.__name__}'
    buf, cut = bytearray(), False
    with p:
        try:
            while True:
                wait = end - time.monotonic()
                if wait <= 0:
                    break
                ready, _, _ = select.select([p.stdout], [], [], wait)
                if not ready:
                    continue
                chunk = os.read(p.stdout.fileno(), 65536)
                if not chunk:
                    break
                buf += chunk
                if len(buf) > keep:
                    del buf[:len(buf) - keep]
                    cut = True
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()
    if cut:
        nl = buf.find(b'\n')
        del buf[:nl + 1 if nl >= 0 else 0]
    return p.returncode, buf.decode('utf-8', errors='replace')


def tail_bytes(text, limit):
    """The last `limit` UTF-8 bytes of text, starting at a line boundary when one is near."""
    raw = text.encode('utf-8')
    if len(raw) <= limit:
        return text
    cut = raw[-limit:]
    nl = cut.find(b'\n')
    if 0 <= nl < 512:
        cut = cut[nl + 1:]
    return cut.decode('utf-8', errors='ignore')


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


def as_list(kv, key):
    """A list value from parse_kv: `--` (empty) and absent give [], a lone value gives [value]."""
    v = kv.get(key)
    if isinstance(v, list):
        return v
    return [v] if v else []


# Ten or more digits in a row: an IMSI, IMEI, ICCID, or a phone number written
# without separators (a bare North American 2025550123). Kept when the context
# shows a quantity instead (QUANTITY_* below, see _mask_digits).
IMSI_LIKE = re.compile(r'(?<![0-9A-Za-z])\+?\d{10,}[Ff]?(?![0-9A-Za-z])')
# A unit right after the digits, on the same line ("Downlink speed: '1200000000 bps'").
QUANTITY_UNIT = re.compile(r"[ \t]*(?:[kKMG]i?)?(?:bps|bit/s|b/s|bits|bytes|octets|packets|pkts|Hz)\b")
# A speed, rate or counter field right before them: the label, then ':' or '=' with
# optional quotes and padding ("rx_bytes=12345678901", "rx_packets     = 2025550123",
# '"downlink_speed": 2025550123', "bearer.stats.bytes-rx : 12345678901"). A name that merely contains the word
# ("high-speed-2025550123") is no field.
QUANTITY_LABEL = re.compile(r'(?<![A-Za-z])(?:speed|(?:bit|baud)?rate|bandwidth|throughput|bytes|octets|packets)'
                            r'(?:[-_](?:rx|tx|in|out|up|down))?[\'"]?[ \t]*[:=][ \t]*[\'"]?[ \t]*$', re.I)
# An ifconfig-style counter row: "RX packets 1234567890  bytes 12345678901 (11.4 GiB)".
COUNTER_ROW = re.compile(r'^[ \t]*[RT]X\b[^\n\']*\b(?:packets|bytes|errors|dropped|overruns|frame|carrier|collisions)'
                         r'[ \t]+$')
# Characters that glue digits into a name or token (SIM-8901..., 2025550123-5G).
GLUE = frozenset('-_./@#')
# NetworkManager stamps each line with epoch seconds and a fraction: [1766129334.4562].
EPOCH_STAMP_END = re.compile(r'\.\d{1,9}\]')
# An identifier label right before them wins over any unit ("imsi 310260123456789 bytes").
ID_LABEL = re.compile(r'\b(?:imsi|imei|iccid|eid|msisdn|phone|number|tel)\b[^\w\n]{0,4}$', re.I)
PHONE = re.compile(r'\+\d[\d ().-]{7,}\d')
# North American numbers without a country code: (202) 555-0123, 202-555-0123, 202.555.0123.
PHONE_NANP = re.compile(r'(?<![\w.:/-])(?:\(\d{3}\) ?|\d{3}[ .-])\d{3}[ .-]\d{4}(?![\w:/-]|\.\w)')
# Everything after the FIRST identifier label on a line goes, so a later label
# (TAC=... Cell ID=...) cannot leave an earlier value behind.
CELL_KEY = re.compile(r'^(.*?\b(imei|imsi|iccid|equipment-identifier|own-numbers|msisdn|'
                      r'cell[ _-]?id|tracking[ _-]?area|location[ _-]?area|lac|tac|eid|serialnumber)\b[^:=\n]*[:=]).*$',
                      re.I | re.M)
# A cell or area id written as prose ("cell id changed to 0x1a2b3c").
CELL_WORDS = re.compile(r'\b(cell[ _-]?id|ci|eci|tac|lac|area[ _-]?code)\b(\W+(?:[a-z]+\W+){0,3}?)'
                        r'(?=[0-9A-Fa-fx]*\d)(?:0x)?[0-9A-Fa-f]{3,}\b', re.I)
IPV4 = re.compile(r'(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?!\d|\.\d)')
IPV6 = re.compile(r'(?<![0-9A-Fa-f:.])[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![0-9A-Fa-f:])')


def _mask_v4(m):
    a, b = int(m.group(1)), int(m.group(2))
    c = int(m.group(3))
    special = (a in (10, 127) or (a, b) in ((192, 168), (169, 254)) or (a, b, c) == (192, 0, 0)
               or (a == 100 and 64 <= b <= 127) or (a == 172 and 16 <= b <= 31))
    return m.group(0) if special else f'{a}.{b}.x.x'


def _mask_v6(m):
    addr = m.group(0)
    groups = addr.split(':')
    if ('::' not in addr and len(groups) < 8) or addr.lower().startswith(('fe80', 'fd')):
        return addr     # a clock time, a MAC address, or a local address
    return ':'.join(groups[:2]).lower() + ':x'


def _mask_digits(m):
    """Keep a long digit run that is plainly a quantity: a rate or size unit
    follows it on the same line, it is the value of a speed, rate or counter
    field or of an RX/TX counter row, or it is the seconds of a bracketed
    NetworkManager timestamp. Identifiers have none of these. A leading + or a
    trailing F (ICCID filler), an identifier label right before the digits, digits
    glued to a name on either side (SIM-..., ...-5G), or digits whose label sits
    inside a quoted name ('High-Speed: ...') always mean an identifier."""
    digits, text, start, end = m.group(0), m.string, m.start(), m.end()
    before = text[max(0, start - 40):start]
    if digits.startswith('+') or not digits[-1].isdigit() or ID_LABEL.search(before):
        return '<redacted>'
    # Epoch seconds start with 1 until 2033; a ten-digit North American number never does.
    if before.endswith('[') and len(digits) == 10 and digits[0] == '1' and EPOCH_STAMP_END.match(text, end):
        return digits
    if before[-1:] in GLUE or (text[end:end + 1] in GLUE and text[end + 1:end + 2].isalnum()):
        return '<redacted>'
    line = text[text.rfind('\n', 0, start) + 1:start]
    if QUANTITY_UNIT.match(text, end) or COUNTER_ROW.match(line):
        return digits
    label = QUANTITY_LABEL.search(line)
    if label and line.count("'", 0, label.start()) % 2 == 0:     # a field, not part of a quoted name
        return digits
    return '<redacted>'


def redact(text):
    text = CELL_KEY.sub(r'\1 <redacted>', text)
    text = CELL_WORDS.sub(r'\1\2<redacted>', text)
    text = PHONE.sub('<redacted>', text)
    text = PHONE_NANP.sub('<redacted>', text)
    text = IMSI_LIKE.sub(_mask_digits, text)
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


def uptime():
    try:
        return float((readf(os.path.join(PROC, 'uptime')) or '').split()[0])
    except (IndexError, ValueError):
        return None


def sample_modem(dbus_path):
    rc, out = run(['mmcli', '-m', dbus_path, '-K'])
    if rc:
        return None
    kv = parse_kv(out)
    physdev = kv.get('modem.generic.physdev') or kv.get('modem.generic.device') or ''
    port = os.path.basename(physdev) or f"mm{dbus_path.rsplit('/', 1)[-1]}"
    bearers = []
    for bpath in as_list(kv, 'modem.generic.bearers'):
        brc, bout = run(['mmcli', '-b', bpath, '-K'])
        if brc:
            # Still listed but unreadable (timeout, budget, a race): its status is
            # unknown, not down. main() carries the last known status forward.
            bearers.append({'path': bpath.rsplit('/', 1)[-1], 'connected': None,
                            'apn': None, 'error': None, 'error_message': None})
            continue
        b = parse_kv(bout)
        bearers.append({
            'path': bpath.rsplit('/', 1)[-1],
            'connected': b.get('bearer.status.connected') == 'yes',
            'apn': b.get('bearer.properties.apn'),
            'error': b.get('bearer.status.connection-error.name'),
            'error_message': b.get('bearer.status.connection-error.message'),
        })
    ports = as_list(kv, 'modem.generic.ports')
    return {
        'port': port, 'mm_index': dbus_path.rsplit('/', 1)[-1],
        'model': kv.get('modem.generic.model'), 'plugin': kv.get('modem.generic.plugin'),
        'control': next((p.split()[0] for p in ports if p.endswith(('(mbim)', '(qmi)'))), None),
        'control_type': next((p.split()[1].strip('()') for p in ports if p.endswith(('(mbim)', '(qmi)'))), None),
        'state': kv.get('modem.generic.state'), 'failed': kv.get('modem.generic.state-failed-reason'),
        'power': kv.get('modem.generic.power-state'),
        'tech': ','.join(as_list(kv, 'modem.generic.access-technologies')) or None,
        'signal': kv.get('modem.generic.signal-quality.value'),
        'reg': kv.get('modem.3gpp.registration-state'), 'ps': kv.get('modem.3gpp.packet-service-state'),
        'reject': kv.get('modem.3gpp.network-rejection-error'),
        'operator': kv.get('modem.3gpp.operator-code'), 'sim': bool(kv.get('modem.generic.sim')),
        'bearers': bearers, 'usb': usb_info(port),
    }


def take_sample():
    s = {'t': round(now(), 1), 'mono': round(mono(), 1),
         'uptime': uptime(), 'boot': readf(os.path.join(PROC, 'sys/kernel/random/boot_id')),
         'streaming': streaming(), 'modems': {}}
    s.update(board_extras())
    rc, out = run(['mmcli', '-L', '-K'])
    s['mm_ok'] = rc == 0
    for path in (as_list(parse_kv(out), 'modem-list') if rc == 0 else []):
        try:
            m = sample_modem(path)
        except Exception as exc:   # one odd modem must not cost the sample of the others
            print(f'modem {path.rsplit("/", 1)[-1]}: unreadable ({exc.__class__.__name__})', flush=True)
            continue
        if m:
            s['modems'][m['port']] = m
    s['usb_known'] = known_usb()
    return s


def tuple_of(m):
    b = m['bearers']
    return [m['state'], m['reg'], m['ps'], any(x['connected'] for x in b),
            next((x['error'] for x in b if x['error']), None), m['tech'], m['operator']]


def carry_unknown(prev, cur):
    """A bearer whose status could not be read keeps its status from the last
    sample, so a skipped query neither fires data_lost nor hides a later drop."""
    pmods = (prev or {}).get('modems', {})
    for port, m in cur['modems'].items():
        known = {x.get('path'): x for x in pmods.get(port, {}).get('bearers', [])}
        for x in m['bearers']:
            if x['connected'] is None:
                old = known.get(x['path'], {})
                x.update(connected=bool(old.get('connected')), apn=old.get('apn'),
                         error=old.get('error'), error_message=old.get('error_message'), unread=True)


def new_errors(before, after):
    """Connection errors in `after` that `before` did not show for the same bearer."""
    seen = {(x.get('path'), x.get('apn'), x['error']) for x in before}
    return [x for x in after if x['error'] and (x.get('path'), x.get('apn'), x['error']) not in seen]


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
            # A modem that appeared during this boot (after a re-probe) with a
            # connection error already set: that error is new to us.
            if prev and new_errors([], m['bearers']):
                fired.append((port, 'connect_error'))
            continue
        if p['reg'] in REGISTERED and m['reg'] not in REGISTERED:
            fired.append((port, 'registration_lost'))
            lost.append(port)
        # Data is lost when the modem leaves `connected` or a bearer that was
        # connected is no longer (disconnected, or replaced between samples).
        was_up = {x.get('path') for x in p['bearers'] if x['connected']}
        now_up = {x.get('path') for x in m['bearers'] if x['connected']}
        if (p['state'] in DATA_STATES and m['state'] not in DATA_STATES) or (was_up - now_up):
            fired.append((port, 'data_lost'))
        if new_errors(p['bearers'], m['bearers']):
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
        booting = cur.get('uptime') is not None and cur['uptime'] < MISSING_AFTER_BOOT_S
        n = state['missing'].get(port, 0) + 1 if cur['mm_ok'] and prev.get('mm_ok') and not booting \
            and port not in cur['modems'] and u['id'] not in ABNORMAL_USB else 0
        state['missing'][port] = n
        if n == MISSING_SAMPLES:
            fired.append((port, 'modem_missing'))
    for k in [k for k in state['missing'] if k not in cusb]:
        del state['missing'][k]
    return fired


def cooled(state, port, trig, t):
    """True when this port and trigger has not had a snapshot for RATE_PER_KEY_S."""
    return t - state['last'].get(f'{port}:{trig}', -1e12) >= RATE_PER_KEY_S


def room(state, t, files):
    """True when `files` more snapshots fit: files written in the last hour, plus
    one for each follow-up still pending (written later, so counted now), plus these."""
    state['writes'] = [x for x in state['writes'] if t - x < 3600]
    return len(state['writes']) + len(state['followups']) + files <= RATE_GLOBAL_PER_H


def plan(state, fired, t):
    """(taken, refused): the triggers that get a snapshot now, and the cooled
    triggers the hourly cap turned away. A trigger snapshot needs room for itself
    and its follow-up, so one incident is two files, however many triggers it
    fired. Any hour then holds at most RATE_GLOBAL_PER_H files, whenever the
    follow-ups are actually written."""
    fresh = [f for f in fired if cooled(state, f[0], f[1], t)]
    if not fresh:
        return [], []
    if not room(state, t, 2):
        return [], fresh
    for port, trig in fired:
        state['last'][f'{port}:{trig}'] = t
    return fresh, []


def refusal_line(state, refused, t):
    """The journal line for triggers the hourly cap refused, or None. Each port
    and trigger is named at most once per RATE_PER_KEY_S, so a flapping modem
    cannot flood the journal while the cap holds."""
    logged = state['refused']
    for key in [k for k, v in logged.items() if not 0 <= t - v < RATE_PER_KEY_S]:
        del logged[key]
    new = [k for k in dict.fromkeys(f'{p}:{tr}' for p, tr in refused) if k not in logged]
    if not new:
        return None
    for key in new:
        logged[key] = t
    return (f"capture refused, hourly cap of {RATE_GLOBAL_PER_H} files reached "
            f"({len(state['writes'])} written, {len(state['followups'])} follow-up pending): {' '.join(new)}")


def excerpt(argv, since, filt=None):
    rc, out = run_tail(argv + [f'--since=@{int(since)}', '--no-pager', '-o', 'short-iso-precise',
                               '-n', str(JOURNAL_LINES)], JOURNAL_TIMEOUT_S, JOURNAL_KEEP)
    lines = [ln for ln in out.splitlines() if not filt or filt.search(ln)]
    return tail_bytes(redact('\n'.join(lines)), EXCERPT_BYTES)


def query(argv):
    return tail_bytes(redact(run(argv)[1]), QUERY_BYTES)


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
        d['signal'] = query(['mmcli', '-m', m['mm_index'], '--signal-get', '-K'])
    dev = f"/dev/{m['control']}" if m.get('control') else None
    if dev and m.get('control_type') == 'mbim':
        for q in ('--query-registration-state', '--query-packet-service-state', '--query-signal-state'):
            d[q[2:]] = query(['mbimcli', '-p', '-d', dev, q])
    elif dev and m.get('control_type') == 'qmi':
        for q in ('--nas-get-serving-system', '--nas-get-system-info', '--wds-get-packet-service-status'):
            d[q[2:]] = query(['qmicli', '-p', '-d', dev, q])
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
    os.makedirs(LOG_DIR, exist_ok=True)
    # The sequence number orders files even when the wall clock was wrong at write time.
    name = (f"{next_seq():06d}-{time.strftime('%Y%m%dT%H%M%SZ', time.gmtime(t))}"
            f"-{kind}-{fired[0][1]}.json.gz")
    tmp = os.path.join(LOG_DIR, f'.{name}.tmp')
    with open(tmp, 'wb') as fh:
        fh.write(packed(snap))
    os.replace(tmp, os.path.join(LOG_DIR, name))
    prune()
    return name


def packed(snap):
    """The compressed snapshot, at most SNAP_BYTES: journal excerpts and older ring
    samples go first, and what is still too big leaves only the trigger record."""
    def gz(obj):
        return gzip.compress(json.dumps(redact_obj(obj), separators=(',', ':')).encode('utf-8'))
    data = gz(snap)
    if len(data) > SNAP_BYTES:
        snap = dict(snap, journal={}, ring=snap['ring'][-6:], trimmed='over the size cap')
        data = gz(snap)
    if len(data) > SNAP_BYTES:
        data = gz({k: snap[k] for k in ('kind', 'triggers', 't')} | {'trimmed': 'over the size cap'})
    return data


SNAP_NAME = re.compile(r'^(\d{6})-.*\.json\.gz$')


def snapshot_files():
    """Snapshot paths, oldest first by sequence number."""
    found = []
    for name in os.listdir(LOG_DIR) if os.path.isdir(LOG_DIR) else []:
        m = SNAP_NAME.match(name)
        if m:
            found.append((int(m.group(1)), os.path.join(LOG_DIR, name)))
    return [p for _, p in sorted(found)]


def next_seq():
    files = snapshot_files()
    return (int(os.path.basename(files[-1])[:6]) + 1) % 1000000 if files else 1


def prune():
    """Drop leftovers of an interrupted write, then the oldest files over the caps.
    The newest file always stays, so the sequence keeps counting; packed() keeps
    it under SNAP_BYTES, so it alone never holds the directory over the caps."""
    for tmp in glob.glob(os.path.join(LOG_DIR, '.*.tmp')):
        try:
            os.unlink(tmp)
        except OSError:
            pass
    files = snapshot_files()
    sizes = {f: os.path.getsize(f) for f in files}
    while len(files) > 1 and (len(files) > KEEP_FILES or sum(sizes[f] for f in files) > KEEP_BYTES):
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
    ring = load(ring_path, [])
    cur = take_sample()
    if state.get('boot') != cur['boot']:
        state, ring = {'boot': cur['boot']}, []      # counters, cooldowns and ring are per boot
    state.pop('recent', None)                          # reservation times of an earlier build
    for k, v in (('unreg', {}), ('missing', {}), ('last', {}), ('writes', []), ('followups', []),
                 ('tuples', {}), ('refused', {})):
        state.setdefault(k, v)
    prev = ring[-1] if ring and ring[-1].get('boot') == cur['boot'] else None
    carry_unknown(prev, cur)
    ring = (ring + [redact_obj(cur)])[-RING_SAMPLES:]
    t, mt = cur['t'], cur['mono']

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

    fired, refused = plan(state, detect(prev, cur, state), mt)
    line = refusal_line(state, refused, mt)
    if line:
        print(line, flush=True)
    if fired:
        name = snapshot('trigger', fired, cur, ring, prev, t)
        state['writes'].append(mt)
        print(f"capture {name}: {' '.join(f'{p}:{tr}' for p, tr in fired)}", flush=True)
        state['followups'].append({'due': mt + FOLLOWUP_S, 'fired': fired})
    # Every follow-up that is due goes into one file; its slot was reserved with the trigger.
    due = [f for f in state['followups'] if f['due'] <= mt]
    state['followups'] = [f for f in state['followups'] if f['due'] > mt]
    if due:
        merged = list(dict.fromkeys(tuple(x) for f in due for x in f['fired']))
        name = snapshot('followup', merged, cur, ring, prev, t)
        state['writes'].append(mt)
        print(f'capture {name}: follow-up', flush=True)
    # Saved last: a run cut short leaves the previous sample in place, so the
    # next run sees the same transition again instead of losing it.
    save(state_path, state)
    save(ring_path, ring)
    return 0


if __name__ == '__main__':
    sys.exit(main())

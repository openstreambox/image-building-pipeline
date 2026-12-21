#!/usr/bin/python3
"""Power-key gestures and a root-only, connection-scoped confirmation socket."""
import fcntl
import glob
import json
import logging
import os
import selectors
import socket
import struct
import subprocess
import sys
import time

EVENT = struct.Struct('@llHHi')  # native Linux input_event (arm64 and amd64)
BROKER = '/run/ceralive-power/request.sock'
# A pending request is published as a shared attention condition; its LED hint
# makes the attention consumer blink the indicator fast until the request ends.
ATTENTION = '/run/ceralive/attention/power-button-request.json'
# A confirming double tap, judged by the gap from the first release to the
# second press. Recorded on three ROCK 5B+ boards: ordinary double clicks leave
# 123 to 363 ms, separate quick clicks 386 ms and more. One press whose contact
# opened briefly left 115 ms (70 ms down, 115 ms up, 125 ms down), too close to
# the shortest double click to tell them apart by the gap. The presses can: a
# split shares one press between two pieces, a double click has two whole ones.
# So a gap below TAP_GAP_US counts only from TAP_SHORT_GAP_US on and between
# two presses of at least TAP_FULL_PRESS_US. To pass with such a short opening,
# a split press has to last 0.4 s or more and open near its middle; no recorded
# click is that long. Inside TAP_GAP_US the press lengths do not count, so a
# contact that opens for that long in one press passes. A tap is shorter than
# TAP_MAX_US. Whole microseconds, as evdev stamps them, so float error cannot
# move the bounds.
TAP_MAX_US = 500_000
TAP_GAP_US = (130_000, 380_000)
TAP_SHORT_GAP_US = 100_000
TAP_FULL_PRESS_US = 150_000
# A power-off hold is armed after HOLD_S of continuous key-down and requested
# when the key is released, at most HOLD_MAX_S after the press. Firing while the
# key is still down cannot be made safe: evdev and EVIOCGKEY report the input
# core's state, so a release the PMIC never latched looks exactly like a hold.
# Waiting for the release, and checking that the PMIC counted exactly this
# press's fall and this release's rise, refuses a key left "down" by a release
# the PMIC latched but evdev never showed (the input core then drops the next
# press as a repeat). A switch can also lose edges before the PMIC latches them;
# a lost rise followed by a lost fall merges two presses into one that nothing
# on the box tells apart from a hold. Such a switch almost never loses its
# edges in exact pairs, so between presses the PMIC's fall and rise counts
# drift apart: once they do, the daemon refuses every hold until it restarts.
# A lost rise and a lost fall that come in exact pairs still merge two
# presses into a hold with balanced counts. Until the box has a held-key
# signal of its own (the RK806's pin-level long-press interrupt), the hold is
# therefore off by default: the daemon only acts on a hold when started with
# --hold-poweroff. Without it a press never arms, at any length.
HOLD_S = 3
HOLD_MAX_S = 10
PMIC_IRQS = ('rk805_pwrkey_fall', 'rk805_pwrkey_rise')
# Key up and no key event for this long: the PMIC counts must be balanced.
EDGE_QUIET_S = 1.0
# Every request that ends unconfirmed (timeout, disconnect, input failure)
# closes the slot for the time it was open (at least COOLDOWN_MIN_S), doubled
# once per unconfirmed request in the run, so the first cooldown is at least
# 10 s and each further one doubles again: a requester that re-asks in a loop
# keeps a request open at most a third of the time, then less, waiting for a
# stray or split press.
# A confirmation, or COOLDOWN_MAX_S of quiet after the last cooldown, clears it.
COOLDOWN_MIN_S = 5
COOLDOWN_MAX_S = 300


class PowerRequestRefused(OSError):
    pass


def request_poweroff(path=BROKER, timeout=5):
    """Hand the completed hold to the power admission broker.

    The broker is the one supported path for a deliberate power-off: it lets the
    hold pass CeraUI's stream lock, waits for a running update to finish and
    then asks logind. It identifies this daemon by its unit, so the request
    carries no claim of its own. Admission is the answer; the shutdown follows."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(path)
        conn.sendall(b'POWEROFF\n')
        reply = b''
        while b'\n' not in reply:
            data = conn.recv(256)
            if not data:
                break
            reply += data
    word = reply.split(b'\n', 1)[0].decode(errors='replace')
    if word.split(' ', 1)[0] not in ('ADMITTED', 'PENDING'):
        raise PowerRequestRefused(word or 'no answer from the power broker')


def pmic_edges(path='/proc/interrupts', names=PMIC_IRQS):
    """Per-CPU power-key fall and rise interrupt counts, or None if unknown.

    The input core drops a press that arrives while it still holds the key
    down, so evdev cannot show it; the interrupt counter still does. Each
    count is kept with its CPU's name: a CPU going offline takes its column
    out of the table, and a sum would then hide an interrupt."""
    try:
        with open(path, encoding='ascii', errors='replace') as source:
            cpus = tuple(source.readline().split())
            rows = [line.split() for line in source]
    except OSError:
        return None
    if not cpus or len(set(cpus)) != len(cpus):
        return None
    snapshot = []
    for name in names:
        found = [row for row in rows if row[-1:] == [name]]
        # The row is "N:", one count per header CPU, then the chip's name.
        if len(found) != 1 or len(found[0]) < len(cpus) + 3:
            return None
        counts = found[0][1:1 + len(cpus)]
        if not all(count.isdigit() for count in counts) or found[0][1 + len(cpus)].isdigit():
            return None
        snapshot.append(tuple(zip(cpus, map(int, counts))))
    return tuple(snapshot)


def edge_delta(before, after):
    """New (falls, rises) between two snapshots, or None if not comparable."""
    if before is None or after is None:
        return None
    delta = []
    for old, new in zip(before, after):
        if [cpu for cpu, _ in old] != [cpu for cpu, _ in new]:
            return None
        steps = [b - a for (_, a), (_, b) in zip(old, new)]
        if min(steps) < 0:
            return None
        delta.append(sum(steps))
    return tuple(delta)


def indicate_request(pending, ttl, path=ATTENTION, clock=time.time):
    """Show or clear the pending-request condition; never block the daemon."""
    try:
        if not pending:
            os.unlink(path)
            return
        condition = {
            'id': 'power-button-request', 'severity': 'warn', 'led': 'request',
            'line': 'A device is waiting for approval on the power button.',
            'detail': ('A device asked for access to this box. Approval needs a double tap '
                       'on the power button. The request ends by itself if nobody approves it.'),
            'fix': ('To approve, double-tap the power button. If you did not expect this, '
                    'leave the button alone and the request expires.'),
            # Margin for the attention loop; removal clears it first.
            'expires': int(clock() + ttl + 5),
        }
        temp = os.path.join(os.path.dirname(path), '.power-button-request.tmp')
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
        try:
            os.fchmod(fd, 0o644)
            os.write(fd, json.dumps(condition).encode())
        finally:
            os.close(fd)
        os.replace(temp, path)
    except FileNotFoundError:
        pass  # no attention consumer on this image, or nothing to clear
    except OSError:
        logging.warning('Could not update the pending-request indicator', exc_info=True)


def double_tap(first, gap, second):
    """Whether two presses and the gap between them, in us, are one double tap."""
    if TAP_GAP_US[0] <= gap <= TAP_GAP_US[1]:
        return True
    return TAP_SHORT_GAP_US <= gap < TAP_GAP_US[0] and min(first, second) >= TAP_FULL_PRESS_US


class Gestures:
    def __init__(self, light, poweroff, edges=lambda: None, indicate=lambda pending, ttl: None,
                 hold_poweroff=False):
        self.light, self.poweroff, self.edges = light, poweroff, edges
        self.indicate = indicate
        self.hold_poweroff = hold_poweroff
        # tap: the last counted tap's release time and its length in us.
        self.down = self.tap = self.observed_down = None
        self.spent = self.armed = False  # spent: this press can no longer act
        self.press_edges = None
        # Edge health: the first quiet snapshot, a drift seen since, the verdict.
        self.edge_base = self.drift = None
        self.last_key = self.next_watch = float('-inf')
        self.unreliable = False
        self.request = None
        self.strikes = 0
        self.cooldown_until = None
        self.live = False

    def cancel(self):
        self.down = self.tap = self.observed_down = None
        self.spent = self.armed = False
        self.light('cancel', 0)

    def cooling(self, now):
        if self.cooldown_until is None:
            return False
        if now < self.cooldown_until:
            return True
        if now >= self.cooldown_until + COOLDOWN_MAX_S:
            self.strikes, self.cooldown_until = 0, None
        return False

    def request_confirm(self, now, ttl, reply):
        if self.request or self.cooling(now):
            return False
        self.tap = None  # never carry a tap across request ownership
        self.request = (now + ttl, reply, now)
        self.indicate(True, ttl)
        return True

    def end_request(self, now, confirmed=False):
        if not self.request:
            return
        opened = self.request[2]
        self.request = None
        self.tap = None
        self.indicate(False, 0)
        if confirmed:
            self.strikes, self.cooldown_until = 0, None
            return
        self.strikes = min(self.strikes + 1, 16)
        pause = max(now - opened, COOLDOWN_MIN_S) * 2 ** self.strikes
        self.cooldown_until = now + min(COOLDOWN_MAX_S, pause)

    def expire(self, now):
        if self.request and now >= self.request[0]:
            reply = self.request[1]
            self.end_request(now)
            reply('TIMEOUT')

    def watch_edges(self, now):
        """Key up and quiet: a fall or rise lost before the PMIC unbalances its counts.

        A press latched just now is not decoded yet; it clears the drift
        before the second look, so only a drift that holds for EDGE_QUIET_S
        without any key event counts."""
        if (self.unreliable or self.down is not None or now < self.next_watch
                or now - self.last_key < EDGE_QUIET_S):
            return
        self.next_watch = now + EDGE_QUIET_S / 2
        snapshot = self.edges()
        if self.edge_base is None or edge_delta(self.edge_base, snapshot) is None:
            self.edge_base, self.drift = snapshot, None  # unknown is no evidence
            return
        falls, rises = edge_delta(self.edge_base, snapshot)
        if falls == rises:
            self.drift = None
        elif self.drift is None:
            self.drift = now
        elif now - self.drift >= EDGE_QUIET_S:
            self.unreliable = True
            logging.error('Power key lost edges before the PMIC (%d falls, %d rises since '
                          'start); holds are refused until the service restarts', falls, rises)

    def tick(self, now, authorize=lambda: True):
        self.expire(now)
        self.watch_edges(now)
        if not self.hold_poweroff or self.down is None or self.spent:
            return  # without the switch no press ever arms: a long one ends as a cancel
        elapsed = now - self.observed_down
        if elapsed >= HOLD_MAX_S:
            # Longer than any hold: most likely a release that never arrived.
            # This press is finished; its eventual release does nothing.
            self.spent, self.armed, self.tap = True, False, None
            logging.warning('Power key down for %d s without a release; hold ignored', HOLD_MAX_S)
            self.light('cancel', 0)
            return
        if self.armed:
            return
        self.light('countdown', max(0, HOLD_S - elapsed))
        pressed = self.down
        if elapsed >= HOLD_S and authorize() and self.down == pressed and self.down is not None:
            self.armed = True
            self.tap = None
            self.light('release', 0)

    def release_hold(self, duration):
        delta = edge_delta(self.press_edges, self.edges())
        if not HOLD_S <= duration < HOLD_MAX_S or delta != (0, 1) or self.unreliable:
            # Another fall means the key was released and pressed again during
            # this "hold": the release was lost, not held. Any rise but this
            # release's, or a switch that loses edges, is no proof either.
            logging.warning('Power-off hold refused: %.3f s, PMIC (falls, rises) %s%s',
                            duration, delta, ', switch loses edges' if self.unreliable else '')
            self.light('failed' if self.unreliable else 'cancel', 0)
            return
        try:
            self.poweroff()
        except (OSError, subprocess.SubprocessError):
            # Stay up: a refused or unanswered request is reported, the next
            # full hold asks again, and a crash would only leave the key
            # without its handler during the restart.
            logging.exception('Power-off request failed')
            self.light('failed', 0)
            return
        self.light('shutdown', 0)

    def key(self, value, now, current_time=None):
        current_time = current_time or (lambda: now)
        started = current_time()
        self.expire(started)
        self.last_key, self.drift = started, None
        if value == 1 and self.down is None:
            self.down, self.spent, self.armed = now, False, False
            self.press_edges = self.edges()
            self.observed_down = max(now, current_time())
            if self.hold_poweroff:
                self.light('countdown', HOLD_S)
        elif value == 0 and self.down is not None:
            pressed = self.down
            duration = now - pressed
            self.down = None
            if self.spent:
                return
            if self.armed:
                self.armed = False
                self.release_hold(duration)
                return
            length = round(duration * 1_000_000)
            if not 0 <= length < TAP_MAX_US:
                self.tap = None
                self.light('cancel', 0)
                return
            self.light('status', 0)
            if self.request and self.request[2] <= pressed <= now < self.request[0]:
                if self.tap is not None and double_tap(
                        self.tap[1], round((pressed - self.tap[0]) * 1_000_000), length):
                    self.expire(current_time())  # final decision after callbacks
                    if not self.request:
                        return
                    reply = self.request[1]
                    self.end_request(current_time(), confirmed=True)  # consume first
                    reply('CONFIRMED')
                    return
                self.tap = (now, length)
        # Autorepeat and unmatched releases never start a gesture.


class Input:
    def __init__(self, gestures, event_clock=False):
        self.g = gestures
        self.event_clock = event_clock
        self.buffer = b''
        self.dropped = False

    def feed(self, data, now, current_time=None):
        self.g.expire(now)
        self.buffer += data
        while len(self.buffer) >= EVENT.size:
            sec, usec, kind, code, value = EVENT.unpack(self.buffer[:EVENT.size])
            self.buffer = self.buffer[EVENT.size:]
            if kind == 0 and code == 3:  # SYN_DROPPED: lose the whole gesture
                self.g.cancel()
                self.dropped = True
            elif self.dropped:
                # Require a release after resync; never infer a new press.
                if kind == 1 and code == 116 and value == 0:
                    self.dropped = False
            elif kind == 1 and code == 116:
                self.g.key(value, sec + usec / 1_000_000 if self.event_clock else now, current_time or (lambda: now))


def discover():
    candidates = []
    for name in glob.glob('/sys/class/input/event*/device/name'):
        with open(name, encoding='utf-8') as source:
            if source.read().strip() in ('rk805 pwrkey', 'rk806 pwrkey'):
                candidates.append('/dev/input/' + name.split('/')[4])
    if len(candidates) != 1:
        raise RuntimeError('expected exactly one RK80x power key; configure --device')
    return candidates[0]


def monotonic_input(fd):
    # EVIOCSCLOCKID: use event time for physical gesture windows under load.
    fcntl.ioctl(fd, 0x400445A0, struct.pack("i", time.CLOCK_MONOTONIC))


def power_key_down(fd):
    # EVIOCGKEY: Linux KEY_MAX is 0x2ff, bitmap includes KEY_POWER (116).
    keys = bytearray(96)
    fcntl.ioctl(fd, 0x80604518, keys, True)
    return bool(keys[116 // 8] & (1 << (116 % 8)))


def serve(device, path, light, poweroff, configure_input=monotonic_input,
          key_state=power_key_down, release_ownership=lambda: None, edges=pmic_edges,
          indicate=lambda pending, ttl: None, hold_poweroff=False):
    g = Gestures(light, poweroff, edges, indicate, hold_poweroff)
    decoder = Input(g, event_clock=True)
    sel = selectors.DefaultSelector()
    # No EVIOCGRAB: logind must still receive events for its fallback policy.
    fd = os.open(device, os.O_RDONLY | os.O_NONBLOCK)
    configure_input(fd)
    sel.register(fd, selectors.EVENT_READ, 'input')
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)  # RuntimeDirectory is removed by systemd on stop.
    os.chmod(path, 0o600)
    server.listen(8)
    server.setblocking(False)
    sel.register(server, selectors.EVENT_READ, 'accept')
    clients = {}
    owner = None
    failures = 0
    failed = False

    def close(client):
        nonlocal owner
        if client is owner:
            g.end_request(time.monotonic())
            owner = None
        sel.unregister(client)
        clients.pop(client)
        client.close()

    def reply(client, message):
        try:
            client.sendall((message + '\n').encode())
        except OSError:
            pass
        close(client)

    def drain():
        # Bound work under a noisy/broken input source; uncertainty denies holds.
        for _ in range(256):
            try:
                data = os.read(fd, EVENT.size * 64)
            except BlockingIOError:
                return not decoder.buffer and not decoder.dropped
            if not data:
                raise RuntimeError('power key disconnected')
            now = time.monotonic()  # read may have been descheduled
            if now - last_tick > .25:
                # The service did not run: an armed hold must not end on a
                # release queued during the pause, whatever its timestamps say.
                g.cancel()
                decoder.dropped = True
            if not failed:
                decoder.feed(data, now, time.monotonic)
        return False

    def authorize_hold():
        nonlocal failures, failed
        if failed:
            return False
        started = time.monotonic()
        try:
            certain = drain() and key_state(fd) is True
            failures = 0
        except OSError:
            failures += 1
            certain = False
            if failures >= 3:
                failed = True
                logging.error('Power-button input failed after %d queries; handing power key back to logind', failures)
                g.cancel()
                if owner:
                    reply(owner, 'FAILED INPUT')
                release_ownership()
                light('failed', 0)
        now = time.monotonic()
        # A pause loses continuity even if a later press is currently down.
        certain = certain and now - last_tick <= .25 and now - started <= .25
        if not certain:
            g.cancel()
            decoder.dropped = True  # require release, then a fresh press
        return certain

    last_tick = time.monotonic()
    try:
        while True:
            for key, _ in sel.select(0.025):
                now = time.monotonic()
                if key.data == 'input':
                    drain()
                elif key.data == 'accept':
                    client, _ = server.accept()
                    client.setblocking(False)
                    if len(clients) >= 32:
                        client.close()
                        continue
                    clients[client] = [b'', now + 5, False]
                    sel.register(client, selectors.EVENT_READ, 'client')
                else:
                    client = key.fileobj
                    try:
                        data = client.recv(256)
                    except OSError:
                        data = b''
                    if not data:
                        close(client)
                        continue
                    state = clients[client]
                    state[0] += data
                    if state[2] or len(state[0]) > 80:
                        reply(client, 'ERROR')
                    elif b'\n' in state[0]:
                        line, rest = state[0].split(b'\n', 1)
                        parts = line.split()
                        if rest:
                            reply(client, 'ERROR')
                        elif line == b'STATUS':
                            reply(client, 'FAILED INPUT' if failed else 'OK')
                        elif failed:
                            reply(client, 'FAILED INPUT')
                        elif len(parts) == 2 and parts[0] == b'CONFIRM' and parts[1].isdigit() and 1 <= int(parts[1]) <= 60:
                            now = time.monotonic()
                            g.expire(now)
                            if g.request_confirm(now, int(parts[1]), lambda msg, c=client: reply(c, msg)):
                                owner = client
                                state[2] = True
                                try:
                                    client.sendall(b'READY\n')
                                except OSError:
                                    close(client)
                            else:
                                reply(client, 'BUSY')
                        elif line in (b'LIVE 0', b'LIVE 1'):
                            g.live = line == b'LIVE 1'
                            reply(client, 'OK')
                        else:
                            reply(client, 'ERROR')
            now = time.monotonic()
            if now - last_tick > .25:
                g.cancel()
                decoder.dropped = True
            if not failed:
                g.tick(now, authorize_hold)
            last_tick = now
            for client, state in list(clients.items()):
                if not state[2] and now >= state[1]:
                    reply(client, 'TIMEOUT')
    finally:
        release_ownership()
        g.cancel()
        for client in list(clients):
            close(client)
        server.close()
        os.close(fd)
        sel.close()
        os.unlink(path)


def light_stub(event, remaining):
    # Deliberately no LED writes until the board-specific light owner is wired.
    if event != 'countdown':
        print('light:', event, flush=True)


class PowerKeyOwnership:
    """Keep the inhibitor in a separate child whose stdin defines its lifetime."""
    def __init__(self):
        self.process = subprocess.Popen([
            '/usr/bin/systemd-inhibit', '--what=handle-power-key',
            '--who=power-button', '--why=gesture-countdown', '--mode=block',
            sys.executable, '-c',
            "import sys; print('READY', flush=True); sys.stdin.buffer.read()",
        ], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        with selectors.DefaultSelector() as ready:
            ready.register(self.process.stdout, selectors.EVENT_READ)
            if not ready.select(5) or self.process.stdout.readline() != b'READY\n':
                self.release()
                raise RuntimeError('could not acquire power-key ownership')

    def release(self):
        if self.process.stdin and not self.process.stdin.closed:
            self.process.stdin.close()
        try:
            self.process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=2)
        self.process.stdout.close()


def arguments(argv=None):
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', help='explicit evdev path; otherwise discover RK80x')
    parser.add_argument('--hold-poweroff', action='store_true',
                        help='power off after a 3 s hold, ended by its release (default: off; '
                             'a switch that loses a release and the next press fakes a hold)')
    return parser.parse_args(argv)


def main():
    args = arguments()
    device = args.device or discover()
    logging.warning('Power-off hold %s', 'on (--hold-poweroff)' if args.hold_poweroff else
                    'off: holding the button does nothing in software')
    indicate_request(False, 0)  # a condition left by a crashed daemon
    ownership = PowerKeyOwnership()
    try:
        serve(device, '/run/ceralive-button/control.sock', light_stub,
              request_poweroff, release_ownership=ownership.release,
              indicate=indicate_request, hold_poweroff=args.hold_poweroff)
    finally:
        ownership.release()


if __name__ == '__main__':
    main()

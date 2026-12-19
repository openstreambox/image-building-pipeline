"""Hardware-free production decoder, gesture and Unix socket contracts."""
import importlib.util
import inspect
import json
import multiprocessing
import os
from pathlib import Path
import socket
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('button', ROOT / 'mkosi/runtime/power-button/button.py')
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)


def supports(function, name):
    return name in inspect.signature(function).parameters


class Pmic:
    """Power-key interrupt counters as /proc/interrupts shows them (one CPU)."""
    def __init__(self, falls=0, rises=0):
        self.falls, self.rises, self.cpus = falls, rises, ('CPU0',)

    def snapshot(self):
        return tuple(tuple((cpu, count if i == 0 else 0) for i, cpu in enumerate(self.cpus))
                     for count in (self.falls, self.rises))


def gestures(light, poweroff, edges=None, indicate=None):
    """Gestures whose PMIC counts every edge it is given, unless a test models one."""
    kwargs = {}
    pmic = None
    if edges is None:
        pmic = Pmic()
        edges = pmic.snapshot
    if supports(b.Gestures, 'edges'):
        kwargs['edges'] = edges
    if indicate and supports(b.Gestures, 'indicate'):
        kwargs['indicate'] = indicate
    g = b.Gestures(light, poweroff, **kwargs)
    g.pmic = pmic
    if pmic:
        key = g.key

        def counted(value, now, current_time=None):
            if value == 1:
                pmic.falls += 1
            elif value == 0:
                pmic.rises += 1
            return key(value, now, current_time)
        g.key = counted
    return g


def end_request(g, now):
    if hasattr(g, 'end_request'):
        g.end_request(now)
    else:
        g.drop_request()


class Gestures(unittest.TestCase):
    def setUp(self):
        self.lights, self.off, self.replies = [], [], []
        self.g = gestures(lambda *x: self.lights.append(x), lambda: self.off.append(True))

    def tap(self, now):
        self.g.key(1, now)
        self.g.key(0, now + .05)

    def test_releasable_inhibitor_child(self):
        spawn = b.subprocess.Popen
        commands = []
        def fake_inhibit(command, **kwargs):
            commands.append(command)
            return spawn(command[-3:], **kwargs)
        with patch.object(b.subprocess, 'Popen', fake_inhibit):
            ownership = b.PowerKeyOwnership()
        self.assertIn('--what=handle-power-key', commands[0])
        self.assertIsNone(ownership.process.poll())
        ownership.release()
        self.assertEqual(ownership.process.poll(), 0)
        ownership.release()  # idempotent shutdown/failure cleanup

    def test_taps(self):
        for live in (False, True):
            self.g.live = live
            self.tap(0)
            self.tap(.2)
            self.g.tick(20)
        self.assertFalse(self.off)
        self.assertEqual(len([x for x in self.lights if x[0] == 'status']), 4)

    def test_confirm(self):
        self.assertTrue(self.g.request_confirm(0, 10, self.replies.append))
        self.assertFalse(self.g.request_confirm(0, 10, self.replies.append))
        self.tap(1)
        self.tap(1.2)
        self.tap(1.4)  # a valid pair after the request was consumed
        self.tap(1.6)
        self.assertEqual(self.replies, ['CONFIRMED'])
        self.assertFalse(self.off)

    def test_windows(self):
        self.tap(0)  # tap before request cannot count
        self.g.request_confirm(.1, 1, self.replies.append)
        self.tap(.2)
        self.assertEqual(self.replies, [])
        self.tap(.7)  # too late to be a double press
        self.assertEqual(self.replies, [])
        self.g.tick(1.1)
        self.tap(1.2)
        self.assertEqual(self.replies, ['TIMEOUT'])
        self.g.request_confirm(400, 1, self.replies.append)  # after any cooldown
        end_request(self.g, 400)
        self.tap(400.1)
        self.tap(400.3)
        self.assertEqual(self.replies, ['TIMEOUT'])

    def test_holds(self):
        for live in (False, True):
            self.setUp()
            self.g.live = live
            for duration in (.5, 1, 2.999):
                self.g.key(1, 0)
                self.g.tick(duration)
                self.g.key(0, duration)
                self.g.tick(12)
                self.assertFalse(self.off)
            self.g.key(1, 20)
            self.g.tick(22.999)
            self.assertFalse(self.off)
            self.g.tick(23)
            self.g.tick(26)
            self.assertFalse(self.off)  # armed, waiting for the release
            self.g.key(0, 26.5)
            self.assertEqual(self.off, [True])
            self.assertIn(('countdown', 3), self.lights)
            self.assertIn(('release', 0), self.lights)
            self.assertIn(('cancel', 0), self.lights)

    def test_hold_needs_its_release(self):
        """A key that never reports its release cannot power the box off."""
        self.g.key(1, 0)
        for at in range(1, 100):
            self.g.tick(at / 10)
        self.g.tick(10)
        self.g.tick(3600)
        self.assertFalse(self.off)
        self.g.key(0, 3600.1)  # the release of a much later press
        self.assertFalse(self.off)
        # A release after the longest hold is refused even before a tick sees it.
        self.g.key(1, 4000)
        self.g.tick(4003)
        self.g.key(0, 4010)
        self.assertFalse(self.off)
        self.g.key(1, 5000)
        self.g.tick(5003)
        self.g.key(0, 5009.9)
        self.assertEqual(self.off, [True])

    def test_hold_refused_after_a_second_pmic_fall(self):
        """Only this press's fall and this release's rise may reach the PMIC."""
        def hold(change=lambda pmic: None, at=0):
            self.g.key(1, at)
            self.g.tick(at + 3)
            change(self.g.pmic)
            self.g.key(0, at + 4)
        # Released and pressed again: evdev saw neither edge, the PMIC the fall.
        hold(lambda pmic: setattr(pmic, 'falls', pmic.falls + 1))
        # A rise on its own (its fall never latched) during the hold.
        hold(lambda pmic: setattr(pmic, 'rises', pmic.rises + 1), at=10)
        # A CPU went offline, and its column with it: the counts are not comparable.
        hold(lambda pmic: setattr(pmic, 'cpus', ('CPU1',)), at=20)
        self.assertFalse(self.off)
        self.g = gestures(lambda *x: None, lambda: self.off.append(True), edges=lambda: None)
        self.g.key(1, 40)
        self.g.tick(43)
        self.g.key(0, 44)
        self.assertFalse(self.off, 'an unreadable PMIC counter must refuse')
        self.setUp()
        hold(at=50)
        self.assertEqual(self.off, [True])

    def test_switch_losing_edges_refuses_holds(self):
        """Unbalanced PMIC counts between presses mark a switch that loses edges."""
        self.g.tick(0)
        self.tap(1)
        for at in (2.5, 3, 3.5, 4):
            self.g.tick(at)
        self.assertFalse(self.g.unreliable)
        # A press latched but not decoded yet is no evidence: its event follows.
        self.g.pmic.falls += 1
        self.g.tick(5)
        self.g.pmic.falls -= 1
        self.g.key(1, 5.05)
        self.g.key(0, 5.15)
        # The next one lands on the first look after that: an old drift is gone.
        self.g.pmic.falls += 1
        self.g.tick(6.5)
        self.g.pmic.falls -= 1
        self.g.key(1, 6.55)
        self.g.key(0, 6.65)
        for at in (8, 8.5, 9, 9.5):
            self.g.tick(at)
        self.assertFalse(self.g.unreliable)
        self.g.key(1, 10)
        self.g.tick(13)
        self.g.key(0, 14)
        self.assertEqual(self.off, [True])
        # A rise whose fall never latched: the counts stay apart while quiet.
        self.g.pmic.rises += 1
        for at in (15.5, 16):
            self.g.tick(at)
        self.assertFalse(self.g.unreliable)
        self.g.tick(16.5)
        self.assertTrue(self.g.unreliable)
        self.g.key(1, 20)
        self.g.tick(23)
        self.g.key(0, 24)
        self.assertEqual(self.off, [True], 'a hold on a switch that loses edges')
        self.assertEqual(self.lights[-1], ('failed', 0))

    def test_refused_poweroff_keeps_the_daemon_up(self):
        calls = []
        def refused():
            calls.append(True)
            raise b.subprocess.CalledProcessError(1, ['/usr/bin/systemctl', 'poweroff'])
        self.g = gestures(lambda *x: self.lights.append(x), refused)
        self.g.key(1, 0)
        self.g.tick(3)
        self.g.key(0, 3.5)  # must not raise into serve()
        self.assertEqual(calls, [True])
        self.assertIn(('failed', 0), self.lights)
        self.assertNotIn(('shutdown', 0), self.lights)
        self.g.tick(4)
        self.assertEqual(calls, [True])  # one request per hold
        self.g.key(1, 10)
        self.g.tick(13)
        self.g.key(0, 13.2)
        self.assertEqual(calls, [True, True])  # the next full hold asks again

    def test_unanswered_poweroff_is_reported_not_raised(self):
        def hung():
            raise b.subprocess.TimeoutExpired(['/usr/bin/systemctl', 'poweroff'], 10)
        self.g = gestures(lambda *x: self.lights.append(x), hung)
        self.g.key(1, 0)
        self.g.tick(3)
        self.g.key(0, 3.2)
        self.assertIn(('failed', 0), self.lights)

    def broker_reply(self, reply):
        directory = tempfile.mkdtemp()
        path = directory + '/request.sock'
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)
        seen = []
        def answer():
            conn, _ = server.accept()
            seen.append(conn.recv(64))
            if reply is not None:
                conn.sendall(reply)
            conn.close()
        import threading
        thread = threading.Thread(target=answer)
        thread.start()
        return path, seen, thread, server

    def test_hold_is_handed_to_the_power_broker(self):
        path, seen, thread, server = self.broker_reply(b'ADMITTED poweroff\n')
        b.request_poweroff(path)
        thread.join(2)
        server.close()
        self.assertEqual(seen, [b'POWEROFF\n'])
        main = inspect.getsource(b.main)
        self.assertIn('request_poweroff', main)
        self.assertNotIn('systemctl', main)

    def test_broker_refusal_or_silence_is_a_reported_failure(self):
        for reply in (b'REFUSED unverifiable caller\n', b'', None):
            path, seen, thread, server = self.broker_reply(reply)
            with self.assertRaises(OSError):
                b.request_poweroff(path, timeout=1)
            thread.join(2)
            server.close()
        with self.assertRaises(OSError):
            b.request_poweroff('/nonexistent/request.sock')

    def test_decoder(self):
        decoder = b.Input(self.g)
        def ev(kind, code, value):
            return b.EVENT.pack(0, 0, kind, code, value)
        data = ev(1, 116, 1)
        decoder.feed(data[:7], 0)
        self.assertIsNone(self.g.down)
        decoder.feed(data[7:], 0)
        decoder.feed(ev(1, 116, 2) + ev(1, 30, 0), 1)
        self.assertEqual(self.g.down, 0)
        decoder.feed(ev(0, 3, 0), 2)  # dropped events cancel hold
        decoder.feed(ev(0, 0, 0) + ev(1, 116, 1), 3)
        self.g.tick(10)
        self.assertFalse(self.off)
        decoder.feed(ev(1, 116, 0), 11)
        decoder.feed(ev(1, 116, 2), 12)
        self.g.tick(20)
        self.assertFalse(self.off)
        decoder.feed(ev(1, 116, 1), 21)
        self.g.tick(24)
        decoder.feed(ev(1, 116, 0), 24.5)
        self.assertEqual(self.off, [True])

    def test_queued_events(self):
        decoder = b.Input(self.g, event_clock=True)
        self.g.request_confirm(10, 10, self.replies.append)
        def tap(sec, usec=0):
            for value in (1, 0):
                decoder.feed(b.EVENT.pack(sec, usec, 1, 116, value), 15)
        tap(8)
        tap(8, 200000)  # old physical events delivered after admission cannot confirm
        self.assertEqual(self.replies, [])
        tap(11)
        tap(12)  # same read time, physically too far apart
        self.assertEqual(self.replies, [])
        decoder.feed(b.EVENT.pack(12, 200000, 1, 116, 1), 15)
        decoder.feed(b.EVENT.pack(12, 250000, 1, 116, 0), 15)
        self.assertEqual(self.replies, ['CONFIRMED'])

    def test_pre_admission_press(self):
        self.g.key(1, 9.9)
        self.g.request_confirm(10, 1, self.replies.append)
        self.g.key(0, 10.01)
        self.tap(10.2)  # 190 ms after the straddling release: only admission refuses it
        self.assertEqual(self.replies, [])
        self.tap(10.4)
        self.assertEqual(self.replies, ['CONFIRMED'])

    def test_delayed_confirmation(self):
        decoder = b.Input(self.g, event_clock=True)
        self.g.request_confirm(10, 1, self.replies.append)
        for at, usec, value in ((10, 100000, 1), (10, 150000, 0),
                                (10, 300000, 1), (10, 350000, 0)):
            decoder.feed(b.EVENT.pack(at, usec, 1, 116, value), 20)
        self.assertEqual(self.replies, ['TIMEOUT'])

    def test_final_confirmation_deadline(self):
        self.g.request_confirm(10, 1, self.replies.append)
        self.tap(10.1)
        self.g.key(1, 10.3)
        # Delivery starts on time but the final status callback crosses expiry.
        self.g.light = lambda *args: None
        with patch.object(b.time, 'monotonic', side_effect=[10.9, 11]):
            kwargs = {}
            if 'current_time' in inspect.signature(self.g.key).parameters:
                kwargs['current_time'] = b.time.monotonic
            self.g.key(0, 10.35, **kwargs)
        self.assertEqual(self.replies, ['TIMEOUT'])

    def replay(self, presses, start=10):
        """Press and release times in seconds after start, under one open request."""
        self.setUp()
        self.g.request_confirm(start - .5, 60, self.replies.append)
        for down, up in presses:
            self.g.key(1, start + down)
            self.g.key(0, start + up)
        return self.replies

    def test_double_tap_gap(self):
        for gap, confirmed in ((.1, False), (.129, False), (.13, True), (.25, True),
                               (.35, True), (.351, False), (.4, False)):
            self.assertEqual(self.replay(((0, .1), (.1 + gap, .2 + gap))),
                             ['CONFIRMED'] if confirmed else [], gap)
        # A refused second press can still start a pair with the next one.
        self.assertEqual(self.replay(((0, .1), (.15, .25), (.48, .55))), ['CONFIRMED'])
        self.assertEqual(self.replay(((0, .1), (.5, .6), (.75, .85))), ['CONFIRMED'])

    def test_gap_bounds_in_event_time(self):
        for sec, gap_usec, confirmed in ((100, 130000, True), (1000, 350000, True),
                                         (100, 129999, False), (1000, 350001, False),
                                         (581599, 130000, True), (581599, 350000, True)):
            self.setUp()
            decoder = b.Input(self.g, event_clock=True)
            self.g.request_confirm(sec - 1, 60, self.replies.append)
            release = sec * 1_000_000
            press = release + gap_usec
            for at, value in ((release - 80000, 1), (release, 0), (press, 1), (press + 80000, 0)):
                decoder.feed(b.EVENT.pack(at // 1_000_000, at % 1_000_000, 1, 116, value), sec)
            self.assertEqual(self.replies, ['CONFIRMED'] if confirmed else [], (sec, gap_usec))

    def test_recorded_traces(self):
        """Power key edges recorded from the evdev node of two ROCK 5B+ boards."""
        # Deliberate fast double taps: second press 139 to 181 ms after the release.
        pairs = (((0, .125), (.306, .483)), ((0, .136), (.287, .451)),
                 ((0, .162), (.323, .518)), ((0, .154), (.293, .448)),
                 ((0, .105), (.269, .411)), ((0, .146), (.299, .387)),
                 ((0, .080), (.230, .310)))
        for pair in pairs:
            self.assertEqual(self.replay(pair), ['CONFIRMED'], pair)
        # One held press whose contact opened for 115 ms between two pieces,
        # inside a round of separate single presses.
        held_round = ((0, .028), (2.723, 2.793), (2.907, 3.032), (5.555, 5.909))
        self.assertEqual(self.replay(held_round), [])
        # Separate quick clicks, holds of about half a second, slow pairs.
        clicks = ((0, .236), (.622, .922), (1.409, 1.685), (2.102, 2.442), (2.857, 3.228))
        holds = ((0, .481), (.834, 1.349), (1.884, 2.451), (3.44, 3.795), (5.046, 5.349))
        slow = ((0, .080), (1.080, 1.160))
        for trace in (clicks, holds, slow):
            self.assertEqual(self.replay(trace), [], trace)


# Power key edges (press, release) in ms, recorded on two ROCK 5B+ boards.
# Board A: rounds of single clicks, half-second holds and slow and fast pairs.
BOARD_A = ((0, 236), (622, 921), (1408, 1684), (2101, 2442), (2857, 3228),
           (7308, 7789), (8142, 8657), (9191, 9759), (10748, 11103), (12354, 12657),
           (29600, 29724), (29905, 30083), (32523, 32659), (32810, 32974),
           (36099, 36261), (36422, 36617), (39093, 39248), (39387, 39541),
           (42254, 42359), (42523, 42664), (45763, 45908), (46062, 46150),
           (47782, 47963))
# Board B: a marginal switch, pressed by hand over ten minutes; one press
# (363072 to 363381) split into two pieces by a 115 ms contact gap.
BOARD_B = ((0, 51), (28848, 28890), (293008, 293141), (360348, 360376),
           (363072, 363141), (363256, 363381), (365904, 366258), (600871, 600918))
# Board B's paired client re-asked for confirmation 1.2 s after every
# TIMEOUT, from this time (ms, same origin) until the presses above.
BOARD_B_ASKS = (-398821, 366500)


class InputCore:
    """The PMIC IRQ counters and the input core's duplicate-state filter."""
    def __init__(self, g, pmic):
        self.g, self.down, self.pmic = g, False, pmic

    def edge(self, value, now):
        if value:
            self.pmic.falls += 1
        else:
            self.pmic.rises += 1
        if value != self.down:
            self.down = value
            self.g.key(int(value), now)


class Replays(unittest.TestCase):
    def drive(self, trace, lost=(), lost_falls=(), tail=15, step=.025):
        """Replay a trace; the PMIC never latched the rises at the indexes in
        lost or the falls at the indexes in lost_falls."""
        off = []
        pmic = Pmic()
        g = gestures(lambda *x: None, lambda: off.append(now), edges=pmic.snapshot)
        core = InputCore(g, pmic)
        edges = sorted([(down / 1000, True) for i, (down, _) in enumerate(trace) if i not in lost_falls] +
                       [(up / 1000, False) for i, (_, up) in enumerate(trace) if i not in lost])
        index, now, end = 0, edges[0][0] - 1, edges[-1][0] + tail
        while now <= end:
            while index < len(edges) and edges[index][0] <= now:
                at, value = edges[index]
                index += 1
                core.edge(value, at)
            g.tick(now, lambda: core.down)
            now += step
        return off

    def test_lost_release_replay(self):
        for name, trace in (('A', BOARD_A), ('B', BOARD_B)):
            self.assertEqual(self.drive(trace), [], name)
            for i in range(len(trace)):
                self.assertEqual(self.drive(trace, lost=(i,)), [], (name, i))
            # Two releases lost in a row leave the key down across three presses.
            for i in range(len(trace) - 1):
                self.assertEqual(self.drive(trace, lost=(i, i + 1)), [], (name, i))
            # A press whose fall never latched leaves a rise on its own.
            for i in range(len(trace)):
                self.assertEqual(self.drive(trace, lost_falls=(i,)), [], (name, i))
            # A real hold after the trace still powers off, once, on its release.
            last = trace[-1][1]
            held = trace + ((last + 2000, last + 6000),)
            self.assertEqual(len(self.drive(held)), 1, name)
            self.assertGreaterEqual(self.drive(held)[0], (last + 6000) / 1000, name)
            # Not after the switch lost an edge on its own: holds are refused.
            held = trace + ((last + 4000, last + 8000),)
            self.assertEqual(self.drive(held, lost=(len(trace) - 1,)), [], name)
            self.assertEqual(self.drive(held, lost_falls=(len(trace) - 1,)), [], name)

    def test_merged_presses_before_the_pmic(self):
        """A rise and the next fall both lost before the PMIC: one long press.

        Nothing on the box tells that from a hold. Three cases in board A's
        trace last 3 to 10 s and fire; board B's one candidate lasts 3.002 s
        and ends before the hold arms. Once the switch has lost an edge on
        its own while the key was up, they are refused."""
        merged = {(name, i) for name, trace in (('A', BOARD_A), ('B', BOARD_B))
                  for i in range(len(trace) - 1)
                  if self.drive(trace, lost=(i,), lost_falls=(i + 1,))}
        self.assertEqual(merged, {('A', 4), ('A', 13), ('A', 19)})
        # A lone lost fall with quiet after it marks the switch first.
        self.assertEqual(self.drive(BOARD_A, lost=(13,), lost_falls=(11, 14)), [])
        self.assertEqual(self.drive(BOARD_A, lost=(19,), lost_falls=(17, 20)), [])

    def test_takeover_loop_cooldown(self):
        """A client that re-asks after every timeout, against board B's presses."""
        g = gestures(lambda *x: None, lambda: None)
        replies, open_s, inside, step = [], 0.0, 0, .05
        presses = [(d / 1000, u / 1000) for d, u in BOARD_B if d < BOARD_B_ASKS[1]]
        edges = sorted([(d, 1) for d, _ in presses] + [(u, 0) for _, u in presses])
        now, end = BOARD_B_ASKS[0] / 1000, BOARD_B_ASKS[1] / 1000
        ask_at, index = now, 0

        def reply(message):
            nonlocal ask_at
            replies.append(message)
            ask_at = now + 1.2
        while now < end:
            while index < len(edges) and edges[index][0] <= now:
                at, value = edges[index]
                index += 1
                if value and g.request:
                    inside += 1
                g.key(value, at)
            g.tick(now)
            if ask_at is not None and now >= ask_at and not g.request:
                if g.request_confirm(now, 60, reply):
                    ask_at = None
                else:
                    replies.append('BUSY')
                    ask_at = now + 1.2
            open_s += step if g.request else 0
            now += step
        self.assertNotIn('CONFIRMED', replies)
        fraction = open_s / (end - BOARD_B_ASKS[0] / 1000)
        self.assertLessEqual(fraction, .5, fraction)
        self.assertLess(inside, len(presses), (inside, len(presses)))
        # The cooldown ends; the next request confirms and clears the strikes.
        now = g.cooldown_until
        self.assertFalse(g.request_confirm(now - .1, 60, reply))
        self.assertTrue(g.request_confirm(now, 60, reply))
        g.key(1, now + 1)
        g.key(0, now + 1.1)
        g.key(1, now + 1.3)
        g.key(0, now + 1.4)
        self.assertEqual(replies[-1], 'CONFIRMED')
        self.assertEqual((g.strikes, g.cooldown_until), (0, None))
        self.assertTrue(g.request_confirm(now + 2, 60, reply))

    def test_pmic_edges_parser(self):
        table = ('           CPU0       CPU1       CPU2       CPU3\n'
                 ' 91:          3          0          0          0  rk806  Edge      rk806\n'
                 ' 92:          5          2          0          1  rk806   0 Edge      rk805_pwrkey_fall\n'
                 ' 93:          4          3          0          1  rk806   1 Edge      rk805_pwrkey_rise\n'
                 'IPI0:        10         20         30         40  Rescheduling interrupts\n')
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'interrupts')
            path.write_text(table)
            before = b.pmic_edges(path)
            self.assertEqual(before, ((('CPU0', 5), ('CPU1', 2), ('CPU2', 0), ('CPU3', 1)),
                                      (('CPU0', 4), ('CPU1', 3), ('CPU2', 0), ('CPU3', 1))))
            self.assertIsNone(b.pmic_edges(path, ('rk805_pwrkey_fall', 'missing')))
            path.write_text(table.replace('  2          0          1  rk806   0', '  2          1          1  rk806   0'))
            self.assertEqual(b.edge_delta(before, b.pmic_edges(path)), (1, 0))
            # CPU1 went offline: its counts leave the table and would hide a fall.
            path.write_text('           CPU0       CPU2       CPU3\n'
                            ' 92:          6          0          1  rk806   0 Edge      rk805_pwrkey_fall\n'
                            ' 93:          4          0          1  rk806   1 Edge      rk805_pwrkey_rise\n')
            self.assertIsNone(b.edge_delta(before, b.pmic_edges(path)))
            self.assertIsNone(b.edge_delta(before, None))
            for broken in (table + ' 94:  1  0  0  0  rk806   0 Edge      rk805_pwrkey_fall\n',
                           table.replace('5          2', 'x          2'),
                           table.replace('  1  rk806   1', '  1  7  rk806   1'),  # wider than the header
                           table.replace('  0          1  rk806   0', '  rk806   0'),  # narrower
                           table.replace('CPU3', 'CPU0')):
                path.write_text(broken)
                self.assertIsNone(b.pmic_edges(path), broken)
            self.assertIsNone(b.pmic_edges(Path(tmp, 'absent')))

    def test_request_indication(self):
        spec = importlib.util.spec_from_file_location('attention', ROOT / 'mkosi/runtime/ceralive-attention.py')
        attention = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(attention)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'power-button-request.json')
            b.indicate_request(True, 60, path, clock=lambda: 1000)
            self.assertEqual(path.stat().st_mode & 0o777, 0o644)
            self.assertEqual(sorted(os.listdir(tmp)), [path.name])
            item = attention.validate(json.loads(path.read_text()), 1000)
            self.assertEqual((item['id'], item['led'], item['expires']),
                             ('power-button-request', 'request', 1065))
            b.indicate_request(False, 0, path)
            self.assertEqual(os.listdir(tmp), [])
            b.indicate_request(False, 0, path)
            b.indicate_request(True, 60, Path(tmp, 'missing', 'request.json'))


class Socket(unittest.TestCase):
    def run_queued_release(self, pause=False, split=False, state=True, hold=False, stall=False):
        with tempfile.TemporaryDirectory() as directory:
            fifo, path = directory + '/events', directory + '/control.sock'
            os.mkfifo(fifo)
            writer = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            read_gate, resume, ready, off = [multiprocessing.Event() for _ in range(4)]
            rises = multiprocessing.Value('i', 0)  # the press's fall is counted
            def child():
                original = b.os.read
                first = True
                def read(fd, size):
                    nonlocal first
                    data = original(fd, size)
                    if stall and data and b.EVENT.unpack(data[-b.EVENT.size:])[3:] == (116, 0):
                        # Descheduled between reading the release and decoding it.
                        time.sleep(.5)
                    if data and first:
                        first = False
                        read_gate.set()
                        if pause:
                            if not resume.wait(5):
                                raise RuntimeError('test resume deadline')
                    return data
                def light(*args):
                    ready.set()
                with patch.object(b.os, 'read', read):
                    kwargs = {}
                    # The FIFO has no EVIOCGKEY; inject its measured state.
                    if 'key_state' in inspect.signature(b.serve).parameters:
                        kwargs['key_state'] = lambda fd: state
                    if supports(b.serve, 'edges'):
                        kwargs['edges'] = lambda: ((('CPU0', 1),), (('CPU0', rises.value),))
                    b.serve(fifo, path, light, off.set, lambda fd: None, **kwargs)
            process = multiprocessing.get_context('fork').Process(target=child)
            process.start()
            try:
                deadline = time.monotonic() + 3
                while not os.path.exists(path):
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
                at = time.monotonic() - (3.1 if split or not pause else 0)
                sec = int(at)
                press = b.EVENT.pack(sec, int((at-sec)*1000000), 1, 116, 1)
                release = b.EVENT.pack(sec, int((at-sec)*1000000)+50000, 1, 116, 0)
                if split:
                    # Exactly one read's worth, release starts the next batch.
                    os.write(writer, press + b.EVENT.pack(sec, 0, 1, 30, 0)*63 + release)
                else:
                    os.write(writer, press)
                    self.assertTrue(read_gate.wait(2))
                    if pause:
                        time.sleep(.05)
                        os.write(writer, release)
                        time.sleep(3.1)
                        resume.set()
                self.assertTrue(ready.wait(2))
                self.assertFalse(off.wait(.2), 'short/stale/uncertain hold powered off')
                if not pause and not split:
                    if hold:
                        self.assertFalse(off.wait(3.3), 'a hold fired before its release')
                        now = time.monotonic()
                        rises.value += 1
                        os.write(writer, b.EVENT.pack(int(now), int((now % 1) * 1000000), 1, 116, 0))
                        if stall:
                            self.assertFalse(off.wait(1.5), 'a release decoded after a stall powered off')
                        else:
                            self.assertTrue(off.wait(1), 'continuous observed hold did not fire on release')
                    else:
                        self.assertFalse(off.wait(3.2), 'released/uncertain key powered off')
                self.assertTrue(process.is_alive())
            finally:
                resume.set()
                process.terminate()
                process.join(3)
                os.close(writer)

    def test_pause_between_read_and_tick(self):
        self.run_queued_release(pause=True)

    def test_split_batches(self):
        self.run_queued_release(split=True)

    def test_current_key_released(self):
        self.run_queued_release(state=False)

    def test_uncertain_key_state(self):
        self.run_queued_release(state=None)

    def test_observed_hold(self):
        self.run_queued_release(hold=True)

    def test_stall_after_arming(self):
        self.run_queued_release(hold=True, stall=True)

    def test_persistent_ioctl_failure_relinquishes_ownership(self):
        with tempfile.TemporaryDirectory() as directory:
            fifo, path = directory + '/events', directory + '/control.sock'
            os.mkfifo(fifo)
            writer = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            released, off = multiprocessing.Event(), multiprocessing.Event()
            def child():
                def broken(fd):
                    raise OSError('input query failed')
                b.serve(fifo, path, lambda *x: None, off.set, lambda fd: None,
                        **({"key_state": broken, "release_ownership": released.set}
                           if "release_ownership" in inspect.signature(b.serve).parameters
                           else {"key_state": broken}))
            process = multiprocessing.get_context('fork').Process(target=child)
            process.start()
            def query(command):
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(2)
                    client.connect(path)
                    client.sendall(command + b'\n')
                    return client.recv(100)
            def edge(value):
                now = time.monotonic()
                sec = int(now)
                os.write(writer, b.EVENT.pack(sec, int((now-sec)*1000000), 1, 116, value))
            try:
                deadline = time.monotonic() + 2
                while not os.path.exists(path) and process.is_alive():
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
                pending = socket.socket(socket.AF_UNIX)
                pending.settimeout(2)
                pending.connect(path)
                pending.sendall(b'CONFIRM 60\n')
                self.assertEqual(pending.recv(100), b'READY\n')
                for _ in range(3):
                    edge(0)
                    time.sleep(.06)
                    edge(1)
                    self.assertFalse(off.wait(3.2))
                self.assertTrue(released.wait(1), 'logind ownership was not released')
                self.assertEqual(pending.recv(100), b'FAILED INPUT\n')
                pending.close()
                self.assertEqual(query(b'STATUS'), b'FAILED INPUT\n')
                self.assertEqual(query(b'CONFIRM 10'), b'FAILED INPUT\n')
                self.assertEqual(query(b'LIVE 1'), b'FAILED INPUT\n')
                edge(0)
                time.sleep(.06)
                edge(1)
                self.assertFalse(off.wait(3.2), 'failed daemon authorized a hold')
                self.assertTrue(process.is_alive())
            finally:
                process.terminate()
                process.join(3)
                os.close(writer)

    def test_socket(self):
        with tempfile.TemporaryDirectory() as directory:
            fifo, path = directory + '/events', directory + '/control.sock'
            os.mkfifo(fifo)
            writer = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            indicated = multiprocessing.Queue()
            kwargs = {'indicate': lambda pending, ttl: indicated.put((pending, ttl))} if supports(b.serve, 'indicate') else {}
            with patch.object(b, 'COOLDOWN_MIN_S', .1, create=True):
                process = multiprocessing.get_context('fork').Process(
                    target=b.serve, args=(fifo, path, lambda *x: None, lambda: None, lambda fd: None), kwargs=kwargs)
                process.start()
            clients = []
            def connect(command):
                c = socket.socket(socket.AF_UNIX)
                c.settimeout(2)
                c.connect(path)
                clients.append(c)
                c.sendall(command)
                return c
            def tap():
                for value in (1, 0):
                    now = time.monotonic()
                    sec = int(now)
                    os.write(writer, b.EVENT.pack(sec, int((now - sec) * 1_000_000), 1, 116, value))
            try:
                deadline = time.monotonic() + 3
                while not os.path.exists(path):
                    if time.monotonic() > deadline:
                        self.fail('socket did not start')
                    time.sleep(.01)
                self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
                self.assertEqual(connect(b'LIVE 1\n').recv(100), b'OK\n')
                for command in (b'CONFIRM 0\n', b'CONFIRM 61\n', b'CONFIRM nan\n', b'CONFIRM 1\nLIVE 0\n', b'x' * 81):
                    self.assertEqual(connect(command).recv(100), b'ERROR\n')
                c = connect(b'CONFIRM 10\n')
                self.assertEqual(c.recv(100), b'READY\n')
                self.assertEqual(connect(b'CONFIRM 1\n').recv(100), b'BUSY\n')
                tap()
                time.sleep(.2)
                tap()
                self.assertEqual(c.recv(100), b'CONFIRMED\n')
                self.assertEqual(c.recv(100), b'')
                c = connect(b'CONFIRM 1\n')  # a confirmation leaves no cooldown
                self.assertEqual(c.recv(100), b'READY\n')
                self.assertEqual(c.recv(100), b'TIMEOUT\n')
                # The unconfirmed request was open 1 s: the slot stays closed 2 s.
                self.assertEqual(connect(b'CONFIRM 10\n').recv(100), b'BUSY\n')
                time.sleep(1.5)
                self.assertEqual(connect(b'CONFIRM 10\n').recv(100), b'BUSY\n')
                time.sleep(.55)
                c = connect(b'CONFIRM 10\n')
                self.assertEqual(c.recv(100), b'READY\n')
                c.close()  # disconnect: the second strike is four times the minimum
                time.sleep(.06)
                self.assertEqual(connect(b'CONFIRM 1\n').recv(100), b'BUSY\n')
                time.sleep(.45)
                c = connect(b'CONFIRM 1\n')
                self.assertEqual(c.recv(100), b'READY\n')
                self.assertEqual(c.recv(100), b'TIMEOUT\n')
                events = [indicated.get(timeout=1) for _ in range(8)]
                self.assertEqual(events, [(True, 10), (False, 0), (True, 1), (False, 0),
                                          (True, 10), (False, 0), (True, 1), (False, 0)])
            finally:
                for c in clients:
                    c.close()
                process.terminate()
                process.join(3)
                os.close(writer)


if __name__ == '__main__':
    unittest.main()

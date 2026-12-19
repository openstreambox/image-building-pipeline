"""Hardware-free production decoder, gesture and Unix socket contracts."""
import importlib.util
import inspect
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


class Gestures(unittest.TestCase):
    def setUp(self):
        self.lights, self.off, self.replies = [], [], []
        self.g = b.Gestures(lambda *x: self.lights.append(x), lambda: self.off.append(True))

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
        self.g.request_confirm(2, 1, self.replies.append)
        self.g.drop_request()
        self.tap(2.1)
        self.tap(2.3)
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
            self.g.tick(30)
            self.g.key(0, 31)
            self.assertEqual(self.off, [True])
            self.assertIn(('countdown', 3), self.lights)
            self.assertIn(('cancel', 0), self.lights)

    def test_refused_poweroff_keeps_the_daemon_up(self):
        calls = []
        def refused():
            calls.append(True)
            raise b.subprocess.CalledProcessError(1, ['/usr/bin/systemctl', 'poweroff'])
        self.g = b.Gestures(lambda *x: self.lights.append(x), refused)
        self.g.key(1, 0)
        self.g.tick(3)  # must not raise into serve()
        self.assertEqual(calls, [True])
        self.assertIn(('failed', 0), self.lights)
        self.assertNotIn(('shutdown', 0), self.lights)
        self.g.tick(4)
        self.assertEqual(calls, [True])  # one request per hold
        self.g.key(0, 5)
        self.g.key(1, 10)
        self.g.tick(13)
        self.assertEqual(calls, [True, True])  # the next full hold asks again

    def test_unanswered_poweroff_is_reported_not_raised(self):
        def hung():
            raise b.subprocess.TimeoutExpired(['/usr/bin/systemctl', 'poweroff'], 10)
        self.g = b.Gestures(lambda *x: self.lights.append(x), hung)
        self.g.key(1, 0)
        self.g.tick(3)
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


class Socket(unittest.TestCase):
    def run_queued_release(self, pause=False, split=False, state=True, hold=False):
        with tempfile.TemporaryDirectory() as directory:
            fifo, path = directory + '/events', directory + '/control.sock'
            os.mkfifo(fifo)
            writer = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            read_gate, resume, ready, off = [multiprocessing.Event() for _ in range(4)]
            def child():
                original = b.os.read
                first = True
                def read(fd, size):
                    nonlocal first
                    data = original(fd, size)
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
                        self.assertTrue(off.wait(3.5), 'continuous observed hold did not fire')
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
            process = multiprocessing.get_context('fork').Process(target=b.serve, args=(fifo, path, lambda *x: None, lambda: None, lambda fd: None))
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
                c = connect(b'CONFIRM 1\n')
                self.assertEqual(c.recv(100), b'READY\n')
                self.assertEqual(c.recv(100), b'TIMEOUT\n')
                c = connect(b'CONFIRM 10\n')
                self.assertEqual(c.recv(100), b'READY\n')
                c.close()
                time.sleep(.06)
                c = connect(b'CONFIRM 1\n')
                self.assertEqual(c.recv(100), b'READY\n')
            finally:
                for c in clients:
                    c.close()
                process.terminate()
                process.join(3)
                os.close(writer)


if __name__ == '__main__':
    unittest.main()

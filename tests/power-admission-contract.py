"""Hardware-free contracts for the power admission broker.

Real Unix sockets with socket-bound peer pidfds, a real pseudo-terminal for the
operator prompt and real flock/fcntl locks; only systemd, logind and RAUC are
answered by a fake command runner. The real-logind behaviour is covered by the
opt-in tests/real-power-admission.sh.
"""
import atexit
import errno
import fcntl
import json
import importlib.util
import inspect
import os
import pty
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
RUN = tempfile.mkdtemp(prefix='power-admission-')
atexit.register(shutil.rmtree, RUN, ignore_errors=True)
os.environ['CERALIVE_POWER_RUN_DIR'] = RUN
spec = importlib.util.spec_from_file_location('broker', ROOT / 'mkosi/runtime/power/ceralive-power-broker.py')
broker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(broker)


def property_get(argv):
    """The property a `busctl call … Properties Get` with a 5 s timeout reads,
    else None."""
    head = ['busctl', '--system', '--timeout=5', 'call']
    if argv[:4] == head and argv[6:9] == ['org.freedesktop.DBus.Properties', 'Get', 'ss'] and len(argv) == 11:
        return argv[10]
    return None


class FakeSystem:
    """Answers the commands the broker and drain run."""

    def __init__(self):
        self.installing = False
        self.units = []
        self.receipts = []
        self.rauc_pid = None
        self.rauc_pids = []  # successive owners, one per lookup (the last one stays)
        self.on_lookup = None
        self.rauc_unit = 'inactive'
        self.preparing = False  # logind's PreparingForShutdown
        self.jobs = []  # queued systemd jobs, as `systemctl list-jobs` rows
        self.system_state = 'running'
        self.logind = 'ok'  # ok | refuse | hang
        self.ceraui = 'inactive'  # ceralive.service ActiveState
        self.guard = None  # CeraUI's OS-stage guard: {'dir', 'token', 'holder' fd or None}
        self.guard_exits = True  # the guard reads its release token (the packaged loop does)
        self.progress = None  # RAUC's Installer.Progress percentage, None when unreadable
        self.calls = []

    def hold_stage_lease(self, directory, token, holder=None):
        """The packaged guard's state while it holds the update lock: a 0700
        directory with its token and its ready mark, the unit executing."""
        os.makedirs(directory, mode=0o700, exist_ok=True)
        for name in ('token', 'ready'):
            path = os.path.join(directory, name)
            with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w') as out:
                out.write(token + '\n')
        self.guard = {'dir': directory, 'token': token, 'holder': holder}

    def guard_gone(self):
        if self.guard and self.guard['holder'] is not None:
            os.close(self.guard['holder'])
        self.guard = None

    def guard_tick(self):
        """The guard's loop: it exits once the release file holds its token."""
        if not self.guard or not self.guard_exits:
            return
        try:
            release = Path(self.guard['dir'], 'release').read_text()
        except OSError:
            return
        if release.strip() == self.guard['token']:
            self.guard_gone()

    def __call__(self, argv, timeout):
        self.calls.append(argv)
        out = lambda code=0, stdout='', stderr='': subprocess.CompletedProcess(argv, code, stdout, stderr)
        if argv[:1] == ['busctl'] and 'get-property' in argv:
            # systemd 257's get-property ignores --timeout (a 25 s wait on a
            # hung daemon): property reads are Properties.Get calls.
            raise subprocess.TimeoutExpired(argv, timeout)
        prop = property_get(argv)
        if prop == 'PreparingForShutdown':
            return out(0, 'v b true\n' if self.preparing else 'v b false\n')
        if prop == 'Progress':
            if self.progress is None:
                return out(1, '', 'Call failed: Connection timed out\n')
            return out(0, f'v (isi) {self.progress} "Copying image to rootfs.1" 1\n')
        if prop == 'Operation':
            return out(0, 'v s "installing"\n' if self.installing else 'v s "idle"\n')
        if argv[:2] == ['systemctl', 'list-jobs']:
            return out(0, ''.join(f'{i} {unit} start waiting\n' for i, unit in enumerate(self.jobs, 1)))
        if argv[:1] == ['busctl'] and 'GetConnectionUnixProcessID' in argv:
            if self.on_lookup:
                self.on_lookup()
            if self.rauc_pids:
                self.rauc_pid = self.rauc_pids.pop(0) if len(self.rauc_pids) > 1 else self.rauc_pids[0]
            if self.rauc_pid is None:
                return out(1, '', 'Call failed: The name de.pengutronix.rauc does not have an owner (NameHasNoOwner)\n')
            return out(0, f'u {self.rauc_pid}\n')
        if argv[:1] == ['dbus-send']:
            if self.logind == 'hang':
                raise subprocess.TimeoutExpired(argv, timeout)
            if self.logind == 'refuse':
                return out(1, '', 'Error org.freedesktop.DBus.Error.AccessDenied: Access denied\n')
            if self.logind == 'noreply':
                return out(1, '', 'Error org.freedesktop.DBus.Error.NoReply: Did not receive a reply\n')
            if self.logind == 'unknown':
                return out(1, '', 'Error org.freedesktop.DBus.Error.ServiceUnknown: The name is not activatable\n')
            if self.logind == 'noname':
                return out(1, '', 'Failed to open connection to "system" message bus\n')
            return out(0, 'method return time=1\n')
        if argv[:2] == ['systemctl', 'list-units']:
            self.guard_tick()
            rows = [f'{unit} loaded active running x' for unit in self.units]
            if self.guard:
                rows.append('ceralive-os-stage-guard.service loaded active running x')
            rows += [f'{unit} loaded active exited x' for unit in self.receipts]
            return out(0, ''.join(row + '\n' for row in rows))
        if argv[:2] == ['systemctl', 'show'] and '--property=ControlGroup' in argv:
            return out(0, f'/system.slice/{argv[-1]}\n')
        if argv[:2] == ['systemctl', 'show'] and 'rauc.service' in argv:
            return out(0, self.rauc_unit + '\n')
        if argv[:2] == ['systemctl', 'show'] and 'ceralive.service' in argv:
            return out(0, self.ceraui + '\n')
        if argv[:2] == ['systemctl', 'kill'] and 'ceralive-os-stage-guard.service' in argv:
            self.guard_gone()
            return out(0)
        if argv[:2] == ['systemctl', 'is-system-running']:
            return out(0, self.system_state + '\n')
        if argv[:2] == ['systemctl', 'is-active']:
            return out(3, 'inactive\n')
        return out(0)

    def submissions(self):
        return [argv for argv in self.calls if argv[:1] == ['dbus-send']]

    def kills(self):
        return [argv for argv in self.calls if argv[:2] == ['systemctl', 'kill']]


class Harness(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix='broker-')
        # Cleanups run after tearDown, so the broker and listener are gone first.
        self.addCleanup(shutil.rmtree, self.dir)
        self.paths = {name: os.path.join(self.dir, name) for name in ('update.lock', 'lock-frontend', 'activate.lock')}
        for path in self.paths.values():
            Path(path).touch()
        self.fence_dir = os.path.join(self.dir, 'fence.d')
        self.fence = os.path.join(self.fence_dir, 'broker')
        self.state = os.path.join(self.dir, 'state.json')
        self.proc = os.path.join(self.dir, 'proc')
        os.makedirs(os.path.join(self.proc, '4242'))
        Path(self.proc, '4242', 'cmdline').write_bytes(b'/usr/bin/rauc\0--mount=/run/rauc/mnt\0service\0')
        Path(self.proc, '4242', 'mountinfo').write_text('')
        self.rauc_proc(4242, start=777)
        self.patches = [
            patch.object(broker, 'UPDATE_LOCK', self.paths['update.lock']),
            patch.object(broker, 'DPKG_LOCK', self.paths['lock-frontend']),
            patch.object(broker, 'ACTIVATION_LOCK', self.paths['activate.lock']),
            # Unprivileged tests can't read PID 1's namespace; same host namespace.
            patch.object(broker, 'SYSTEM_MOUNT_NS', '/proc/self/ns/mnt'),
            patch.object(broker, 'PROC_ROOT', self.proc),
            patch.object(broker, 'RAUC_SYSTEM_CONF', os.path.join(self.dir, 'system.conf')),
            patch.object(broker, 'FENCE_DIR', self.fence_dir),
            patch.object(broker, 'STATE_FILE', self.state),
            patch.object(broker, 'RUN_DIR', self.dir),
        ]
        for p in self.patches:
            p.start()
        # A socket path stops at 107 bytes and TMPDIR can be long: bind and
        # connect through a descriptor of this directory, a short path that
        # resolves to it in this process and in children that inherit it.
        self.dir_fd = os.open(self.dir, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.dir_fd)
        self.sock_path = f'/proc/self/fd/{self.dir_fd}/request.sock'
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.sock_path)
        self.listener.listen(8)
        self.system = FakeSystem()
        self.system.rauc_pid = 4242  # RAUC's service runs, idle
        self.system.rauc_unit = 'active'
        self.clock = [1000.0]
        self.broker = self.new_broker()
        self.children = []

    def tearDown(self):
        for pid, fd in self.children:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass
            if fd is not None:
                os.close(fd)
        self.broker.release()
        self.listener.close()
        for p in self.patches:
            p.stop()

    def rauc_proc(self, pid, start, mounts=()):
        os.makedirs(os.path.join(self.proc, str(pid)), exist_ok=True)
        Path(self.proc, str(pid), 'cmdline').write_bytes(b'/usr/bin/rauc\0--mount=/run/rauc/mnt\0service\0')
        Path(self.proc, str(pid), 'mountinfo').write_text(
            ''.join(f'36 25 0:31 / {m} ro - squashfs /dev/loop3 ro\n' for m in mounts))
        Path(self.proc, str(pid), 'stat').write_text(
            f'{pid} (rauc) S 1 {pid} {pid} 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 3 0 {start} 1000 100\n')

    def persisted(self, request_id):
        """The broker's persisted record of one request, as CeraUI reads it."""
        try:
            document = json.loads(self.state_json())
        except (OSError, ValueError):
            return None
        if isinstance(document.get('requests'), dict):
            return document['requests'].get(request_id)
        try:
            return json.loads(Path(self.dir, 'requests', request_id + '.json').read_text())
        except OSError:
            return None

    def new_broker(self):
        return broker.Broker(self.listener, runner=self.system, clock=lambda: self.clock[0], start_committer=False)

    def state_json(self):
        return Path(self.state).read_text()

    def pump(self, until, rounds=200):
        for _ in range(rounds):
            self.broker.step(0.02)
            with self.broker.lock:
                self.broker.committer.step()
            self.broker.deliver()
            if until():
                return True
        return False

    def connect(self, action=b'POWEROFF\n'):
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.connect(self.sock_path)
        conn.sendall(action)
        conn.setblocking(False)
        return conn

    def lines(self, conn):
        try:
            return conn.recv(4096).decode().splitlines()
        except BlockingIOError:
            return []

    def operator_on_pty(self, action=b'POWEROFF\n', before_connect=None):
        """A client in its own session with a pty as its controlling terminal,
        in the foreground, like an interactive shell command."""
        out_r, out_w = os.pipe()
        pid, master = pty.fork()
        if pid == 0:
            os.close(out_r)
            # A real client is its own process: drop the copies of the broker's
            # lock descriptors this fork inherited (a flock lives as long as any
            # copy of its descriptor).
            for fd in list(self.broker.locks.values()):
                if fd is not None:
                    os.close(fd)
            if before_connect:
                before_connect()
            conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.connect(self.sock_path)
            conn.sendall(action)
            while True:
                data = conn.recv(4096)
                if not data:
                    break
                os.write(out_w, data)
            os._exit(0)
        os.close(out_w)
        self.children.append((pid, master))
        os.set_blocking(out_r, False)
        return pid, master, out_r

    @staticmethod
    def read_pipe(fd):
        try:
            return os.read(fd, 4096).decode()
        except BlockingIOError:
            return ''

    @staticmethod
    def read_master(master):
        data = b''
        while select.select([master], [], [], 0.05)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            data += chunk
        return data.decode(errors='replace')


class Operator(Harness):
    def setUp(self):
        super().setUp()
        self.op = patch.object(broker, 'is_operator', lambda uid, gid: True)
        self.op.start()

    def tearDown(self):
        self.op.stop()
        super().tearDown()

    def test_typed_word_on_own_terminal_admits_and_submits_to_logind_only(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)), 'no prompt on the terminal')
        os.write(master, b'poweroff\n')
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        submitted = self.system.submissions()
        self.assertEqual(len(submitted), 1)
        self.assertEqual(submitted[0][-2:], ['org.freedesktop.login1.Manager.PowerOffWithFlags', f'uint64:{broker.SKIP_INHIBITORS}'])
        self.assertNotIn('systemctl', [argv[0] for argv in self.system.calls if 'poweroff' in argv])
        self.assertTrue(self.pump(lambda: 'SUBMITTED' in self.read_pipe(out) or self.broker.committed['stage'] == 'submitted'))
        self.assertEqual(self.broker.committed['stage'], 'submitted')
        self.assertIn('update', self.broker.locks, 'new writers stay fenced after submission')
        self.assertNotIn('dpkg', self.broker.locks, 'dpkg released so the shutdown drain cannot wait on the broker')

    def test_input_typed_before_the_prompt_never_counts(self):
        pid, master, out = self.operator_on_pty()
        os.write(master, b'poweroff\n')  # queued before the broker prompts
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        self.pump(lambda: False, rounds=20)
        self.assertEqual(self.system.submissions(), [])
        self.assertIsNone(self.broker.committed)

    def test_wrong_word_is_refused(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        os.write(master, b'yes\n')
        self.assertTrue(self.pump(lambda: 'REFUSED not confirmed' in self.read_pipe(out)))
        self.assertIsNone(self.broker.committed)
        self.assertEqual(self.system.submissions(), [])

    def test_no_terminal_is_refused(self):
        conn = self.connect()
        self.assertTrue(self.pump(lambda: any('REFUSED needs your own terminal' in l for l in self.lines(conn))))
        self.assertIsNone(self.broker.committed)

    def test_prompt_times_out(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        self.clock[0] += broker.PROMPT_S + 1
        self.assertTrue(self.pump(lambda: 'REFUSED timed out' in self.read_pipe(out)))
        self.assertIsNone(self.broker.committed)

    def test_caller_exit_during_prompt_is_refused(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        self.children = [(p, m) for p, m in self.children if p != pid] + [(pid, master)]
        self.assertTrue(self.pump(lambda: not self.broker.prompts, rounds=50), 'prompt outlived its caller')
        self.assertIsNone(self.broker.committed)

    def test_a_pending_prompt_never_blocks_the_button(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        self.assertEqual(len(self.broker.prompts), 1)
        # The operator hasn't answered; the button's hold arrives meanwhile.
        with patch.object(broker, 'system_unit', lambda pidfd: 'ceralive-button.service'), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))), \
             patch.object(broker, 'is_operator', lambda uid, gid: False):
            conn = self.connect()
            got = []
            self.assertTrue(self.pump(lambda: got.extend(self.lines(conn)) or any(l.startswith('SUBMITTED') for l in got)))
        self.assertEqual(self.broker.committed['origin'], 'button')
        self.assertEqual(len(self.system.submissions()), 1)
        # The late answer joins the committed power-off instead of a second submission.
        os.write(master, b'poweroff\n')
        self.pump(lambda: 'PENDING poweroff' in self.read_pipe(out), rounds=50)
        self.assertEqual(len(self.system.submissions()), 1)

    def test_button_is_served_when_operators_fill_the_socket(self):
        flood = [socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) for _ in range(broker.MAX_CONNECTIONS + 4)]
        for c in flood:
            c.connect(self.sock_path)
            self.broker.step(0)  # accept as they come; the listen backlog is small
        self.pump(lambda: len(self.broker.requests) >= broker.MAX_CONNECTIONS, rounds=50)
        self.assertEqual(len(self.broker.requests), broker.MAX_CONNECTIONS)
        with patch.object(broker, 'system_unit', lambda pidfd: 'ceralive-button.service'), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect()
            got = []
            self.assertTrue(self.pump(lambda: got.extend(self.lines(conn)) or any(l.startswith('SUBMITTED') for l in got)))
        for c in flood:
            c.close()

    def test_one_prompt_per_terminal(self):
        pid, master, out = self.operator_on_pty()
        self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
        rdev = next(iter(self.broker.prompts))
        self.assertEqual(len(self.broker.prompts), 1)
        self.assertIn(rdev, self.broker.prompts)


class Origins(Harness):
    def as_unit(self, unit, uid=0):
        return [patch.object(broker, 'system_unit', lambda pidfd: unit),
                patch.object(broker, 'peer_identity', self.fake_identity(uid))]

    def fake_identity(self, uid):
        real = broker.peer_identity
        def identity(conn):
            pid, _, gid, pidfd = real(conn)
            return pid, uid, gid, pidfd
        return identity

    def run_as(self, unit, action=b'POWEROFF\n', uid=0):
        patches = self.as_unit(unit, uid)
        for p in patches:
            p.start()
        try:
            conn = self.connect(action)
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or any(l.split()[0] in ('SUBMITTED', 'REFUSED', 'FAILED', 'UNCERTAIN', 'PENDING') for l in got))
            return conn, got
        finally:
            for p in patches:
                p.stop()

    def test_button_hold_is_its_own_intent(self):
        conn, got = self.run_as('ceralive-button.service')
        self.assertTrue(any(l.startswith('ADMITTED poweroff ') for l in got), got)
        self.assertEqual(self.broker.committed['origin'], 'button')
        self.assertEqual(len(self.system.submissions()), 1)

    def test_button_may_not_reboot(self):
        conn, got = self.run_as('ceralive-button.service', b'REBOOT\n')
        self.assertIn('REFUSED the button may only power off', got)
        self.assertIsNone(self.broker.committed)

    def test_ceraui_admitted_reboot(self):
        conn, got = self.run_as('ceralive.service', b'REBOOT\n')
        self.assertTrue(any(l.startswith('ADMITTED reboot ') for l in got), got)
        self.assertEqual(self.system.submissions()[0][-2], 'org.freedesktop.login1.Manager.RebootWithFlags')

    def test_lookalike_units_and_non_root_get_no_service_origin(self):
        for unit, uid in (('ceralive.service', 1000), ('ceralive-button.service', 65534),
                          ('evil-ceralive.service', 0), (None, 0)):
            with patch.object(broker, 'is_operator', lambda u, g: False):
                conn, got = self.run_as(unit, uid=uid)
            self.assertIn('REFUSED not an operator', got, (unit, uid))
            self.assertIsNone(self.broker.committed)

    def test_unverifiable_peer_fails_closed(self):
        def broken(conn):
            raise broker.PeerError('no peer pidfd (Protocol not available)')
        with patch.object(broker, 'peer_identity', broken):
            conn = self.connect()
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or bool(got))
        self.assertTrue(got[0].startswith('REFUSED unverifiable caller'))

    def test_duplicate_joins_and_conflict_is_refused(self):
        self.system.installing = True  # keep the first request waiting
        conn, got = self.run_as('ceralive-button.service')
        self.assertEqual(self.broker.committed['stage'], 'drain')
        conn2, got2 = self.run_as('ceralive.service')
        self.assertTrue(any(l.startswith('PENDING poweroff ') for l in got2), got2)
        conn3, got3 = self.run_as('ceralive.service', b'REBOOT\n')
        self.assertIn('REFUSED poweroff already pending', got3)
        self.assertEqual(self.system.submissions(), [])

    def test_client_leaving_after_admission_does_not_cancel(self):
        self.system.installing = True
        conn, got = self.run_as('ceralive.service')
        conn.close()
        self.pump(lambda: False, rounds=5)
        self.system.installing = False
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        self.assertEqual(len(self.system.submissions()), 1)


class Client(Harness):
    def run_client(self, unit, name='ceralive-poweroff'):
        client = os.path.join(self.dir, name)
        os.symlink(ROOT / 'mkosi/runtime/power/ceralive-poweroff', client)
        env = dict(os.environ, CERALIVE_POWER_SOCKET=self.sock_path)
        with patch.object(broker, 'system_unit', lambda pidfd: unit), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            proc = subprocess.Popen([sys.executable, '-I', client, '--no-wait'], env=env, pass_fds=(self.dir_fd,),
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.pump(lambda: proc.poll() is not None, rounds=300)
        out, _ = proc.communicate(timeout=5)
        return proc.returncode, out.strip()

    def test_no_wait_returns_on_admission_for_ceraui(self):
        self.system.installing = True  # admitted, still waiting for the write
        code, out = self.run_client('ceralive.service', 'ceralive-reboot')
        self.assertEqual(code, 0)
        self.assertRegex(out, r'^ADMITTED reboot [0-9a-f]{12}$')
        self.assertEqual(self.system.submissions(), [])

    def test_no_wait_reports_a_refusal(self):
        code, out = self.run_client('ceralive-button.service', 'ceralive-reboot')
        self.assertEqual(code, 1)
        self.assertEqual(out, 'REFUSED the button may only power off')

    def test_other_arguments_are_rejected(self):
        out = subprocess.run([sys.executable, '-I', str(ROOT / 'mkosi/runtime/power/ceralive-poweroff'), '--now'],
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 64)


class Draining(Harness):
    def admit_button(self):
        with patch.object(broker, 'system_unit', lambda pidfd: 'ceralive-button.service'), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect()
            self.pump(lambda: self.broker.committed is not None)
        return conn

    def test_running_rauc_install_is_waited_for_then_submitted(self):
        self.system.installing = True
        self.admit_button()
        self.pump(lambda: False, rounds=10)
        self.assertEqual(self.system.submissions(), [])
        state = self.state_json()
        self.assertIn('"waiting"', state)
        self.assertIn('os-install', state)
        self.system.installing = False
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_a_writer_holding_the_update_lock_is_waited_for(self):
        holder = os.open(self.paths['update.lock'], os.O_RDWR)
        fcntl.flock(holder, fcntl.LOCK_EX)
        try:
            self.admit_button()
            self.pump(lambda: False, rounds=10)
            self.assertEqual(self.system.submissions(), [])
            self.assertIn('update lock', self.state_json())
        finally:
            os.close(holder)
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_new_writers_are_fenced_once_admitted(self):
        self.system.installing = True
        self.admit_button()
        self.pump(lambda: 'update' in self.broker.locks)
        writer = os.open(self.paths['update.lock'], os.O_RDWR)
        try:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)  # what the update units do (flock -n)
        finally:
            os.close(writer)

    def test_dpkg_held_by_another_process_is_waited_for(self):
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            fd = os.open(self.paths['lock-frontend'], os.O_RDWR)
            fcntl.lockf(fd, fcntl.LOCK_EX)
            os.write(w, b'x')
            time.sleep(30)
            os._exit(0)
        os.read(r, 1)
        try:
            self.admit_button()
            self.pump(lambda: False, rounds=10)
            self.assertEqual(self.system.submissions(), [])
            self.assertIn('package-install', self.state_json())
        finally:
            os.kill(pid, 9)
            os.waitpid(pid, 0)
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_a_request_still_waiting_at_the_bound_goes_on_to_logind(self):
        # Formerly reported `stuck` and waited on; the shutdown drain now owns
        # the writers once the bound has passed (AdmissionBound below).
        self.system.installing = True
        self.admit_button()
        self.clock[0] += broker.ADMISSION_BOUND_S + 1
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        self.assertNotIn('"stuck"', self.state_json())
        self.assertIn('"went_ahead"', self.state_json())

    def test_logind_refusal_fails_closed_and_releases_the_fence(self):
        self.system.logind = 'refuse'
        self.admit_button()
        self.pump(lambda: self.broker.committed is None)
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertIn('"failed"', self.state_json())
        self.assertEqual(self.broker.locks, {})

    def test_unanswered_logind_is_uncertain_and_never_retried(self):
        self.system.logind = 'hang'
        self.admit_button()
        self.pump(lambda: False, rounds=20)
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertEqual(self.broker.committed['stage'], 'uncertain')
        self.assertIn('update', self.broker.locks)


class AdmissionBound(Draining):
    """A deliberate request waits ADMISSION_BOUND_S at most before logind, on the
    fake clock; the shutdown drain then waits for the writers (DrainBound)."""

    BOUND = broker.ADMISSION_BOUND_S

    def setUp(self):
        super().setUp()
        self.boot = patch.object(broker, 'boot_clock', lambda: self.clock[0] + 50000.0)
        self.boot.start()
        self.addCleanup(self.boot.stop)

    def admit(self, unit, action=b'POWEROFF\n'):
        with patch.object(broker, 'system_unit', lambda pidfd: unit), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect(action)
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or any(l.split()[0] in ('ADMITTED', 'PENDING') for l in got))
        self.assertTrue(any(l.split()[0] in ('ADMITTED', 'PENDING') for l in got), got)
        return conn, got

    def walls(self):
        return [argv[1] for argv in self.system.calls if argv[0] == 'wall']

    def wait_until_just_before_the_bound(self):
        self.pump(lambda: False, rounds=5)
        self.clock[0] += self.BOUND - 1
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [], 'went ahead before the bound')
        self.assertEqual(json.loads(self.state_json())['state'], 'waiting')

    def assert_went_ahead(self, request_id, writer, method, conn=None, got=()):
        self.clock[0] += 1  # exactly at the bound
        self.assertTrue(self.pump(lambda: self.system.submissions()), 'still waiting at the bound')
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertEqual(self.system.submissions()[0][-2], method)
        record = self.persisted(request_id)
        self.assertEqual(record['state'], 'submitted')
        self.assertIn(writer, record['went_ahead'])
        self.assertEqual(record['waited'], self.BOUND)
        self.assertIn('went ahead after 900 s waiting for', record['detail'])
        self.assertIn('the shutdown still waits for running writes', record['detail'])
        walls = self.walls()
        self.assertEqual(len(walls), 1, walls)
        self.assertIn(request_id, walls[0])
        self.assertIn(writer, walls[0])
        if conn is not None:
            lines = list(got)
            self.assertTrue(self.pump(lambda: lines.extend(self.lines(conn)) or
                                      any(l.startswith('SUBMITTED') for l in lines)), lines)
            self.assertTrue(any(l.startswith('SUBMITTING went ahead after 900 s') for l in lines), lines)
            self.assertTrue(any(l.startswith('SUBMITTED went ahead after 900 s') for l in lines), lines)

    def test_button_poweroff_goes_ahead_at_the_bound(self):
        self.system.installing = True  # a RAUC install that never ends
        conn, got = self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        self.assert_went_ahead(request_id, 'os-install', 'org.freedesktop.login1.Manager.PowerOffWithFlags', conn, got)

    def test_ceraui_reboot_goes_ahead_at_the_bound(self):
        holder = os.open(self.paths['update.lock'], os.O_RDWR)  # an update that never lets go
        self.addCleanup(os.close, holder)
        fcntl.flock(holder, fcntl.LOCK_EX)
        conn, got = self.admit('ceralive.service', b'REBOOT\n')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        self.assert_went_ahead(request_id, 'update lock', 'org.freedesktop.login1.Manager.RebootWithFlags', conn, got)

    def test_waited_stays_current_while_waiting(self):
        self.system.installing = True
        conn, got = self.admit('ceralive-button.service')
        self.addCleanup(conn.close)
        request_id = self.broker.committed['id']
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.persisted(request_id)['waited'], 0)
        start = self.clock[0]
        for elapsed in (60, 300, self.BOUND - 1):
            self.clock[0] = start + elapsed
            self.pump(lambda: False, rounds=5)
            record = self.persisted(request_id)
            self.assertEqual((record['state'], record['waited']), ('waiting', elapsed))
            self.assertEqual(json.loads(self.state_json())['waited'], elapsed)
        lines = list(got)
        self.pump(lambda: lines.extend(self.lines(conn)) or False, rounds=5)
        self.assertEqual(sum(l.startswith('WAITING') for l in lines), 1, lines)
        self.assertEqual(self.system.submissions(), [])

    def test_waited_is_written_again_after_5_s_of_the_same_wait(self):
        self.system.installing = True
        conn, _ = self.admit('ceralive-button.service')
        self.addCleanup(conn.close)
        request_id = self.broker.committed['id']
        self.pump(lambda: False, rounds=5)
        start = self.clock[0]
        self.clock[0] = start + 100
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.persisted(request_id)['waited'], 100)
        self.clock[0] = start + 104
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.persisted(request_id)['waited'], 100)
        self.clock[0] = start + 105
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.persisted(request_id)['waited'], 105)

    def test_a_wait_that_could_not_be_recorded_is_told_once_it_is(self):
        self.system.installing = True
        real = broker.write_json
        def failing(path, record):
            if record.get('state') == 'waiting':
                raise OSError(errno.ENOSPC, 'No space left on device')
            return real(path, record)
        with patch.object(broker, 'write_json', failing):
            conn, got = self.admit('ceralive-button.service')
            self.addCleanup(conn.close)
            request_id = self.broker.committed['id']
            lines = list(got)
            self.pump(lambda: lines.extend(self.lines(conn)) or False, rounds=5)
            self.assertEqual(sum(l.startswith('WAITING') for l in lines), 0, lines)
            self.assertNotEqual(self.persisted(request_id)['state'], 'waiting')
        self.clock[0] += 1
        self.pump(lambda: lines.extend(self.lines(conn)) or False, rounds=5)
        self.assertEqual(sum(l.startswith('WAITING') for l in lines), 1, lines)
        self.assertEqual(self.persisted(request_id)['state'], 'waiting')

    def test_a_request_that_joins_later_shares_the_first_ones_bound(self):
        self.system.installing = True
        self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.clock[0] += self.BOUND - 10
        conn, got = self.admit('ceralive.service')
        self.assertTrue(any(l.startswith(f'PENDING poweroff {request_id}') for l in got), got)
        self.clock[0] += 9
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])
        self.assert_went_ahead(request_id, 'os-install', 'org.freedesktop.login1.Manager.PowerOffWithFlags', conn, got)

    def test_an_unwritable_fence_goes_ahead_at_the_bound(self):
        real = broker.put_fence
        def put_fence(owner, content):
            if owner == 'broker':
                raise OSError(errno.ENOSPC, 'No space left on device')
            return real(owner, content)
        with patch.object(broker, 'put_fence', put_fence):
            self.admit('ceralive-button.service')
            request_id = self.broker.committed['id']
            self.wait_until_just_before_the_bound()
            self.assertIn('install fence (No space left on device)', self.persisted(request_id)['detail'])
            self.assertEqual(self.broker.locks, {}, 'locks taken before the fence was in place')
            self.assert_went_ahead(request_id, 'install fence', 'org.freedesktop.login1.Manager.PowerOffWithFlags')

    def test_a_broker_restart_keeps_the_bound_from_the_admission(self):
        self.system.installing = True
        conn, _ = self.admit('ceralive-button.service')
        self.addCleanup(conn.close)
        request_id = self.broker.committed['id']
        self.clock[0] += self.BOUND - 60
        self.pump(lambda: False, rounds=5)
        self.broker.release()
        self.broker = self.new_broker()  # Restart=always: back a second later
        self.assertEqual(self.broker.committed['id'], request_id)
        resumed = self.persisted(request_id)
        self.assertEqual((resumed['state'], resumed['detail']), ('waiting', 'resumed after a broker restart'))
        self.assertAlmostEqual(resumed['waited'], self.BOUND - 60, delta=1)
        self.clock[0] += 59
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])
        self.assert_went_ahead(request_id, 'os-install', 'org.freedesktop.login1.Manager.PowerOffWithFlags')

    def test_an_admission_time_from_another_boot_or_unusable_restarts_the_bound(self):
        for admitted, boot in ((49000.0, 'other-boot'), ('49000', None), (True, None), (float('-inf'), None)):
            with self.subTest(admitted=admitted, boot=boot):
                record = {'state': 'waiting', 'id': 'abcabcabcabc', 'action': 'poweroff', 'origin': 'button',
                          'boot_id': boot or broker.boot_id(), 'admitted': admitted}
                Path(self.state).write_text(json.dumps(dict(record, requests={'abcabcabcabc': record})))
                self.broker.release()
                self.broker = self.new_broker()
                self.assertEqual(self.broker.committed['since'], self.clock[0])

    def scratch_dir(self):
        path = tempfile.mkdtemp(prefix='bound-')
        self.addCleanup(shutil.rmtree, path)
        return path

    def hold_dpkg_elsewhere(self):
        """dpkg's lock held by another process, as by dpkg in a login session."""
        ready_r, ready_w = os.pipe()
        done_r, done_w = os.pipe()
        pid = os.fork()
        if pid == 0:
            fd = os.open(self.paths['lock-frontend'], os.O_RDWR)
            fcntl.lockf(fd, fcntl.LOCK_EX)
            os.write(ready_w, b'x')
            os.read(done_r, 1)
            os._exit(0)
        os.read(ready_r, 1)
        def let_go():
            os.write(done_w, b'x')
            os.waitpid(pid, 0)
            for fd in (ready_r, ready_w, done_r, done_w):
                os.close(fd)
        self.addCleanup(let_go)

    def test_dpkg_outside_the_update_units_waits_the_package_bound(self):
        self.hold_dpkg_elsewhere()
        self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.pump(lambda: False, rounds=5)
        self.clock[0] += self.BOUND + 60
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [], 'a login-session dpkg would be stopped beside the drain')
        self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 61
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])
        self.clock[0] += 1
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        record = self.persisted(request_id)
        self.assertEqual((record['state'], record['went_ahead'], record['waited']),
                         ('submitted', 'package-install (dpkg)', broker.PACKAGE_BOUND_S))
        # The shutdown stops such an install with its session: no 2 h promise.
        for text in (record['detail'], self.walls()[-1]):
            self.assertIn('stopped with its session or unit when the shutdown starts', text)
            self.assertNotIn('2 hours', text)

    def hold_update_lock(self):
        holder = os.open(self.paths['update.lock'], os.O_RDWR)  # an update that never lets go
        self.addCleanup(os.close, holder)
        fcntl.flock(holder, fcntl.LOCK_EX)

    def test_dpkg_outside_the_update_units_is_seen_behind_a_held_update_lock(self):
        self.hold_update_lock()
        self.hold_dpkg_elsewhere()
        self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.pump(lambda: False, rounds=5)
        self.clock[0] += self.BOUND + 60
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [], 'a login-session dpkg hidden behind the update lock')
        self.assertIn('package-install (dpkg, ', self.persisted(request_id)['detail'])
        self.assertNotIn('dpkg', self.broker.locks)
        self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 60
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_dpkg_outside_the_update_units_is_seen_behind_an_unwritable_fence(self):
        self.hold_dpkg_elsewhere()
        with patch.object(broker, 'put_fence', lambda owner, content: (_ for _ in ()).throw(OSError(errno.EROFS, 'Read-only file system'))):
            self.admit('ceralive-button.service')
            self.pump(lambda: False, rounds=5)
            self.clock[0] += self.BOUND + 60
            self.pump(lambda: False, rounds=5)
            self.assertEqual(self.system.submissions(), [], 'a login-session dpkg hidden behind the fence error')
            self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 60
            self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_update_units_own_dpkg_keeps_the_bound(self):
        self.hold_update_lock()
        self.hold_dpkg_elsewhere()
        with patch.object(broker, 'holder_cgroup', lambda pid, proc=None: '/system.slice/ceralive-support-deb-ab12.service'):
            conn, got = self.admit('ceralive.service', b'REBOOT\n')
            request_id = self.broker.committed['id']
            self.wait_until_just_before_the_bound()
            self.assert_went_ahead(request_id, 'update lock', 'org.freedesktop.login1.Manager.RebootWithFlags', conn, got)

    def test_a_user_service_named_like_an_update_unit_waits_the_package_bound(self):
        self.hold_update_lock()
        self.hold_dpkg_elsewhere()
        user = '/user.slice/user-1000.slice/user@1000.service/app.slice/ceralive-software-update.service'
        with patch.object(broker, 'holder_cgroup', lambda pid, proc=None: user):
            self.admit('ceralive-button.service')
            self.pump(lambda: False, rounds=5)
            self.clock[0] += self.BOUND + 60
            self.pump(lambda: False, rounds=5)
            self.assertEqual(self.system.submissions(), [], 'a user service taken for an update unit')
            self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 60
            self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_update_lock_that_cannot_be_taken_goes_ahead_at_the_bound(self):
        real = fcntl.flock
        def flock(fd, op):
            if isinstance(fd, int) and op & fcntl.LOCK_NB and os.path.samestat(os.fstat(fd), os.stat(self.paths['update.lock'])):
                raise OSError(errno.ENOLCK, 'No locks available')
            return real(fd, op)
        with patch.object(broker.fcntl, 'flock', flock):
            self.admit('ceralive.service', b'REBOOT\n')
            request_id = self.broker.committed['id']
            self.wait_until_just_before_the_bound()
            fds = len(os.listdir('/proc/self/fd'))
            self.pump(lambda: False, rounds=20)
            self.assertEqual(len(os.listdir('/proc/self/fd')), fds, 'a descriptor leaked per retry')
            self.assertIn('update lock (No locks available)', self.persisted(request_id)['detail'])
            self.assert_went_ahead(request_id, 'update lock', 'org.freedesktop.login1.Manager.RebootWithFlags')

    def test_a_dpkg_lock_that_cannot_be_opened_waits_the_package_bound(self):
        unopenable = self.scratch_dir()  # a directory: opening it for writing fails with EISDIR
        with patch.object(broker, 'DPKG_LOCK', unopenable):
            self.admit('ceralive-button.service')
            request_id = self.broker.committed['id']
            self.pump(lambda: False, rounds=5)
            self.assertIn('package-install (dpkg lock: Is a directory)', self.persisted(request_id)['detail'])
            self.clock[0] += self.BOUND + 60
            self.pump(lambda: False, rounds=5)
            self.assertEqual(self.system.submissions(), [])
            self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 60
            self.assertTrue(self.pump(lambda: self.system.submissions()), 'the step raised instead of waiting')
            self.assertEqual(self.persisted(request_id)['state'], 'submitted')

    def test_a_dpkg_lock_that_cannot_be_taken_waits_the_package_bound(self):
        real = fcntl.lockf
        refused = []
        def lockf(fd, op, *args):
            if isinstance(fd, int) and os.path.exists(self.paths['lock-frontend']):
                held, frontend = os.fstat(fd), os.stat(self.paths['lock-frontend'])
                if (held.st_dev, held.st_ino) == (frontend.st_dev, frontend.st_ino):
                    refused.append(fd)
                    raise OSError(errno.ENOLCK, 'No locks available')
            return real(fd, op, *args)
        with patch.object(broker.fcntl, 'lockf', lockf):
            self.admit('ceralive-button.service')
            request_id = self.broker.committed['id']
            self.pump(lambda: False, rounds=5)
            self.assertTrue(refused, 'the dpkg lock was never tried')
            self.assertIn('package-install (dpkg lock: No locks available)', self.persisted(request_id)['detail'])
            self.clock[0] += self.BOUND + 60
            self.pump(lambda: False, rounds=5)
            self.assertEqual(self.system.submissions(), [])
            self.clock[0] += broker.PACKAGE_BOUND_S - self.BOUND - 60
            self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_update_lock_that_cannot_be_opened_goes_ahead_at_the_bound(self):
        missing = os.path.join(self.scratch_dir(), 'gone', 'ceralive-update.lock')
        with patch.object(broker, 'UPDATE_LOCK', missing):
            self.admit('ceralive.service', b'REBOOT\n')
            request_id = self.broker.committed['id']
            self.wait_until_just_before_the_bound()
            self.assertIn('update lock (No such file or directory)', self.persisted(request_id)['detail'])
            self.assertNotIn('dpkg', self.broker.locks, 'dpkg taken without the update lock')
            self.assert_went_ahead(request_id, 'update lock', 'org.freedesktop.login1.Manager.RebootWithFlags')

    def test_a_submission_that_cannot_be_recorded_at_the_bound_fails(self):
        self.system.installing = True
        conn, got = self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        real_put = broker.put_fence
        def put_fence(owner, content):
            raise OSError(errno.ENOSPC, 'No space left on device')
        def replace(*args):
            raise OSError(errno.ENOSPC, 'No space left on device')  # /run is full
        with patch.object(broker, 'put_fence', put_fence), patch.object(broker.os, 'replace', replace):
            self.broker.committed['stage'] = 'fence'  # the fence write fails too
            self.clock[0] += 1
            lines = list(got)
            self.assertTrue(self.pump(lambda: lines.extend(self.lines(conn)) or
                                      any(l.startswith('FAILED') for l in lines)), lines)
            self.assertEqual(self.system.submissions(), [], 'submitted without a record')
            self.assertEqual(self.broker.committed['stage'], 'failing')
            self.assertEqual(self.broker.locks, {})
            self.assertTrue(any('could not be recorded after waiting 900 s' in l for l in lines), lines)
        self.assertTrue(self.pump(lambda: self.broker.committed is None), 'the failure was never recorded')
        record = self.persisted(request_id)
        self.assertEqual(record['state'], 'failed')
        self.assertEqual(self.system.submissions(), [])

    def full_run(self):
        """/run is full: no file with data can be written, an empty one can."""
        def replace(*args):
            raise OSError(errno.ENOSPC, 'No space left on device')
        return patch.object(broker.os, 'replace', replace)

    def test_writes_ending_just_before_the_bound_still_end_at_the_bound_when_unrecordable(self):
        self.system.installing = True
        conn, got = self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        with self.full_run():
            self.system.installing = False  # the writer ends at 899 s
            self.pump(lambda: False, rounds=5)
            self.assertEqual(self.broker.committed['stage'], 'drain', 'given up before the bound')
            self.clock[0] += 1
            lines = list(got)
            self.assertTrue(self.pump(lambda: lines.extend(self.lines(conn)) or
                                      any(l.startswith('FAILED') for l in lines)), 'waited past the bound')
            self.assertEqual(self.broker.locks, {})
        self.assertEqual(self.system.submissions(), [])
        self.assertTrue(self.pump(lambda: self.broker.committed is None))
        self.assertEqual(self.persisted(request_id)['state'], 'failed')

    def test_a_failure_told_before_a_restart_is_never_submitted(self):
        self.system.installing = True
        conn, got = self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        with self.full_run():
            self.clock[0] += 1
            lines = list(got)
            self.assertTrue(self.pump(lambda: lines.extend(self.lines(conn)) or
                                      any(l.startswith('FAILED') for l in lines)))
            self.assertEqual(self.persisted(request_id)['state'], 'waiting', 'the record still says waiting')
            self.assertTrue(os.path.exists(broker.failure_mark(request_id)))
        self.system.installing = False
        self.broker.release()
        self.broker = self.new_broker()  # restarted after the space came back
        self.assertTrue(self.pump(lambda: self.broker.committed is None))
        self.assertEqual(self.persisted(request_id)['state'], 'failed')
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [], 'a failure already told was submitted after a restart')
        self.assertFalse(os.path.exists(broker.failure_mark(request_id)))

    def fail_unmarked_at_the_bound(self):
        """Fails at the bound with neither the record nor the mark writable;
        returns the request id and the client's lines."""
        self.system.installing = True
        conn, got = self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        gone = os.path.join(self.scratch_dir(), 'gone')
        with self.full_run(), patch.object(broker, 'failure_mark', lambda request_id: os.path.join(gone, request_id)):
            self.clock[0] += 1
            lines = list(got)
            self.assertTrue(self.pump(lambda: lines.extend(self.lines(conn)) or
                                      any(l.split(' ', 1)[0] in ('FAILED', 'UNCERTAIN') for l in lines)))
        return request_id, lines

    def test_an_unmarkable_failure_is_uncertain_and_a_restart_resumes_it(self):
        request_id, lines = self.fail_unmarked_at_the_bound()
        told = [l for l in lines if l.split(' ', 1)[0] in ('FAILED', 'UNCERTAIN')]
        self.assertTrue(told[0].startswith('UNCERTAIN '), told)
        self.assertIn('a broker restart would resume the request', told[0])
        self.assertFalse(any(l.startswith('FAILED') for l in lines), 'told FAILED with nothing durable')
        self.broker.release()
        self.broker = self.new_broker()  # restarted while nothing records the failure
        self.assertEqual(self.persisted(request_id)['state'], 'waiting', 'resumed, as the client was told it might be')

    def test_a_mark_that_could_not_be_made_is_made_on_a_retry(self):
        self.system.installing = True
        self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        real = broker.failure_mark
        blocked = [True]
        def mark(request_id):
            return os.path.join(self.scratch_dir(), 'gone', request_id) if blocked[0] else real(request_id)
        with self.full_run(), patch.object(broker, 'failure_mark', mark):
            self.clock[0] += 1
            self.assertTrue(self.pump(lambda: self.broker.committed.get('marked') is False))
            blocked[0] = False  # an inode came free; the record still can't be written
            self.assertTrue(self.pump(lambda: os.path.exists(real(request_id))), 'the mark was never retried')
        self.system.installing = False
        self.broker.release()
        self.broker = self.new_broker()
        self.assertTrue(self.pump(lambda: self.broker.committed is None))
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])
        self.assertEqual(self.persisted(request_id)['state'], 'failed')

    def test_a_mark_that_cannot_be_looked_up_is_not_resumed(self):
        self.system.installing = True
        self.admit('ceralive-button.service')
        request_id = self.broker.committed['id']
        self.pump(lambda: False, rounds=5)
        self.system.installing = False
        self.broker.release()
        blocker = os.path.join(self.scratch_dir(), 'not-a-dir')
        Path(blocker).write_text('')  # looking a mark up below a file fails with ENOTDIR
        with patch.object(broker, 'failure_mark', lambda request_id: os.path.join(blocker, request_id)):
            self.broker = self.new_broker()
            self.assertTrue(self.pump(lambda: self.broker.committed is None))
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [], 'resumed without knowing whether its failure was told')
        self.assertEqual(self.persisted(request_id)['state'], 'failed')

    def test_a_refusal_is_recorded_when_the_fence_cannot_be_removed(self):
        fences = os.path.join(self.scratch_dir(), 'fence.d')
        Path(fences).write_text('')  # a regular file: writing and removing a fence fail with ENOTDIR
        self.system.logind = 'refuse'
        with patch.object(broker, 'FENCE_DIR', fences):
            self.admit('ceralive-button.service')
            request_id = self.broker.committed['id']
            self.wait_until_just_before_the_bound()
            self.clock[0] += 1
            self.assertTrue(self.pump(lambda: self.broker.committed is None), 'left in submitting')
        self.assertEqual(self.persisted(request_id)['state'], 'failed')

    def test_a_restored_record_without_its_admission_time_keeps_the_first_restart(self):
        record = {'state': 'stuck', 'id': 'abcabcabcabc', 'action': 'poweroff', 'origin': 'button',
                  'boot_id': broker.boot_id(), 'detail': 'os-install (rauc.service)'}
        Path(self.state).write_text(json.dumps(dict(record, requests={'abcabcabcabc': record})))
        self.system.installing = True
        self.broker.release()
        self.broker = self.new_broker()  # an older broker's record: no `admitted`; counted from here
        self.clock[0] += self.BOUND - 100
        self.pump(lambda: False, rounds=3)
        self.broker.release()
        self.broker = self.new_broker()  # a second restart keeps the first one's count
        self.clock[0] += 99
        self.pump(lambda: False, rounds=3)
        self.assertEqual(self.system.submissions(), [])
        self.clock[0] += 1
        self.assertTrue(self.pump(lambda: self.system.submissions()), 'the second restart restarted the bound')
        self.assertEqual(self.persisted('abcabcabcabc')['state'], 'submitted')

    def test_the_broker_counts_in_boot_time(self):
        # A live request and a restarted broker measure on the same clock, so
        # a suspend doesn't stretch the bound until the next restart.
        self.assertIs(inspect.signature(broker.Broker).parameters['clock'].default, self.boot.temp_original)

    def test_a_normal_admission_is_unchanged(self):
        self.admit('ceralive-button.service')  # nothing runs: submitted at once
        first = self.broker.committed['id'] if self.broker.committed else None
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        self.assertEqual(self.system.submissions()[0][-2], 'org.freedesktop.login1.Manager.PowerOffWithFlags')
        record = self.persisted(first)
        self.assertEqual(record['state'], 'submitted')
        self.assertNotIn('went_ahead', record)
        self.assertNotIn('went ahead', json.dumps(record))
        self.assertEqual(self.walls(), [])

    def test_a_write_that_ends_before_the_bound_is_waited_for_as_before(self):
        self.system.installing = True
        self.admit('ceralive.service', b'REBOOT\n')
        request_id = self.broker.committed['id']
        self.wait_until_just_before_the_bound()
        self.assertEqual(self.persisted(request_id)['state'], 'waiting')
        self.system.installing = False
        self.assertTrue(self.pump(lambda: self.system.submissions()))
        record = self.persisted(request_id)
        self.assertEqual(record['state'], 'submitted')
        self.assertNotIn('went_ahead', record)
        self.assertEqual(self.walls(), [])

    def test_the_bound_never_resubmits_an_uncertain_request(self):
        self.system.logind = 'hang'
        self.admit('ceralive-button.service')
        self.pump(lambda: self.broker.committed['stage'] == 'uncertain')
        self.clock[0] += 3 * self.BOUND
        self.pump(lambda: False, rounds=10)
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertEqual(self.broker.committed['stage'], 'uncertain')


class ReviewFindings(Harness):
    """One regression per finding of the implementation review."""

    def admit_button(self):
        with patch.object(broker, 'system_unit', lambda pidfd: 'ceralive-button.service'), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect()
            self.pump(lambda: self.broker.committed is not None)
        return conn

    def other_process_can_lock_dpkg(self):
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            fd = os.open(self.paths['lock-frontend'], os.O_RDWR)
            try:
                fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                os.write(w, b'1')
            except OSError:
                os.write(w, b'0')
            os._exit(0)
        got = os.read(r, 1)
        os.waitpid(pid, 0)
        return got == b'1'

    def test_the_dpkg_fence_survives_the_writer_check(self):
        self.system.installing = True  # keep waiting, re-checking writers each step
        self.admit_button()
        self.pump(lambda: 'dpkg' in self.broker.locks)
        self.pump(lambda: False, rounds=5)  # several writer checks while fenced
        self.assertFalse(self.other_process_can_lock_dpkg(), 'the fence opened while waiting')

    def test_dpkg_is_not_taken_while_an_update_holds_the_update_lock(self):
        holder = os.open(self.paths['update.lock'], os.O_RDWR)
        fcntl.flock(holder, fcntl.LOCK_EX)
        try:
            self.admit_button()
            self.pump(lambda: False, rounds=5)
            self.assertNotIn('dpkg', self.broker.locks)
            self.assertTrue(self.other_process_can_lock_dpkg(), "an update's apt phase would be blocked")
        finally:
            os.close(holder)

    def test_a_rauc_mount_counts_as_installing_even_when_rauc_says_idle(self):
        # The packaged unit: --mount=/run/rauc/mnt and MountFlags=slave, so the
        # bundle mount exists only in RAUC's own namespace, never in PID 1's.
        self.system.rauc_pid = 4242
        Path(self.proc, '4242', 'mountinfo').write_text('36 25 0:31 / /run/rauc/mnt/bundle ro,relatime - squashfs /dev/loop3 ro\n')
        self.admit_button()
        self.pump(lambda: False, rounds=10)
        self.assertEqual(self.system.submissions(), [])
        self.assertIn('rauc mounts', self.state_json())
        Path(self.proc, '4242', 'mountinfo').write_text('')
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_the_mount_prefix_follows_rauc(self):
        self.system.rauc_pid = 4242
        Path(self.proc, '4242', 'mountinfo').write_text('36 25 0:31 / /mnt/rauc/bundle ro - squashfs /dev/loop3 ro\n')
        self.assertEqual(broker.rauc_mounts(self.system), [], 'RAUC was started with --mount=/run/rauc/mnt')
        Path(self.proc, '4242', 'cmdline').write_bytes(b'/usr/bin/rauc\0service\0')
        self.assertEqual(broker.rauc_mounts(self.system), ['/mnt/rauc/bundle'], 'default prefix')
        Path(self.dir, 'system.conf').write_text('[system]\nmount-prefix=/srv/rauc\n')
        Path(self.proc, '4242', 'mountinfo').write_text('36 25 0:31 / /srv/rauc/bundle ro - squashfs /dev/loop3 ro\n')
        self.assertEqual(broker.rauc_mounts(self.system), ['/srv/rauc/bundle'], 'system.conf prefix')

    def test_the_prefix_itself_is_not_an_install(self):
        # With RuntimeDirectory=rauc/mnt and its own namespace, systemd bind-mounts
        # the prefix itself into RAUC's namespace for the whole life of the
        # service. Only mounts below it belong to an install.
        self.system.rauc_pid = 4242
        Path(self.proc, '4242', 'mountinfo').write_text(
            '7162 7149 0:146 / /run rw - tmpfs tmpfs rw\n'
            '7169 7162 0:146 /rauc/mnt /run/rauc/mnt rw - tmpfs tmpfs rw\n'
            '7170 7162 0:146 /systemd/propagate/rauc.service /run/systemd/incoming ro - tmpfs tmpfs rw\n')
        self.assertEqual(broker.rauc_mounts(self.system), [])
        self.admit_button()
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_unreadable_rauc_namespace_counts_as_busy(self):
        self.system.rauc_pid = 4243  # no /proc entry
        self.assertTrue(broker.rauc_mounts(self.system))
        self.system.rauc_pid = None
        self.assertEqual(broker.rauc_mounts(self.system), [])

    def test_a_broker_failure_never_removes_the_shutdown_fence(self):
        os.makedirs(self.fence_dir, exist_ok=True)
        Path(self.fence_dir, 'shutdown').write_text('shutdown\n')
        self.system.logind = 'refuse'
        self.admit_button()
        self.pump(lambda: self.broker.committed is None)
        self.assertFalse(os.path.exists(self.fence))
        self.assertTrue(os.path.exists(os.path.join(self.fence_dir, 'shutdown')))
        self.broker.release()
        self.broker = self.new_broker()  # idle recovery
        self.assertTrue(os.path.exists(os.path.join(self.fence_dir, 'shutdown')))

    def test_the_admission_lock_is_free_while_writers_are_probed(self):
        import threading
        seen = []
        original = self.system.__call__
        def try_lock():
            got = self.broker.lock.acquire(timeout=0.5)
            seen.append(got)
            if got:
                self.broker.lock.release()
        def slow(argv, timeout):
            if argv[:2] == ['systemctl', 'list-units']:
                # The I/O thread, as an incoming admission would.
                other = threading.Thread(target=try_lock)
                other.start()
                other.join(2)
            return original(argv, timeout)
        self.system.installing = True
        self.admit_button()
        self.broker.runner = slow
        self.broker.committer.runner = slow
        thread = threading.Thread(target=self.broker.committer.step)
        thread.start()
        thread.join(5)
        self.assertTrue(seen and all(seen), 'the committer held the admission lock while probing')

    def test_nothing_is_submitted_without_a_recorded_submitting_state(self):
        self.system.installing = True
        self.admit_button()
        self.pump(lambda: '"waiting"' in self.state_json())
        self.system.installing = False
        real = broker.write_json
        def failing(path, record):
            if record.get('state') == 'submitting':
                raise OSError(28, 'No space left on device')
            return real(path, record)
        with patch.object(broker, 'write_json', failing):
            self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_unrecorded_admission_is_refused(self):
        real = broker.write_json
        def failing(path, record):
            if record.get('state') == 'admitted':
                raise OSError(28, 'No space left on device')
            return real(path, record)
        with patch.object(broker, 'write_json', failing), \
             patch.object(broker, 'system_unit', lambda pidfd: 'ceralive-button.service'), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect()
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or bool(got))
        self.assertEqual(got[0], 'REFUSED could not record the request')
        self.assertIsNone(self.broker.committed)

    def test_each_request_keeps_its_own_result(self):
        self.system.logind = 'refuse'
        self.admit_button()
        self.pump(lambda: self.broker.committed is None)
        failed = json.loads(self.state_json())
        self.system.logind = 'ok'
        self.system.installing = True
        self.admit_button()  # a newer request replaces state.json
        self.pump(lambda: '"waiting"' in self.state_json())
        self.assertEqual(self.persisted(failed['id'])['state'], 'failed')
        self.assertNotEqual(json.loads(self.state_json())['id'], failed['id'])

    def test_the_install_fence_exists_from_admission_and_goes_with_a_failure(self):
        self.system.installing = True
        self.admit_button()
        self.pump(lambda: os.path.exists(self.fence))
        self.assertTrue(os.path.exists(self.fence))
        self.assertEqual(Path(self.fence).read_text().strip(), self.broker.committed['id'])
        self.system.installing = False
        self.system.logind = 'refuse'
        self.pump(lambda: self.broker.committed is None)
        self.assertFalse(os.path.exists(self.fence))

    def test_typed_logind_outcomes(self):
        for mode, outcome in (('refuse', 'failed'), ('unknown', 'failed'), ('noreply', 'uncertain'),
                              ('noname', 'uncertain'), ('hang', 'uncertain'), ('ok', 'submitted')):
            self.system.logind = mode
            self.assertEqual(broker.submit_to_logind('poweroff', self.system)[0], outcome, mode)

    def test_no_reply_keeps_the_fence_and_is_not_retried(self):
        self.system.logind = 'noreply'
        self.admit_button()
        self.pump(lambda: False, rounds=20)
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertEqual(self.broker.committed['stage'], 'uncertain')
        self.assertIn('update', self.broker.locks)
        self.assertTrue(os.path.exists(self.fence))

    def test_a_restarted_broker_resumes_a_waiting_request(self):
        self.system.installing = True
        self.admit_button()
        request_id = self.broker.committed['id']
        self.pump(lambda: '"waiting"' in self.state_json())
        self.broker.release()
        self.broker = self.new_broker()
        self.assertEqual(self.broker.committed['id'], request_id)
        self.system.installing = False
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_a_restarted_broker_never_resubmits(self):
        self.admit_button()
        self.pump(lambda: self.system.submissions())
        self.broker.release()
        self.broker = self.new_broker()
        self.pump(lambda: False, rounds=10)
        self.assertEqual(len(self.system.submissions()), 1)
        self.assertIn('"uncertain"', self.state_json())
        self.assertIn('not resubmitted', self.state_json())

    def test_a_terminal_that_cannot_be_flushed_is_refused_cleanly(self):
        with patch.object(broker, 'is_operator', lambda uid, gid: True), \
             patch.object(broker.termios, 'tcflush', side_effect=broker.termios.error(5, 'Input/output error')):
            pid, master, out = self.operator_on_pty()
            self.assertTrue(self.pump(lambda: 'REFUSED terminal not usable' in self.read_pipe(out)))
        self.assertEqual(self.broker.prompts, {})

    def test_an_answer_after_the_deadline_is_refused(self):
        with patch.object(broker, 'is_operator', lambda uid, gid: True):
            pid, master, out = self.operator_on_pty()
            self.assertTrue(self.pump(lambda: 'Type poweroff' in self.read_master(master)))
            os.write(master, b'poweroff\n')
            time.sleep(0.1)
            self.clock[0] += broker.PROMPT_S + 1
            request = next(iter(self.broker.prompts.values()))
            self.broker.on_tty(request)  # input readiness before the timeout sweep
        self.assertIsNone(self.broker.committed)
        self.assertEqual(self.system.submissions(), [])


class Drain(unittest.TestCase):
    def setUp(self):
        proc = tempfile.mkdtemp(prefix='drain-proc-')
        self.addCleanup(shutil.rmtree, proc)
        os.makedirs(os.path.join(proc, '4242'))
        Path(proc, '4242', 'cmdline').write_bytes(b'/usr/bin/rauc\0service\0')
        Path(proc, '4242', 'mountinfo').write_text('')
        Path(proc, '4242', 'stat').write_text('4242 (rauc) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 20 0 3 0 777 1 1\n')
        self.proc = patch.object(broker, 'PROC_ROOT', proc)
        self.proc.start()
        self.addCleanup(self.proc.stop)

    def scratch_dir(self):
        """A new empty directory, removed after the test."""
        path = tempfile.mkdtemp(prefix='drain-')
        self.addCleanup(shutil.rmtree, path)
        return path

    def scratch_path(self):
        """A path that does not exist yet, in a directory removed after the test."""
        return os.path.join(self.scratch_dir(), 'activate.lock')

    @staticmethod
    def fake():
        system = FakeSystem()
        system.rauc_pid, system.rauc_unit = 4242, 'active'
        return system

    def test_manual_stop_returns_at_once(self):
        system = self.fake()
        system.installing = True
        self.assertEqual(broker.drain(sleep=lambda s: self.fail('waited'), runner=system), 0)

    def test_shutdown_waits_for_rauc_and_units_then_continues(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.installing = True
        system.units = ['ceralive-kernel-stage-7.service']
        ticks = []
        def sleep(_):
            ticks.append(1)
            if len(ticks) == 3:
                system.installing = False
            if len(ticks) == 5:
                system.units = []
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'):
            self.assertEqual(broker.drain(sleep=sleep, now=lambda: len(ticks), runner=system), 0)
        self.assertEqual(len(ticks), 5)

    def test_a_package_install_has_no_drain_deadline_and_warns_once(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.units = ['ceralive-software-update.service']
        clock = [0]
        def sleep(_):
            clock[0] += 300
            if clock[0] > 3000:
                system.units = []
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
             patch.object(broker, 'FENCE_DIR', self.scratch_dir()), \
             patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
            broker.drain(sleep=sleep, now=lambda: clock[0], runner=system)
        walls = [argv for argv in system.calls if argv[0] == 'wall']
        self.assertEqual(len(walls), 1)
        self.assertIn('still waiting', walls[0][1])

    def test_the_escalation_message_names_the_queued_action(self):
        cases = {
            'reboot.target': ('Restart is still waiting', 'the box restarts by force'),
            'poweroff.target': ('Power-off is still waiting', 'the box powers off by force'),
            'halt.target': ('Halt is still waiting', 'the box halts by force'),
            None: ('Shutdown is still waiting', 'the box powers off or restarts by force'),
        }
        for target, (start, forced) in cases.items():
            system = self.fake()
            system.system_state = 'stopping'
            system.units = ['ceralive-software-update.service']
            system.jobs = ['shutdown.target'] + ([target] if target else [])
            clock = [0]
            def sleep(_):
                clock[0] += 300
                if clock[0] > 1200:
                    system.units = []
            with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
                 patch.object(broker, 'FENCE_DIR', self.scratch_dir()), \
                 patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
                broker.drain(sleep=sleep, now=lambda: clock[0], runner=system)
            walls = [argv[1] for argv in system.calls if argv[0] == 'wall']
            self.assertEqual(len(walls), 1, (target, walls))
            self.assertTrue(walls[0].startswith(start), (target, walls[0]))
            self.assertIn(forced, walls[0], target)

    def test_a_retained_finished_unit_is_not_work(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.receipts = ['ceralive-os-stage-guard.service', 'ceralive-software-update.service']
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
             patch.object(broker, 'FENCE_DIR', self.scratch_dir()), \
             patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
            self.assertEqual(broker.drain(sleep=lambda s: self.fail('waited on a receipt'), runner=system), 0)

    def test_an_unreadable_system_state_waits_like_a_shutdown(self):
        system = self.fake()
        system.system_state = ''
        system.installing = True
        ticks = []
        def sleep(_):
            ticks.append(1)
            system.installing = len(ticks) < 3
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
             patch.object(broker, 'FENCE_DIR', self.scratch_dir()), \
             patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
            broker.drain(sleep=sleep, now=lambda: len(ticks), runner=system)
        self.assertEqual(len(ticks), 3)

    def test_the_drain_fences_new_installs_first(self):
        system = self.fake()
        system.system_state = 'stopping'
        fences = self.scratch_dir()
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
             patch.object(broker, 'FENCE_DIR', fences), \
             patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
            broker.drain(sleep=lambda s: None, runner=system)
        self.assertTrue(os.path.exists(os.path.join(fences, 'shutdown')))

    def test_the_drain_holds_the_shutdown_until_its_fence_is_written(self):
        system = self.fake()
        system.system_state = 'stopping'
        fences = os.path.join(self.scratch_dir(), 'fence.d')
        Path(fences).write_text('not a directory')  # the fence can't be created
        ticks = []
        def sleep(_):
            ticks.append(1)
            if len(ticks) == 3:
                os.unlink(fences)  # now it can
        with patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'), \
             patch.object(broker, 'FENCE_DIR', fences), \
             patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path()):
            broker.drain(sleep=sleep, now=lambda: len(ticks), runner=system)
        self.assertEqual(len(ticks), 3)
        self.assertTrue(os.path.exists(os.path.join(fences, 'shutdown')))

    def stage_lease(self, system):
        stage = os.path.join(self.scratch_dir(), 'os-stage')
        system.hold_stage_lease(stage, StageLease.TOKEN)
        for p in (patch.object(broker, 'OS_STAGE_DIR', stage),
                  patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'),
                  patch.object(broker, 'FENCE_DIR', self.scratch_dir()),
                  patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path())):
            p.start()
            self.addCleanup(p.stop)
        return stage

    def test_shutdown_lets_go_of_a_lease_without_ceraui_once_rauc_settles(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.installing = True
        stage = self.stage_lease(system)
        clock = [0.0]
        def sleep(s):
            clock[0] += s
            if clock[0] >= 10:
                system.installing = False
            if clock[0] > 600:
                raise AssertionError('the drain still waits on the lease')
        self.assertEqual(broker.drain(sleep=sleep, now=lambda: clock[0], runner=system), 0)
        self.assertEqual(Path(stage, 'release').read_text(), StageLease.TOKEN + '\n')
        self.assertGreaterEqual(clock[0], 10 + broker.LEASE_SETTLE_S, 'released while RAUC still installed')
        self.assertLess(clock[0], 10 + broker.LEASE_SETTLE_S + 5)
        self.assertEqual(system.kills(), [])

    def test_shutdown_gives_a_live_ceraui_a_bounded_grace(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.ceraui = 'active'
        stage = self.stage_lease(system)
        clock = [0.0]
        def sleep(s):
            clock[0] += s
            if clock[0] > 600:
                raise AssertionError('the drain still waits on the lease')
        self.assertEqual(broker.drain(sleep=sleep, now=lambda: clock[0], runner=system), 0)
        self.assertEqual(Path(stage, 'release').read_text(), StageLease.TOKEN + '\n')
        self.assertGreaterEqual(clock[0], broker.LEASE_GRACE_S)
        self.assertLess(clock[0], broker.LEASE_GRACE_S + broker.LEASE_SETTLE_S + 5)

    def test_shutdown_kills_a_guard_that_ignores_its_token(self):
        system = self.fake()
        system.system_state = 'stopping'
        system.guard_exits = False
        self.stage_lease(system)
        clock = [0.0]
        def sleep(s):
            clock[0] += s
            if clock[0] > 600:
                raise AssertionError('the drain still waits on the lease')
        self.assertEqual(broker.drain(sleep=sleep, now=lambda: clock[0], runner=system), 0)
        self.assertEqual(len(system.kills()), 1)

    def test_unreadable_rauc_counts_as_busy_and_absent_service_as_idle(self):
        def absent(argv, t):
            if argv[:2] == ['systemctl', 'show']:
                return subprocess.CompletedProcess(argv, 0, 'inactive\n', '')
            return subprocess.CompletedProcess(argv, 1, '', 'Call failed: The name de.pengutronix.rauc was not provided by any .service files\n')
        broken = lambda argv, t: subprocess.CompletedProcess(argv, 1, '', 'Failed to connect to bus\n')
        self.assertFalse(broker.rauc_installing(absent))
        self.assertTrue(broker.rauc_installing(broken))

    def test_only_rauc_missing_from_the_bus_reads_as_idle(self):
        def answer(rc, stdout='', stderr=''):
            return lambda argv, t: subprocess.CompletedProcess(argv, rc, stdout, stderr)
        idle = ('Call failed: The name de.pengutronix.rauc was not provided by any .service files\n',
                'Call failed: The name de.pengutronix.rauc does not have an owner (NameHasNoOwner)\n',
                'Error org.freedesktop.DBus.Error.ServiceUnknown: The name is not activatable\n')
        busy = ('Call failed: No such property \'Operation\'\n',
                'Call failed: No such interface \'de.pengutronix.rauc.Installer\' on object at path /\n',
                'Call failed: Unknown interface de.pengutronix.rauc.Installer or property Operation.\n',
                'Call failed: Connection timed out\n', '')
        for stderr in idle:
            self.assertFalse(broker.rauc_operation_busy(answer(1, stderr=stderr)), stderr)
        for stderr in busy:
            self.assertTrue(broker.rauc_operation_busy(answer(1, stderr=stderr)), stderr)
        self.assertFalse(broker.rauc_operation_busy(answer(0, 'v s "idle"\n')))
        for stdout in ('v s "installing"\n', 's "idle"\n', 'v i 3\n', ''):
            self.assertTrue(broker.rauc_operation_busy(answer(0, stdout)), stdout)

    def test_only_a_well_formed_progress_counts_as_a_sample(self):
        def answer(rc, stdout):
            return lambda argv, t: subprocess.CompletedProcess(argv, rc, stdout, '')
        for stdout in ('v (isi) 40 "Copying image to rootfs.1" 1\n', 'v (isi) 0 "" 0\n',
                       'v (isi) 100 "Installing \\"bundle\\" done" 2\n'):
            self.assertEqual(broker.rauc_progress(answer(0, stdout)), stdout[2:].strip(), stdout)
        for stdout in ('v (isi) garbage\n', 'v (isi) 40 "Copying" \n', 'v (isi) x "y" 1\n',
                       'v (isi) 40 "unterminated 1\n', 'v s "idle"\n', '(isi) 40 "Copying" 1\n', ''):
            self.assertIsNone(broker.rauc_progress(answer(0, stdout)), stdout)
        self.assertIsNone(broker.rauc_progress(answer(1, 'v (isi) 40 "Copying image to rootfs.1" 1\n')))


class DrainBound(Drain):
    """The drain's progress bound: cuttable writers (RAUC, slot sync, boot.scr
    sync, the OS-stage lease, an unwritable fence) are let go after STALL_S
    without progress; dpkg and the other writers on the booted slot never are.
    A fake clock and fake io.stat files; nothing sleeps."""

    def setUp(self):
        super().setUp()
        self.cgroups = self.scratch_dir()
        self.fences = self.scratch_dir()
        for p in (patch.object(broker, 'CGROUP_ROOT', self.cgroups),
                  patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'),
                  patch.object(broker, 'FENCE_DIR', self.fences),
                  patch.object(broker, 'ACTIVATION_LOCK', self.scratch_path())):
            p.start()
            self.addCleanup(p.stop)
        self.clock = [0.0]
        self.system = self.fake()
        self.system.system_state = 'stopping'

    def io(self, unit, written, read=0):
        """The unit's io.stat: two devices, so the sum is what counts."""
        path = Path(self.cgroups, 'system.slice', unit)
        path.mkdir(parents=True, exist_ok=True)
        (path / 'io.stat').write_text(
            f'179:0 rbytes={read} wbytes={written // 2} rios=1 wios=1 dbytes=0 dios=0\n'
            f'43:0 rbytes=0 wbytes={written - written // 2} rios=0 wios=1 dbytes=0 dios=0\n')

    def run_drain(self, tick, limit=4 * 3600):
        """Run the drain on the fake clock; tick(t) changes the system each
        second. Returns the time the drain returned at."""
        def sleep(s):
            self.clock[0] += s
            if self.clock[0] > limit:
                raise AssertionError(f'the drain still waits at {self.clock[0]} s')
            tick(self.clock[0])
        self.assertEqual(broker.drain(sleep=sleep, now=lambda: self.clock[0], runner=self.system), 0)
        return self.clock[0]

    def walls(self):
        return [argv[1] for argv in self.system.calls if argv[0] == 'wall']

    def test_a_stalled_os_install_is_let_go_after_the_stall_window(self):
        self.system.installing = True
        self.system.progress = 40
        self.io('rauc.service', 10 << 20)
        done = self.run_drain(lambda t: None)
        self.assertEqual(done, broker.STALL_S)
        self.assertIn('Shutdown stops waiting for os-install (rauc.service)', self.walls()[-1])
        self.assertTrue(os.path.exists(os.path.join(self.fences, 'shutdown')), 'the fence stays')

    def test_the_let_go_message_says_the_other_slot_may_be_bad(self):
        # An install can stall in its bundle check, before the slot is touched, and a
        # sync after it marked the finished mirror good.
        self.system.installing = True
        self.run_drain(lambda t: None)
        self.assertIn('may leave the other slot marked bad', self.walls()[-1])
        self.assertIn('One stopped during its bundle check leaves that slot as it was', self.walls()[-1])
        self.assertIn('marked bad', broker.let_go_message(['ceralive-slot-sync.service'], 600))
        for item in ('ceralive-boot-script-sync.service', 'ceralive-os-stage-guard.service',
                     'install fence (No space left on device)'):
            text = broker.let_go_message([item], 600)
            self.assertIn(f'Shutdown stops waiting for {item}: no progress for 600 s.', text)
            self.assertNotIn('other slot', text)

    def test_an_os_install_that_writes_keeps_the_shutdown_waiting(self):
        self.system.installing = True
        self.io('rauc.service', 0)
        def tick(t):
            if t <= 3000 and int(t) % 300 == 0:  # a slow uplink: a write every 5 min
                self.io('rauc.service', int(t) << 20)
        done = self.run_drain(tick)
        self.assertEqual(done, 3000 + broker.STALL_S)
        self.assertIn('still waiting', self.walls()[0], 'warned at ESCALATE_S while it progressed')

    def test_reads_count_as_progress_too(self):
        self.system.units = ['ceralive-slot-sync.service']
        self.io('ceralive-slot-sync.service', 5 << 20)
        def tick(t):
            if t <= 1200 and int(t) % 500 == 0:  # e2fsck and dpkg --verify read
                self.io('ceralive-slot-sync.service', 5 << 20, read=int(t) << 20)
        self.assertEqual(self.run_drain(tick), 1000 + broker.STALL_S)

    def test_rauc_progress_counts_when_its_io_is_unreadable(self):
        self.system.installing = True
        self.system.progress = 0
        def tick(t):
            if t <= 2000 and int(t) % 400 == 0:
                self.system.progress += 1
        self.assertEqual(self.run_drain(tick), 2000 + broker.STALL_S)

    def test_an_unchanged_reading_or_a_new_reading_is_not_progress(self):
        self.system.units = ['ceralive-boot-script-sync.service']
        def tick(t):
            if t == 100:  # io.stat appears late: a first reading, not a change
                self.io('ceralive-boot-script-sync.service', 1 << 20)
        self.assertEqual(self.run_drain(tick), broker.STALL_S)

    def test_a_new_cuttable_writer_gets_its_own_window(self):
        self.system.installing = True
        self.io('rauc.service', 1)
        self.io('ceralive-slot-sync.service', 1)
        def tick(t):
            if t == 500:
                self.system.units = ['ceralive-slot-sync.service']
        self.assertEqual(self.run_drain(tick), 500 + broker.STALL_S)

    def test_a_package_install_is_never_cut_by_the_stall_timer(self):
        holder = [4321]
        def tick(t):
            if t >= 3 * 3600:
                holder[0] = None  # dpkg finished after three hours of no progress
        with patch.object(broker, 'dpkg_lock_holder', lambda path=None: holder[0]):
            done = self.run_drain(tick)
        self.assertEqual(done, 3 * 3600)
        self.assertFalse([w for w in self.walls() if 'stops waiting' in w])

    def test_support_packages_and_other_booted_slot_writers_are_never_cut(self):
        for unit in ('ceralive-support-deb-install.service', 'ceralive-software-update.service',
                     'ceralive-kernel-stage-7.service', 'ceralive-rauc-arm@B.service'):
            with self.subTest(unit=unit):
                self.clock[0] = 0.0
                self.system.units = [unit]
                def tick(t):
                    if t >= 2 * broker.STALL_S + 1:
                        self.system.units = []
                self.assertEqual(self.run_drain(tick), 2 * broker.STALL_S + 1)
        self.assertFalse(broker.stall_cuttable('slot activation'))
        self.assertFalse(broker.stall_cuttable('(unit state unreadable)'))
        self.assertFalse(broker.stall_cuttable('package-install (dpkg, pid 4321)'))

    def test_a_stalled_install_beside_a_package_install_waits_for_the_package_install(self):
        self.system.installing = True
        self.io('rauc.service', 1)
        holder = [4321]
        def tick(t):
            if t >= 1800:
                holder[0] = None
        with patch.object(broker, 'dpkg_lock_holder', lambda path=None: holder[0]):
            done = self.run_drain(tick)
        # RAUC has been quiet since 0, so it goes as soon as dpkg has finished.
        self.assertEqual(done, 1800)
        self.assertIn('os-install', self.walls()[-1])
        self.assertNotIn('package-install', self.walls()[-1])

    def test_an_unwritable_fence_stops_holding_the_shutdown_after_the_window(self):
        fences = os.path.join(self.scratch_dir(), 'fence.d')
        Path(fences).write_text('not a directory')  # a /run that refuses the write
        with patch.object(broker, 'FENCE_DIR', fences):
            done = self.run_drain(lambda t: None)
        self.assertEqual(done, broker.STALL_S)
        self.assertIn('install fence', self.walls()[-1])

    def test_an_unwritable_fence_still_waits_for_a_package_install(self):
        fences = os.path.join(self.scratch_dir(), 'fence.d')
        Path(fences).write_text('not a directory')
        self.system.units = ['ceralive-software-update.service']
        def tick(t):
            if t >= 5000:
                self.system.units = []
        with patch.object(broker, 'FENCE_DIR', fences):
            done = self.run_drain(tick)
        # The fence has made no progress since 0, so it goes as soon as the package install has finished.
        self.assertEqual(done, 5000)
        self.assertIn('install fence', self.walls()[-1])

    def test_a_package_install_that_starts_during_the_last_readings_is_waited_for(self):
        self.race_dpkg_during_the_last_readings()

    def test_a_lock_the_drain_cant_open_for_writing_is_still_probed(self):
        self.race_dpkg_during_the_last_readings(eio=True)

    def test_the_drain_never_lets_go_without_dpkgs_lock_while_dpkg_could_run(self):
        # Nobody holds the lock, but the drain can't open it for writing until
        # 1500 s: a package install could take it at any moment, so no cut.
        lock = self.scratch_path()
        Path(lock).write_text('')
        self.system.installing = True
        self.io('rauc.service', 1)
        real_open = os.open
        def open_(path, flags, *args):
            if path == lock and flags & os.O_RDWR and self.clock[0] < 1500:
                raise OSError(errno.EIO, 'Input/output error')
            return real_open(path, flags, *args)
        with patch.object(broker, 'DPKG_LOCK', lock), patch.object(broker.os, 'open', open_):
            done = self.run_drain(lambda t: None)
        self.assertEqual(done, 1500)
        self.assertIn('os-install', self.walls()[-1])

    def test_without_a_dpkg_database_the_drain_still_lets_go(self):
        self.system.installing = True
        self.io('rauc.service', 1)
        missing = os.path.join(self.scratch_dir(), 'no-dpkg', 'lock-frontend')
        with patch.object(broker, 'DPKG_LOCK', missing):
            self.assertEqual(self.run_drain(lambda t: None), broker.STALL_S)

    def test_a_writer_that_first_shows_up_in_the_last_check_gets_its_window(self):
        fences = os.path.join(self.scratch_dir(), 'fence.d')
        Path(fences).write_text('not a directory')
        self.system.progress = 40
        self.io('rauc.service', 1)
        take = broker.hold_dpkg_lock
        def hold():
            self.system.installing = True  # RAUC starts between the two writer checks
            return take()
        with patch.object(broker, 'FENCE_DIR', fences), patch.object(broker, 'hold_dpkg_lock', hold), \
                patch.object(broker, 'DPKG_LOCK', self.scratch_path()):
            done = self.run_drain(lambda t: None)
        self.assertEqual(done, 2 * broker.STALL_S + 1, 'the new install got its own window')
        self.assertIn('os-install', self.walls()[-1])

    def race_dpkg_during_the_last_readings(self, eio=False):
        lock = self.scratch_path()
        Path(lock).write_text('')
        self.system.installing = True
        self.io('rauc.service', 1)
        system, holder = self.system, []
        def runner(argv, timeout):
            if 'Progress' in argv and self.clock[0] >= broker.STALL_S and not holder:
                r, w = os.pipe()
                pid = os.fork()
                if pid == 0:  # dpkg takes its lock while the drain reads RAUC's progress
                    fd = os.open(lock, os.O_RDWR)
                    fcntl.lockf(fd, fcntl.LOCK_EX)
                    os.write(w, b'x')
                    time.sleep(60)
                    os._exit(0)
                os.read(r, 1)
                holder.append(pid)
            return system(argv, timeout)
        def sleep(s):
            self.clock[0] += s
            if self.clock[0] >= 1000 and holder and holder[0]:
                os.kill(holder[0], 9)
                os.waitpid(holder[0], 0)
                holder[0] = None
            self.assertLess(self.clock[0], 4000, 'the drain still waits')
        parent, real_open = os.getpid(), os.open
        def open_(path, flags, *args):
            if eio and path == lock and flags & os.O_RDWR and os.getpid() == parent and self.clock[0] < 1000:
                raise OSError(errno.EIO, 'Input/output error')  # only the drain's write open fails
            return real_open(path, flags, *args)
        try:
            with patch.object(broker, 'DPKG_LOCK', lock), patch.object(broker.os, 'open', open_):
                broker.drain(sleep=sleep, now=lambda: self.clock[0], runner=runner)
        finally:
            if holder and holder[0]:
                os.kill(holder[0], 9)
                os.waitpid(holder[0], 0)
        self.assertTrue(holder, 'the race was set up')
        self.assertEqual(self.clock[0], 1000, 'let go only once dpkg was done')
        self.assertIn('os-install', self.walls()[-1])

    def test_a_missed_reading_does_not_erase_the_one_before(self):
        self.system.installing = True
        self.system.progress = 40
        def tick(t):
            if t == broker.STALL_S - 1:
                self.system.progress = None  # D-Bus timed out once
            elif t == broker.STALL_S:
                self.system.progress = 41
        self.assertEqual(self.run_drain(tick), 2 * broker.STALL_S)

    def test_a_writer_whose_detail_flips_is_the_same_writer(self):
        clock = [0]
        progress = broker.Progress(self.system, lambda: clock[0])
        labels = ('os-install (rauc.service)', 'os-install (RAUC unreadable: timed out)',
                  'install fence (No space left on device)', 'install fence (Read-only file system)')
        for t in range(0, 1200, 100):
            clock[0] = t
            stalled = progress.observe([labels[(t // 100) % 2], labels[2 + (t // 300) % 2]])
        self.assertEqual(stalled, 1100)

    def test_a_writer_that_leaves_and_comes_back_is_not_new_but_is_read_afresh(self):
        clock, group = [0], ['/system.slice/a']
        system = self.system
        def runner(argv, timeout):
            if '--property=ControlGroup' in argv:
                return subprocess.CompletedProcess(argv, 0, group[0] + '\n', '')
            return system(argv, timeout)
        def write(path, n):
            Path(self.cgroups, path.lstrip('/')).mkdir(parents=True, exist_ok=True)
            Path(self.cgroups, path.lstrip('/'), 'io.stat').write_text(f'8:0 rbytes=0 wbytes={n}\n')
        unit = 'ceralive-slot-sync.service'
        progress = broker.Progress(runner, lambda: clock[0])
        write('/system.slice/a', 1)
        self.assertEqual(progress.observe([unit]), 0)
        clock[0] = 100
        progress.observe([])
        group[0] = '/system.slice/b'  # started again: a new control group
        write('/system.slice/b', 5)
        clock[0] = 200
        self.assertEqual(progress.observe([unit]), 200, 'back, not new; a first reading is not progress')
        write('/system.slice/b', 9)
        clock[0] = 300
        self.assertEqual(progress.observe([unit]), 0, 'its bytes in the new group are seen')

    def test_the_bound_is_the_documented_one(self):
        self.assertEqual(broker.STALL_S, 600)
        self.assertEqual(broker.io_bytes('8:0 rbytes=5 wbytes=7 rios=1\n8:16 rbytes=1 wbytes=2 dbytes=99\n'), 15)
        for item in ('os-install (rauc.service)', 'os-install (RAUC unreadable: x)', 'install fence (Read-only file system)',
                     'ceralive-slot-sync.service', 'ceralive-boot-script-sync.service', 'ceralive-os-stage-guard.service'):
            self.assertTrue(broker.stall_cuttable(item), item)


class StageLease(Harness):
    """CeraUI's OS-stage guard holds the update lock as a lease and lets go
    only on CeraUI's release token; it ignores SIGTERM. Without CeraUI it is
    not a writer: once RAUC has settled it is let go, so a power-off never
    waits on it forever."""
    TOKEN = '0b5e7d2c-1f3a-4c8e-9d6b-7a2e4f1c3b5d'

    def setUp(self):
        super().setUp()
        self.stage = os.path.join(self.dir, 'os-stage')
        p = patch.object(broker, 'OS_STAGE_DIR', self.stage)
        p.start()
        self.addCleanup(p.stop)
        holder = os.open(self.paths['update.lock'], os.O_RDWR)
        fcntl.flock(holder, fcntl.LOCK_EX)
        self.system.hold_stage_lease(self.stage, self.TOKEN, holder)
        self.addCleanup(self.system.guard_gone)
        self.slept = []
        p = patch.object(broker.time, 'sleep', lambda s: self.slept.append(s))
        p.start()
        self.addCleanup(p.stop)

    def admit_button(self):
        conn = Draining.admit_button(self)
        self.addCleanup(conn.close)
        return conn

    def advance(self, seconds, step=1.0):
        for _ in range(int(seconds / step)):
            self.clock[0] += step
            self.pump(lambda: False, rounds=1)

    def release_file(self):
        try:
            return Path(self.stage, 'release').read_text()
        except OSError:
            return None

    def test_a_lease_left_by_a_stopped_ceraui_is_released_once_rauc_settles(self):
        self.admit_button()
        self.advance(2)
        self.assertEqual(self.system.submissions(), [])
        self.assertIsNone(self.release_file(), 'released before RAUC had settled')
        self.assertIn('update lock', self.state_json())
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertEqual(self.release_file(), self.TOKEN + '\n')
        self.assertEqual(oct(os.stat(os.path.join(self.stage, 'release')).st_mode & 0o777), '0o600')
        self.assertIsNone(self.system.guard)
        self.assertEqual(self.system.kills(), [], 'the token is enough for the packaged guard')
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_an_update_lock_that_cannot_be_opened_does_not_release_the_lease(self):
        """An open error says nothing about who holds the lock: the lease is
        not let go on it, and the request still goes ahead at the bound."""
        missing = os.path.join(self.dir, 'gone', 'ceralive-update.lock')
        with patch.object(broker, 'UPDATE_LOCK', missing):
            self.admit_button()
            self.advance(broker.LEASE_SETTLE_S + 4)
            self.assertIsNone(self.release_file(), 'lease let go over a lock the broker cannot open')
            self.assertIn('update lock (No such file or directory)', self.state_json())
            self.clock[0] += broker.ADMISSION_BOUND_S
            self.assertTrue(self.pump(lambda: self.system.submissions()))
        self.assertIsNone(self.release_file())

    def test_a_lease_is_kept_while_rauc_installs(self):
        self.system.installing = True
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S * 4)
        self.assertIsNone(self.release_file())
        self.assertEqual(self.system.submissions(), [])
        self.system.installing = False
        self.advance(broker.LEASE_SETTLE_S - 2)
        self.assertIsNone(self.release_file(), 'the settle time starts when RAUC goes idle')
        self.advance(4)
        self.assertEqual(self.release_file(), self.TOKEN + '\n')
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_a_running_ceraui_lets_go_itself(self):
        self.system.ceraui = 'active'
        self.admit_button()
        self.advance(broker.LEASE_GRACE_S * 3)
        self.assertIsNone(self.release_file(), 'a live CeraUI owns its release')
        self.assertEqual(self.system.submissions(), [])
        self.system.ceraui = 'activating'  # restarting: it adopts its guard
        self.advance(broker.LEASE_GRACE_S)
        self.assertIsNone(self.release_file())
        self.system.ceraui = 'failed'  # gave up restarting
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertEqual(self.release_file(), self.TOKEN + '\n')

    def test_a_guard_that_does_not_exit_on_its_token_is_killed(self):
        self.system.guard_exits = False
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertEqual(len(self.system.kills()), 1)
        self.assertIn('--signal=SIGKILL', self.system.kills()[0])
        self.assertTrue(self.pump(lambda: self.system.submissions()))

    def test_the_token_is_written_only_once_the_guard_is_ready(self):
        os.unlink(os.path.join(self.stage, 'ready'))  # not in its release loop yet
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertIsNone(self.release_file())
        self.assertEqual(len(self.system.kills()), 1)

    def test_a_ready_mark_of_another_attempt_is_not_answered(self):
        Path(self.stage, 'ready').write_text('11111111-2222-4333-8444-555555555555\n')
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertIsNone(self.release_file())
        self.assertEqual(len(self.system.kills()), 1)

    def test_rauc_busy_again_restarts_the_settle_time(self):
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S - 2)
        self.system.installing = True
        self.advance(1)
        self.system.installing = False
        self.advance(broker.LEASE_SETTLE_S - 2)
        self.assertIsNone(self.release_file(), 'idle time before the install counted')
        self.advance(3)
        self.assertEqual(self.release_file(), self.TOKEN + '\n')

    def test_a_foreign_token_directory_is_not_written(self):
        os.chmod(self.stage, 0o755)  # not the guard's private directory
        self.admit_button()
        self.advance(broker.LEASE_SETTLE_S + 2)
        self.assertIsNone(self.release_file())
        self.assertEqual(len(self.system.kills()), 1)


class RecheckThree(Harness):
    """Third re-check: joins never create, one consistent record, a stable RAUC owner."""

    def as_unit(self, unit, action=b'POWEROFF\n'):
        with patch.object(broker, 'system_unit', lambda pidfd: unit), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect(action)
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or bool(got))
        return conn, got

    # P1: a join must never create a request without the operator's confirmation
    def test_a_request_ending_between_lookup_and_join_never_admits_an_unconfirmed_operator(self):
        self.system.installing = True
        self.as_unit('ceralive-button.service')
        first = self.broker.committed['id']
        inner = self.broker.lock
        armed = []

        class RacingLock:
            """The committer records a failure right after the I/O thread's
            first look at the pending request."""
            def __init__(self):
                self.depth = 0
            def acquire(self, *a, **k):
                got = inner.acquire(*a, **k)
                if got:
                    self.depth += 1
                return got
            def release(self):
                self.depth -= 1
                inner.release()
                if self.depth == 0 and armed:
                    armed.clear()
                    with inner:
                        test.broker.fail('refused by logind')
            __enter__ = acquire
            def __exit__(self, *exc):
                self.release()

        test = self
        self.broker.lock = RacingLock()
        with patch.object(broker, 'is_operator', lambda uid, gid: armed.append(1) or True):
            pid, master, out = self.operator_on_pty()
            self.pump(lambda: self.broker.committed is None and 'FAILED' in self.read_pipe(out) or self.broker.committed not in (None,) and self.broker.committed['id'] != first, rounds=100)
            self.pump(lambda: False, rounds=10)
        self.broker.lock = inner
        if self.broker.committed is not None:
            self.assertEqual(self.broker.committed['id'], first, 'a new request was created without a typed confirmation')
        self.assertEqual(self.system.submissions(), [])
        self.assertEqual(self.persisted(first)['state'], 'failed')

    def test_commit_requires_a_service_origin_or_a_confirmed_terminal(self):
        a, b = socket.socketpair()
        request = broker.Request(a, 0)
        request.action, request.origin, request.uid = 'poweroff', 'terminal', 1000
        self.broker.commit(request)
        self.assertIsNone(self.broker.committed)
        self.assertTrue(b.recv(100).startswith(b'REFUSED'))
        b.close()

    # P1: what the client is told and what a restarted broker resumes agree
    def test_every_admission_write_boundary_leaves_answer_and_record_in_agreement(self):
        real_replace, real_fsync = os.replace, os.fsync
        state = self.state
        def nth(n, real):
            calls = []
            def failing(*a, **k):
                if real is real_replace and a[1] != state:
                    return real(*a, **k)  # only writes of the broker's record count
                calls.append(1)
                if len(calls) == n:
                    raise OSError(28, 'No space left on device')
                return real(*a, **k)
            return failing
        boundaries = {'first rename': ('replace', 1), 'second rename': ('replace', 2),
                      'first fsync': ('fsync', 1), 'second fsync': ('fsync', 2)}
        for name, (call, n) in boundaries.items():
            with self.subTest(boundary=name):
                self.broker.release()
                for leftover in (self.state, self.fence):
                    if os.path.exists(leftover):
                        os.unlink(leftover)
                self.broker = self.new_broker()
                self.system.installing = True
                target = 'replace' if call == 'replace' else 'fsync'
                with patch.object(broker.os, target, nth(n, real_replace if target == 'replace' else real_fsync)):
                    _, got = self.as_unit('ceralive.service')
                admitted = bool(got) and got[0].startswith('ADMITTED')
                self.broker.release()
                self.broker = self.new_broker()
                resumed = self.broker.committed is not None
                self.assertEqual(admitted, resumed, f'told {got}, a restart resumes: {resumed}')

    def test_a_failure_is_recorded_before_a_newer_request_can_replace_it(self):
        self.system.logind = 'refuse'
        real = broker.write_json
        blocked = [True]
        def failing(path, record):
            if blocked[0] and record.get('state') == 'failed':
                raise OSError(28, 'No space left on device')
            return real(path, record)
        with patch.object(broker, 'write_json', failing):
            self.as_unit('ceralive-button.service')
            first = json.loads(self.state_json())['id']
            self.pump(lambda: len(self.system.submissions()) == 1)
            self.pump(lambda: False, rounds=5)
            self.system.logind = 'ok'
            self.system.installing = True
            _, got = self.as_unit('ceralive.service')
            if got and got[0].startswith('ADMITTED'):
                self.assertEqual(self.persisted(first)['state'], 'failed', 'a newer request replaced an unrecorded failure')
            blocked[0] = False
            self.pump(lambda: (self.persisted(first) or {}).get('state') == 'failed')
        self.assertEqual(self.persisted(first)['state'], 'failed')
        _, got = self.as_unit('ceralive.service')
        self.assertTrue(got[0].startswith(('ADMITTED', 'PENDING')), got)

    # CeraUI's reservation: a failure stays readable by id
    def test_a_failure_outlives_many_newer_requests(self):
        self.system.logind = 'refuse'
        _, got = self.as_unit('ceralive.service')
        first = got[0].split()[2]
        self.pump(lambda: self.broker.committed is None)
        for _ in range(40):
            self.as_unit('ceralive.service')
            self.pump(lambda: self.broker.committed is None)
        self.assertEqual((self.persisted(first) or {}).get('state'), 'failed')

    def test_only_finished_records_older_than_a_day_are_dropped(self):
        now, boot = broker.boot_clock(), broker.boot_id()
        at = lambda age: {'time': int(time.time()), 'boot_id': boot, 'boottime': now - age}
        Path(self.state).write_text(json.dumps({'state': 'idle', 'time': int(time.time()), 'requests': {
            'aaaaaaaaaaaa': {'state': 'failed', 'id': 'aaaaaaaaaaaa', **at(2 * 86400)},
            'bbbbbbbbbbbb': {'state': 'failed', 'id': 'bbbbbbbbbbbb', **at(3600)},
            'cccccccccccc': {'state': 'uncertain', 'id': 'cccccccccccc', **at(2 * 86400)},
        }}))
        self.broker.release()
        self.broker = self.new_broker()
        self.as_unit('ceralive.service')
        requests = json.loads(self.state_json())['requests']
        self.assertNotIn('aaaaaaaaaaaa', requests)
        self.assertIn('bbbbbbbbbbbb', requests)
        self.assertIn('cccccccccccc', requests)
        self.assertIn(self.broker.committed['id'], requests)

    # P2: RAUC's Operation and mounts are read from one stable owner
    def test_an_owner_change_mid_check_is_observed_again(self):
        self.rauc_proc(4343, start=900, mounts=['/run/rauc/mnt/bundle'])
        self.system.rauc_pids = [4242, 4343]
        self.assertTrue(broker.rauc_installing(self.system))

    def test_an_owner_that_never_holds_still_counts_as_busy(self):
        self.rauc_proc(4343, start=900)
        self.system.rauc_pids = [4242, 4343] * 20
        self.assertTrue(broker.rauc_installing(self.system))

    def test_a_reused_pid_is_not_the_same_owner(self):
        lookups = []
        def restart():
            lookups.append(1)
            if len(lookups) == 2:  # RAUC restarted under the same pid, mid-install
                self.rauc_proc(4242, start=999, mounts=['/run/rauc/mnt/bundle'])
        self.system.on_lookup = restart
        self.assertTrue(broker.rauc_installing(self.system))

    def test_a_lost_bus_name_while_the_unit_still_runs_is_busy(self):
        self.system.rauc_pids = [4242, None]
        for unit, busy in (('deactivating', True), ('active', True), ('activating', True), ('inactive', False), ('failed', False)):
            with self.subTest(unit=unit):
                self.system.rauc_pids = [4242, None]
                self.system.rauc_unit = unit
                self.assertEqual(broker.rauc_installing(self.system), busy)


class RecheckFour(Harness):
    """Fourth re-check: recovery keeps evidence, an unrecorded failure is told,
    retention follows boot time."""

    def as_unit(self, unit, action=b'POWEROFF\n', keep=False):
        with patch.object(broker, 'system_unit', lambda pidfd: unit), \
             patch.object(broker, 'peer_identity', lambda c, real=broker.peer_identity: (lambda r: (r[0], 0, r[2], r[3]))(real(c))):
            conn = self.connect(action)
            got = []
            self.pump(lambda: got.extend(self.lines(conn)) or bool(got))
        return conn, got

    def restart_with(self, state=None, fence=None):
        self.broker.release()
        for path in (self.state, self.fence):
            if os.path.exists(path):
                os.unlink(path)
        if state is not None:
            Path(self.state).write_bytes(state)
        if fence is not None:
            os.makedirs(self.fence_dir, exist_ok=True)
            Path(self.fence).write_text(fence + '\n')
        self.broker = self.new_broker()

    # P1: recovery never turns lost evidence into idle
    def test_a_surviving_fence_without_state_is_uncertain_not_idle(self):
        self.restart_with(fence='abcabcabcabc')
        self.assertTrue(os.path.exists(self.fence), 'the fence of an unknown request was removed')
        record = json.loads(self.state_json())
        self.assertEqual(record['state'], 'uncertain')
        self.assertEqual(record['id'], 'abcabcabcabc')
        _, got = self.as_unit('ceralive-button.service')
        self.assertTrue(got[0].startswith('REFUSED'), got)
        self.assertIn('unknown', got[0])
        self.pump(lambda: False, rounds=5)
        self.assertEqual(self.system.submissions(), [])

    def test_unreadable_state_is_never_written_over(self):
        for fence in ('abcabcabcabc', None):
            with self.subTest(fence=fence):
                garbage = b'{"state": "submitting", "id": "abcab'
                self.restart_with(state=garbage, fence=fence)
                self.assertEqual(Path(self.state).read_bytes(), garbage)
                if fence:
                    self.assertTrue(os.path.exists(self.fence))
                _, got = self.as_unit('ceralive.service')
                self.assertTrue(got[0].startswith('REFUSED'), got)
                self.assertEqual(Path(self.state).read_bytes(), garbage)
                self.assertEqual(self.system.submissions(), [])

    def test_a_fresh_start_is_idle(self):
        self.restart_with()
        self.assertEqual(json.loads(self.state_json())['state'], 'idle')
        _, got = self.as_unit('ceralive.service')
        self.assertTrue(got[0].startswith('ADMITTED'), got)

    def test_a_fence_whose_request_is_recorded_failed_is_stale(self):
        now = int(time.time())
        record = {'state': 'failed', 'time': now, 'id': 'abcabcabcabc', 'action': 'poweroff', 'origin': 'button'}
        self.restart_with(state=json.dumps(dict(record, requests={'abcabcabcabc': record})).encode(), fence='abcabcabcabc')
        self.assertFalse(os.path.exists(self.fence))
        self.assertIsNone(self.broker.committed)

    # P2: an unrecorded failure is told, not hidden
    def block_failed_writes(self):
        real = broker.write_json
        def failing(path, record):
            if record.get('state') == 'failed':
                raise OSError(28, 'No space left on device')
            return real(path, record)
        return patch.object(broker, 'write_json', failing)

    def test_waiters_learn_a_failure_that_could_not_be_recorded(self):
        self.system.logind = 'refuse'
        with self.block_failed_writes():
            conn, got = self.as_unit('ceralive.service')
            self.assertTrue(got[0].startswith('ADMITTED'), got)
            self.pump(lambda: got.extend(self.lines(conn)) or any(l.startswith('FAILED') for l in got), rounds=50)
        failed = [l for l in got if l.startswith('FAILED')]
        self.assertTrue(failed, f'a waiter saw only {got}')
        self.assertIn('not recorded', failed[0])

    def test_new_requests_during_an_unrecorded_failure_are_told_why(self):
        self.system.logind = 'refuse'
        with self.block_failed_writes():
            self.as_unit('ceralive-button.service')
            self.pump(lambda: self.broker.committed and self.broker.committed['stage'] == 'failing')
            _, got = self.as_unit('ceralive.service')
        self.assertTrue(got[0].startswith('REFUSED'), got)
        self.assertIn('refused by logind', got[0])
        self.assertIn('could not be recorded', got[0])

    # P3: a finished result is kept for 24 h of boot time, whatever the wall clock does
    def test_retention_follows_boot_time_not_the_wall_clock(self):
        boot = [5000.0]
        wall = [time.time()]
        with patch.object(broker, 'boot_clock', lambda: boot[0], create=True), \
             patch.object(broker.time, 'time', lambda: wall[0]):
            self.system.logind = 'refuse'
            _, got = self.as_unit('ceralive.service')
            first = got[0].split()[2]
            self.pump(lambda: self.broker.committed is None)
            wall[0] += 3 * 86400  # the clock is corrected forward by three days
            self.as_unit('ceralive.service')
            self.pump(lambda: self.broker.committed is None)
            self.assertEqual((self.persisted(first) or {}).get('state'), 'failed', 'pruned after a wall-clock step')
            boot[0] += 86400 + 1
            self.as_unit('ceralive.service')
            self.pump(lambda: self.broker.committed is None)
            self.assertIsNone(self.persisted(first), 'kept beyond 24 h of boot time')


class RecheckFive(Harness):
    """Fifth re-check: a lost request clears only by reboot or an operator's
    typed recovery; the in-flight check fails closed; fence and lock retried."""

    def setUp(self):
        super().setUp()
        self.op = patch.object(broker, 'is_operator', lambda uid, gid: True)
        self.op.start()
        self.addCleanup(self.op.stop)

    restart_with = RecheckFour.restart_with
    as_unit = RecheckFour.as_unit

    def recover_on_pty(self, word=b'recover'):
        pid, master, out = self.operator_on_pty(b'RECOVER\n')
        prompt = []
        self.pump(lambda: prompt.append(self.read_master(master)) or 'press Enter' in ''.join(prompt))
        os.write(master, word + b'\n')
        got = []
        self.pump(lambda: got.append(self.read_pipe(out)) or any(w in ''.join(got) for w in ('RECOVERED', 'REFUSED')))
        return ''.join(prompt), ''.join(got)

    def test_a_lost_request_never_clears_by_itself(self):
        self.restart_with(fence='abcabcabcabc')
        for _ in range(20):
            self.clock[0] += 60
            self.pump(lambda: False, rounds=2)
        self.assertIsNotNone(self.broker.committed, 'cleared without reboot or recovery')
        self.assertTrue(os.path.exists(self.fence))
        _, got = self.as_unit('ceralive.service')
        self.assertTrue(got[0].startswith('REFUSED'), got)
        for what in ('ceralive-poweroff --recover', 'systemctl poweroff', 'holding the button'):
            self.assertIn(what, got[0])

    def test_an_operator_clears_it_with_a_typed_word(self):
        self.restart_with(fence='abcabcabcabc')
        prompt, got = self.recover_on_pty()
        self.assertIn('may still be in flight', prompt)
        self.assertIn('Type recover', prompt)
        self.assertIn('RECOVERED abcabcabcabc', got)
        self.assertIsNone(self.broker.committed)
        self.assertFalse(os.path.exists(self.fence))
        self.assertEqual(self.persisted('abcabcabcabc')['state'], 'uncertain')
        self.assertEqual(self.system.submissions(), [], 'the lost request was resubmitted')
        _, got = self.as_unit('ceralive.service')
        self.assertTrue(got[0].startswith('ADMITTED'), got)

    def test_recovery_clears_unreadable_state_too(self):
        self.restart_with(state=b'not json', fence='abcabcabcabc')
        _, got = self.recover_on_pty()
        self.assertIn('RECOVERED', got)
        self.assertEqual(json.loads(self.state_json())['state'], 'uncertain')

    def test_a_wrong_word_or_a_shutdown_in_flight_keeps_it(self):
        self.restart_with(fence='abcabcabcabc')
        _, got = self.recover_on_pty(b'poweroff')
        self.assertIn('REFUSED', got)
        self.assertIsNotNone(self.broker.committed)
        self.system.preparing = True
        _, got = self.recover_on_pty()
        self.assertIn('REFUSED', got)
        self.assertIn('may be in flight', got)
        self.assertIsNotNone(self.broker.committed)
        self.assertTrue(os.path.exists(self.fence))

    def test_recovery_needs_an_operator_terminal_and_something_to_recover(self):
        self.restart_with(fence='abcabcabcabc')
        _, got = self.as_unit('ceralive.service', b'RECOVER\n')
        self.assertEqual(got[0], 'REFUSED recovery needs an operator at their own terminal')
        self.assertIsNotNone(self.broker.committed)
        self.restart_with()
        _, got = self.recover_on_pty()
        self.assertIn('REFUSED nothing to recover', got)

    def test_an_unreadable_manager_state_is_not_quiet(self):
        def system(answer, code):
            def runner(argv, timeout):
                if property_get(argv) == 'PreparingForShutdown':
                    return subprocess.CompletedProcess(argv, 0, 'v b false\n', '')
                if argv[:2] == ['systemctl', 'list-jobs']:
                    return subprocess.CompletedProcess(argv, 0, '', '')
                return subprocess.CompletedProcess(argv, code, answer, 'Failed to connect to bus\n' if not answer else '')
            return runner
        self.assertTrue(broker.shutdown_in_flight(system('', 1)), 'a failed manager query with empty stdout counted as quiet')
        self.assertTrue(broker.shutdown_in_flight(system('stopping\n', 1)))
        self.assertTrue(broker.shutdown_in_flight(system('offline\n', 1)))
        self.assertEqual(broker.shutdown_in_flight(system('running\n', 0)), [])
        self.assertEqual(broker.shutdown_in_flight(system('degraded\n', 1)), [])

    def test_fence_and_update_lock_are_retried_until_held(self):
        blocker = os.open(self.paths['update.lock'], os.O_RDWR)
        fcntl.flock(blocker, fcntl.LOCK_EX)
        os.makedirs(self.dir, exist_ok=True)
        real_dir = self.fence_dir
        self.restart_with()
        self.broker.release()
        Path(real_dir).mkdir(exist_ok=True)
        os.rmdir(real_dir)
        Path(real_dir).write_text('not a directory')  # the fence can't be written yet
        Path(self.state).write_bytes(b'not json')
        self.broker = self.new_broker()
        self.assertNotIn('update', self.broker.locks)
        _, got = self.as_unit('ceralive.service')
        self.assertIn('REFUSED', got[0])
        os.unlink(real_dir)
        os.close(blocker)
        for _ in range(12):
            self.clock[0] += 30
            self.pump(lambda: False, rounds=2)
        self.assertTrue(os.path.exists(self.fence), 'the fence was not restored')
        self.assertIn('update', self.broker.locks, 'the update lock was not taken')
        self.assertIsNotNone(self.broker.committed)

    def test_a_record_missing_required_fields_is_lost_evidence(self):
        for bad in (b'{"time": 1}', b'{"state": "waiting"}', b'{"state": "idle", "requests": []}', b'[]'):
            with self.subTest(record=bad):
                self.restart_with(state=bad)
                self.assertIsNotNone(self.broker.committed, 'a malformed record became idle')
                self.assertEqual(Path(self.state).read_bytes(), bad)


class RecheckSix(RecheckFive):
    """Sixth re-check: a recovery confirms the request it showed, one at a time;
    unknown outcomes refuse joins; only a literal cleared: true is stale."""

    # RecheckFive's tests are not run again here.
    for name in [n for n in vars(RecheckFive) if n.startswith('test_')]:
        locals()[name] = None
    del name

    def prompt_recover(self):
        pid, master, out = self.operator_on_pty(b'RECOVER\n')
        seen = []
        self.assertTrue(self.pump(lambda: seen.append(self.read_master(master)) or 'press Enter' in ''.join(seen)))
        return master, out, ''.join(seen)

    def answers(self, out):
        got = []
        self.pump(lambda: got.append(self.read_pipe(out)) or any(w in ''.join(got) for w in ('RECOVERED', 'REFUSED')))
        return ''.join(got)

    def test_an_old_prompt_never_clears_a_later_unknown_request(self):
        self.restart_with(fence='aaaaaaaaaaaa')
        master_a, out_a, prompt = self.prompt_recover()  # shows request A, left open
        self.assertIn('aaaaaaaaaaaa', prompt)
        _, got = self.recover_on_pty()  # another terminal clears A
        self.assertIn('RECOVERED aaaaaaaaaaaa', got)
        self.system.logind = 'noreply'
        _, admitted = self.as_unit('ceralive.service')
        b = admitted[0].split()[2]
        self.assertTrue(self.pump(lambda: self.broker.committed and self.broker.committed['stage'] == 'uncertain'))
        self.assertEqual(self.broker.committed['id'], b)
        os.write(master_a, b'recover\n')  # the old confirmation, for A
        got = self.answers(out_a)
        self.assertIn('REFUSED', got)
        self.assertIn('changed', got)
        self.assertEqual(self.broker.committed['id'], b, 'a confirmation for A cleared B')
        self.assertEqual(Path(self.fence).read_text().strip(), b)

    def test_one_recovery_at_a_time_and_every_operator_gets_an_answer(self):
        self.restart_with(fence='aaaaaaaaaaaa')
        master_1, out_1, _ = self.prompt_recover()
        master_2, out_2, _ = self.prompt_recover()
        os.write(master_1, b'recover\n')
        os.write(master_2, b'recover\n')
        for _ in range(20):  # both answers read before the committer runs
            self.broker.step(0.02)
            self.broker.deliver()
        got_1, got_2 = self.answers(out_1), self.answers(out_2)
        self.pump(lambda: False, rounds=5)
        got_1 += self.read_pipe(out_1)
        got_2 += self.read_pipe(out_2)
        finals = [g for g in (got_1, got_2) if 'RECOVERED' in g or 'REFUSED' in g]
        self.assertEqual(len(finals), 2, f'an operator got no answer: {got_1!r} / {got_2!r}')
        self.assertEqual(sum('RECOVERED' in g for g in (got_1, got_2)), 1)
        self.assertIsNone(self.broker.committed)

    def test_a_no_reply_request_refuses_every_other_request(self):
        self.system.logind = 'noreply'
        self.as_unit('ceralive.service')
        self.pump(lambda: self.broker.committed and self.broker.committed['stage'] == 'uncertain')
        for unit, action in (('ceralive.service', b'POWEROFF\n'), ('ceralive-button.service', b'POWEROFF\n'),
                             ('ceralive.service', b'REBOOT\n')):
            _, got = self.as_unit(unit, action)
            self.assertTrue(got[0].startswith('REFUSED'), (unit, got))
            self.assertIn('ceralive-poweroff --recover', got[0])
        self.assertEqual(self.broker.waiters, [])

    def test_only_a_literal_cleared_true_makes_a_fence_stale(self):
        for cleared in ('false', 1, 'true', [True]):
            with self.subTest(cleared=cleared):
                entry = {'state': 'uncertain', 'id': 'aaaaaaaaaaaa', 'action': 'poweroff', 'origin': 'ceraui',
                         'time': int(time.time()), 'cleared': cleared}
                self.restart_with(state=json.dumps(dict(entry, requests={'aaaaaaaaaaaa': entry})).encode(),
                                  fence='aaaaaaaaaaaa')
                self.assertIsNotNone(self.broker.committed, 'a non-boolean cleared value released the fence')
                self.assertTrue(os.path.exists(self.fence))
        entry = dict(entry, cleared=True)
        self.restart_with(state=json.dumps(dict(entry, state='idle', requests={'aaaaaaaaaaaa': entry})).encode(),
                          fence='aaaaaaaaaaaa')
        self.assertIsNone(self.broker.committed)
        self.assertFalse(os.path.exists(self.fence))


class Parsing(unittest.TestCase):
    def test_stat_fields_after_a_command_name_with_spaces(self):
        sample = b'123 (a b) c) S 1 123 123 34817 123 4194560 0'
        self.assertEqual(broker.parse_stat(sample), {'pgrp': 123, 'session': 123, 'tty_nr': 34817, 'tpgid': 123})

    def test_terminal_paths(self):
        self.assertEqual(broker.tty_path(os.makedev(136, 3)), '/dev/pts/3')
        self.assertEqual(broker.tty_path(os.makedev(137, 1)), '/dev/pts/257')
        self.assertEqual(broker.tty_path(os.makedev(4, 1)), '/dev/tty1')
        self.assertEqual(broker.tty_path(os.makedev(4, 66)), '/dev/ttyS2')
        self.assertIsNone(broker.tty_path(os.makedev(5, 0)))  # /dev/tty is never trusted
        self.assertIsNone(broker.tty_path(os.makedev(5, 1)))  # /dev/console

    def test_only_a_direct_system_service_is_a_unit_origin(self):
        cases = {
            b'0::/system.slice/ceralive.service\n': 'ceralive.service',
            b'0::/system.slice/ceralive.service/sub\n': None,
            b'0::/user.slice/user-0.slice/user@0.service/app.slice/ceralive.service\n': None,
            b'0::/user.slice/user-1000.slice/session-c1.scope\n': None,
        }
        for data, expected in cases.items():
            with patch.object(broker, 'read_bracketed', lambda pidfd, name, d=data: (1, d)):
                self.assertEqual(broker.system_unit(3), expected, data)



class DrainHungRauc(unittest.TestCase):
    """The drain against a RAUC whose daemon hangs (SIGSTOPped mid-install):
    every Operation and Progress read ends at its 5 s timeout, so a round is
    two 5 s reads, the owner lookups, the unit query and the 1 s sleep. The
    status lines keep their cadence, the cut lands at most one round plus the
    last check's unit query after STALL_S (inside 615 s for bench-sized
    rounds), and a slot sync that writes during a hung read keeps its window.
    A fake clock; nothing sleeps."""

    READ_S = 5
    SYNC = 'ceralive-slot-sync.service'

    def setUp(self):
        proc = tempfile.mkdtemp(prefix='drain-proc-')
        self.addCleanup(shutil.rmtree, proc)
        os.makedirs(os.path.join(proc, '4242'))
        Path(proc, '4242', 'cmdline').write_bytes(b'/usr/bin/rauc\0service\0')
        Path(proc, '4242', 'mountinfo').write_text('')
        Path(proc, '4242', 'stat').write_text('4242 (rauc) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 20 0 3 0 777 1 1\n')
        self.cgroups = tempfile.mkdtemp(prefix='drain-cg-')
        self.addCleanup(shutil.rmtree, self.cgroups)
        fences = tempfile.mkdtemp(prefix='drain-fence-')
        self.addCleanup(shutil.rmtree, fences)
        for unit in ('rauc.service', self.SYNC):
            Path(self.cgroups, 'system.slice', unit).mkdir(parents=True)
            self.io(unit, 1048576)
        for p in (patch.object(broker, 'PROC_ROOT', proc),
                  patch.object(broker, 'CGROUP_ROOT', self.cgroups),
                  patch.object(broker, 'DPKG_LOCK', '/nonexistent/lock-frontend'),
                  patch.object(broker, 'FENCE_DIR', fences),
                  patch.object(broker, 'ACTIVATION_LOCK', os.path.join(fences, 'activate.lock'))):
            p.start()
            self.addCleanup(p.stop)

    def io(self, unit, wbytes):
        Path(self.cgroups, 'system.slice', unit, 'io.stat').write_text(
            f'179:0 rbytes=0 wbytes={wbytes} rios=1 wios=1 dbytes=0 dios=0\n')

    def hung_drain(self, lookup_s=0.0, units_s=0.0, sync_writes_at=None, start=81.0):
        """Run the drain with RAUC hung. lookup_s is what one bus-owner lookup
        costs and units_s what one unit query costs (both shift the round's
        phase). With sync_writes_at, a slot sync runs too and writes once,
        that many seconds after the drain started. Returns the drain's start,
        the time of each status line and the time and text of the cut's wall."""
        clock = [start]
        self.io(self.SYNC, 1048576)
        system = FakeSystem()
        system.rauc_pid, system.rauc_unit, system.system_state = 4242, 'active', 'stopping'
        if sync_writes_at is not None:
            system.units = [self.SYNC]
        lines, walls = [], []
        def advance(s):
            if sync_writes_at is not None and clock[0] < start + sync_writes_at <= clock[0] + s:
                self.io(self.SYNC, 2 * 1048576)
            clock[0] += s
        def runner(argv, timeout):
            if property_get(argv) in ('Operation', 'Progress'):
                advance(self.READ_S)
                return subprocess.CompletedProcess(argv, 1, '', 'Call failed: Connection timed out\n')
            if argv[:1] == ['busctl'] and 'GetConnectionUnixProcessID' in argv:
                advance(lookup_s)
            if argv[:2] == ['systemctl', 'list-units']:
                advance(units_s)
            if argv[:1] == ['wall']:
                walls.append((clock[0], argv[1]))
            return system(argv, timeout)
        def sleep(s):
            advance(s)
            if clock[0] > start + 4 * 3600:
                raise AssertionError(f'the drain still waits at {clock[0]} s')
        def log(message):
            if message.startswith('Shutdown waits for:'):
                lines.append(clock[0])
        with patch.object(broker, 'log', log):
            self.assertEqual(broker.drain(sleep=sleep, now=lambda: clock[0], runner=runner), 0)
        return start, lines, walls

    PHASES = (0.0, 0.1, 0.25, 0.5, 0.75, 1.0, 1.5, 2.0)
    UNIT_QUERIES = (0.0, 0.3, 1.0, 2.0)

    def round_s(self, lookup_s, units_s):
        return 2 * self.READ_S + 2 * lookup_s + units_s + 1

    def test_status_lines_come_about_every_30_s_with_11_s_rounds(self):
        for lookup_s in self.PHASES:
            started, lines, _ = self.hung_drain(lookup_s)
            round_s = self.round_s(lookup_s, 0.0)
            gaps = [b - a for a, b in zip(lines, lines[1:])]
            self.assertGreaterEqual(len(lines), 15, (lookup_s, lines))
            for gap in gaps:
                self.assertGreaterEqual(gap, 30 - 1e-6, (lookup_s, gaps))
                self.assertLess(gap, 30 + round_s, (lookup_s, gaps))

    def test_a_hung_install_is_cut_within_615_s_of_the_drain_start(self):
        for lookup_s in self.PHASES:
            for units_s in self.UNIT_QUERIES:
                case = (lookup_s, units_s)
                started, _, walls = self.hung_drain(lookup_s, units_s)
                self.assertEqual(len(walls), 1, (case, walls))
                at, text = walls[0]
                cut = at - started
                round_s = self.round_s(lookup_s, units_s)
                self.assertIn('Shutdown stops waiting for os-install (rauc.service)', text)
                self.assertGreaterEqual(cut, broker.STALL_S, (case, cut, text))
                # At most one round late, plus the last check's unit query.
                self.assertLessEqual(cut, broker.STALL_S + round_s + units_s + 1e-6, (case, cut, text))
                if round_s + units_s <= 15:
                    self.assertLessEqual(cut, 615, (case, cut, text))

    def test_a_slot_sync_that_writes_during_a_hung_read_keeps_its_window(self):
        # The sync writes once, at a moment swept across the rounds around the
        # cut (inside the hung reads too): it must then get a full STALL_S.
        for lookup_s in (0.0, 0.5, 1.0):
            for tenth in range(5850, 6200, 3):
                writes_at = tenth / 10
                started, _, walls = self.hung_drain(lookup_s, 0.3, sync_writes_at=writes_at)
                cuts = [wall for wall in walls if 'stops waiting for' in wall[1]]
                self.assertEqual(len(cuts), 1, (lookup_s, writes_at, walls))
                at, text = cuts[0]
                cut = at - started
                self.assertIn(self.SYNC, text)
                if cut >= writes_at:
                    self.assertGreaterEqual(cut - writes_at, broker.STALL_S, (lookup_s, writes_at, cut))


if __name__ == '__main__':
    unittest.main(argv=sys.argv[:1] + sys.argv[1:], verbosity=1)

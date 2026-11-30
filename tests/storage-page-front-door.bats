#!/usr/bin/env bats
# The storage page's port 80 fallback and the browser front door take turns.
setup() { ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; }

@test "storage page: fallback socket stops the front door first and leaves no ordering cycle" {
  python3 - "$ROOT" <<'PY'
import configparser, sys
from pathlib import Path
root = Path(sys.argv[1])
def unit(path):
    parser = configparser.ConfigParser()
    parser.read(root / path)
    return parser
sock = unit('mkosi/runtime/ceralive-data-diagnostic.socket')
door = unit('mkosi/runtime/button-ingress/ceralive-button-ingress.service')
assert sock['Unit']['Conflicts'].split() == ['ceralive-button-ingress.service']
# Any ordering edge makes systemd finish the front door's stop before the bind.
assert set(sock['Unit']['Before'].split()) == {'ceralive.service', 'ceralive-button-ingress.service'}
assert 'After' not in sock['Unit']
# The front door orders itself after the backend and the backend after the
# socket; the socket must not also order itself after the front door.
assert 'ceralive.service' in door['Unit']['After'].split()
assert 'ceralive-data-diagnostic.socket' not in door['Unit'].get('After', '')
assert sock['Socket']['ListenStream'] == '0.0.0.0:80'
PY
}

@test "storage page: attention yields the front door and hands back only what it stopped" {
  python3 - "$ROOT" <<'PY'
import importlib.util, os, signal, sys, tempfile
from pathlib import Path
spec = importlib.util.spec_from_file_location('attention', Path(sys.argv[1]) / 'mkosi/runtime/ceralive-attention.py')
a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(a)
active = {'ceralive.service': 'failed', 'ceralive-portal.socket': 'inactive'}
enabled = {a.FRONT_DOOR: 'enabled'}
calls = []
def control(*args):
    calls.append(args)
    if args[:2] == ('systemctl', 'is-active'):
        return active.get(args[-1], 'inactive')
    if args[:2] == ('systemctl', 'is-enabled'):
        return enabled.get(args[-1], '')
    return ''
a.command = control
FATAL = [dict(id='data-readiness')]
START_FALLBACK = ('systemctl', '--no-block', 'start', a.FALLBACK)
STOP_FALLBACK = ('systemctl', '--no-block', 'stop', a.FALLBACK)
HAND_BACK = ('systemctl', '--no-block', '--job-mode=fail', 'start', a.FRONT_DOOR)
def touched_front_door():
    return [c for c in calls if a.FRONT_DOOR in c]
with tempfile.TemporaryDirectory() as tmp:
    a.INPUT = Path(tmp) / 'input'
    a.INPUT.mkdir()
    # Normal operation never queries or starts the front door.
    a.listener([])
    assert calls == [('systemctl', 'is-active', 'ceralive.service'), ('systemctl', 'is-active', 'ceralive-portal.socket'), STOP_FALLBACK]
    # Fatal storage with the backend down: record the yield, start the fallback.
    calls.clear(); a.listener(FATAL); a.listener(FATAL)
    assert calls[-1] == START_FALLBACK and a.yielded().exists()
    assert touched_front_door() == []
    assert a.conditions(a.INPUT) == [], 'the yield marker is not a condition'
    # The backend comes back: start the front door, stop the fallback, and
    # retry the start on each pass until the front door runs.
    active['ceralive.service'] = 'active'
    calls.clear(); a.listener(FATAL)
    assert calls.count(HAND_BACK) == 1 and calls[-1] == STOP_FALLBACK
    calls.clear(); a.listener([])
    assert calls.count(HAND_BACK) == 1 and a.yielded().exists(), 'a refused start is retried'
    active[a.FRONT_DOOR] = 'active'
    calls.clear(); a.listener([])
    assert HAND_BACK not in calls and not a.yielded().exists()
    calls.clear(); a.listener([])
    assert touched_front_door() == []
    active[a.FRONT_DOOR] = 'inactive'
    # Provisioning stops and starts the front door itself: no hand-back.
    active['ceralive.service'] = 'inactive'
    a.listener(FATAL)
    active['ceralive-portal.socket'] = 'active'
    calls.clear(); a.listener(FATAL)
    assert HAND_BACK not in calls and STOP_FALLBACK in calls and not a.yielded().exists()
    # A front door that is not enabled stays down.
    active['ceralive-portal.socket'] = 'inactive'
    a.listener(FATAL)
    enabled[a.FRONT_DOOR] = 'disabled'
    calls.clear(); a.listener([])
    assert HAND_BACK not in calls and not a.yielded().exists()
    # Stopping attention while yielded gives port 80 back.
    enabled[a.FRONT_DOOR] = 'enabled'
    a.listener(FATAL)
    class Console:
        def update(self, top): pass
        def release(self): pass
    a.Console = Console
    a.probes = lambda: None
    a.conditions = lambda: FATAL
    a.render = lambda items: None
    a.apply = lambda top: None
    a.time.sleep = lambda seconds: os.kill(os.getpid(), signal.SIGTERM)
    calls.clear(); a.watch()
    assert calls.count(HAND_BACK) == 1 and calls[-1] == STOP_FALLBACK
PY
}

@test "storage page: a device-bound front door listener blocks the wildcard fallback (real kernel)" {
  if unshare -rn true 2>/dev/null; then
    netns=(unshare -rn)
  elif sudo -n unshare -n true 2>/dev/null; then
    netns=(sudo -n unshare -n)
  else
    [ "${CERALIVE_RUN_BUTTON_NETNS:-skip}" != required ] || return 1
    skip "isolated network namespaces unavailable"
  fi
  "${netns[@]}" python3 - "$ROOT" <<'PY'
import errno, importlib.util, socket, subprocess, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('ingress', Path(sys.argv[1]) / 'mkosi/runtime/button-ingress/ingress.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
subprocess.run(['ip', 'link', 'set', 'lo', 'up'], check=True)
def wildcard():
    # systemd sets SO_REUSEADDR on stream listeners.
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(('0.0.0.0', 80))
        sock.listen(8)
        return sock
    except BaseException:
        sock.close()
        raise
door = m.bound_socket(socket.AF_INET, 'lo', '127.0.0.1', 80)
try:
    wildcard().close()
    raise AssertionError('wildcard port 80 bound beside the front door')
except OSError as error:
    assert error.errno == errno.EADDRINUSE, error
door.close()
wildcard().close()
PY
}

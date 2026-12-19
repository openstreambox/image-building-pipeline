#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# pipewire-restart.bats — WirePlumber comes back after the PipeWire daemon does.
#
# wireplumber.service is BindsTo=pipewire.service. When the daemon is killed,
# systemd stops WirePlumber cleanly and restarts only the daemon, and WirePlumber's
# own Restart=on-failure never fires after a clean stop. The graph then has no
# sound device until a reboot. pipewire.service carries Upholds=wireplumber.service
# so WirePlumber is started again whenever the daemon is active.
#
# The behavioural cases run the shipped dependency and restart lines under a
# private user service manager: its own runtime directory, its own unit path and
# nothing else loaded, inside a delegated scope of the caller's user manager. The
# stubs keep the real unit names, so the directives resolve exactly as on the box;
# only ExecStart and the socket path change, and User= and the sandbox are left
# out because a user manager cannot apply them. No root, no image, no hardware.
#
# Run:  run-tests   or   bats tests/pipewire-restart.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SRC="$ROOT/mkosi/runtime/pipewire"
  MGR_SCOPE=""
  MGR_RT=""
}

teardown() {
  if [ -n "$MGR_SCOPE" ]; then
    systemctl --user kill --signal=KILL "$MGR_SCOPE" >/dev/null 2>&1 || true
    systemctl --user stop "$MGR_SCOPE" >/dev/null 2>&1 || true
    systemctl --user reset-failed "$MGR_SCOPE" >/dev/null 2>&1 || true
  fi
  # The manager leaves mode-000 placeholders under its runtime directory.
  if [ -n "${MGR_RT:-}" ] && [ -d "$MGR_RT" ]; then
    chmod -R u+rwx "$MGR_RT" 2>/dev/null || true
  fi
}

# --- static -----------------------------------------------------------------

@test "unit: pipewire.service upholds wireplumber.service, and WirePlumber stays bound to the daemon" {
  grep -qx 'Upholds=wireplumber.service' "$SRC/pipewire.service"
  grep -qx 'BindsTo=pipewire.service' "$SRC/wireplumber.service"
  grep -qx 'After=pipewire.service' "$SRC/wireplumber.service"
  # Upholds= on the session manager's side would be the wrong direction: the
  # daemon would be kept up by its client.
  run grep -E '^Upholds=' "$SRC/wireplumber.service"
  [ "$status" -ne 0 ]
}

@test "unit: a WirePlumber that cannot start gets five starts per 60 s start-limit window" {
  # Upholds= retries after every start-limit window, so the window sets the pace.
  # The behavioural case below checks the value the manager actually applies.
  grep -qx 'StartLimitIntervalSec=60' "$SRC/wireplumber.service"
  grep -qx 'StartLimitBurst=5' "$SRC/wireplumber.service"
}

@test "unit: systemd-analyze verify accepts pipewire.socket, pipewire.service and wireplumber.service" {
  command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
  local dir="$BATS_TEST_TMPDIR/verify"
  mkdir -p "$dir"
  cp "$SRC/pipewire.socket" "$dir/"
  # The binaries are not on a build host; the conditions name them too.
  sed -e 's#^ExecStart=.*#ExecStart=/bin/true#' -e '/^ConditionPathExists=/d' \
    "$SRC/pipewire.service" >"$dir/pipewire.service"
  sed -e 's#^ExecStart=.*#ExecStart=/bin/true#' -e '/^ConditionPathExists=/d' \
    "$SRC/wireplumber.service" >"$dir/wireplumber.service"
  run systemd-analyze verify --man=no \
    "$dir/pipewire.socket" "$dir/pipewire.service" "$dir/wireplumber.service"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  # verify warns, without failing, on a directive it does not know.
  [[ "$output" != *"Unknown key"* ]] || { printf '%s\n' "$output"; false; }
}

# --- behaviour under a private user manager ----------------------------------

# stub_service <shipped unit> <out> — the unit's dependency and restart lines,
# with a sleeper as the main process.
stub_service() {
  {
    printf '[Unit]\nDefaultDependencies=no\n'
    grep -E '^(After|Before|BindsTo|Requires|Requisite|Wants|PartOf|Upholds|Conflicts|StartLimitIntervalSec|StartLimitBurst)=' "$1"
    printf '[Service]\nType=simple\nExecStart=/bin/sleep infinity\n'
    grep -E '^(Restart|RestartSec)=' "$1"
  } >"$2"
}

# mgr_up [--without-upholds] — start the private manager with stubs of the
# shipped units, and wait until it answers.
mgr_up() {
  systemctl --user is-system-running >/dev/null 2>&1 \
    || [ "$(systemctl --user is-system-running 2>/dev/null)" = degraded ] \
    || skip "no user service manager"
  command -v systemd-run >/dev/null || skip "systemd-run not installed"
  local manager
  manager="$(command -v systemd 2>/dev/null || true)"
  for candidate in /usr/lib/systemd/systemd /lib/systemd/systemd; do
    [ -n "$manager" ] || { [ -x "$candidate" ] && manager="$candidate"; }
  done
  [ -n "$manager" ] || skip "no systemd binary"

  MGR_RT="$BATS_TEST_TMPDIR/rt"
  # The manager's control socket is $MGR_RT/systemd/private, and a Unix socket
  # path has 107 usable bytes. A deep TMPDIR would only show up as a timeout.
  # Count bytes, not characters: LC_ALL=C makes ${#} count bytes in a UTF-8 path.
  local sock="$MGR_RT/systemd/private" sock_bytes
  sock_bytes=$(LC_ALL=C; printf '%s' "${#sock}")
  [ "$sock_bytes" -le 107 ] \
    || skip "socket path too long ($sock_bytes > 107 bytes): set a shorter TMPDIR"
  MGR_UNITS="$BATS_TEST_TMPDIR/units"
  mkdir -p "$MGR_RT" "$MGR_UNITS"
  chmod 0700 "$MGR_RT"

  stub_service "$SRC/pipewire.service" "$MGR_UNITS/pipewire.service"
  stub_service "$SRC/wireplumber.service" "$MGR_UNITS/wireplumber.service"
  if [ "${1:-}" = --without-upholds ]; then
    sed -i '/^Upholds=/d' "$MGR_UNITS/pipewire.service"
  fi
  {
    printf '[Unit]\nDefaultDependencies=no\n[Socket]\n'
    printf 'ListenStream=%%t/pipewire-0\n'
    grep -E '^Service=' "$SRC/pipewire.socket" || true
  } >"$MGR_UNITS/pipewire.socket"
  printf '[Unit]\nDefaultDependencies=no\n' >"$MGR_UNITS/default.target"
  printf '[Unit]\nDefaultDependencies=no\nRequires=systemd-exit.service\nAfter=systemd-exit.service\n' \
    >"$MGR_UNITS/exit.target"
  printf '[Unit]\nDefaultDependencies=no\nSuccessAction=exit-force\n[Service]\nType=oneshot\nExecStart=/bin/true\n' \
    >"$MGR_UNITS/systemd-exit.service"

  MGR_SCOPE="pipewire-restart-test-$$-$BATS_TEST_NUMBER.scope"
  # The trailing-colon-free unit path makes the stubs the ONLY units it sees:
  # no globally enabled user sockets or services from the host.
  # In a subshell so the shell running the test holds no job for it.
  ( systemd-run --user --scope --quiet --collect -p Delegate=yes \
      --unit="${MGR_SCOPE%.scope}" \
      env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR="$MGR_RT" \
      SYSTEMD_UNIT_PATH="$MGR_UNITS" "$manager" --user \
      >"$BATS_TEST_TMPDIR/manager.log" 2>&1 3>&- & )

  local _
  for _ in $(seq 1 50); do
    [ -S "$MGR_RT/systemd/private" ] && pctl is-system-running >/dev/null 2>&1 && return 0
    [ "$(pctl is-system-running 2>/dev/null)" = degraded ] && return 0
    sleep 0.1
  done
  cat "$BATS_TEST_TMPDIR/manager.log"
  false
}

# pctl — systemctl against the private manager only.
pctl() {
  env -u DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR="$MGR_RT" systemctl --user "$@"
}

main_pid() { pctl show -p MainPID --value "$1"; }

# wait_new_pid <unit> <old pid> <seconds> — the unit is active again under a
# new main process.
wait_new_pid() {
  local deadline=$((SECONDS + $3)) pid
  while [ "$SECONDS" -lt "$deadline" ]; do
    pid="$(main_pid "$1")"
    if [ "$(pctl is-active "$1")" = active ] && [ "$pid" != 0 ] && [ "$pid" != "$2" ]; then
      return 0
    fi
    sleep 0.2
  done
  return 1
}

show_stack() {
  pctl status --no-pager pipewire.service wireplumber.service || true
}

start_stack() {
  pctl start pipewire.socket pipewire.service wireplumber.service
  [ "$(pctl is-active pipewire.service)" = active ]
  [ "$(pctl is-active wireplumber.service)" = active ]
  PW_PID="$(main_pid pipewire.service)"
  WP_PID="$(main_pid wireplumber.service)"
  [ "$PW_PID" -gt 0 ]
  [ "$WP_PID" -gt 0 ]
}

@test "behaviour: the daemon killed with SIGKILL comes back, and WirePlumber comes back with it" {
  mgr_up
  start_stack
  kill -KILL "$PW_PID"
  # RestartSec=2 on the daemon, plus margin.
  wait_new_pid pipewire.service "$PW_PID" 10 || { show_stack; false; }
  wait_new_pid wireplumber.service "$WP_PID" 5 || { show_stack; false; }
  [ "$(pctl show -p NRestarts --value pipewire.service)" -ge 1 ]
}

@test "behaviour: the manager applies WirePlumber's start limit as shipped" {
  mgr_up
  [ "$(pctl show -p StartLimitIntervalUSec --value wireplumber.service)" = 1min ]
  [ "$(pctl show -p StartLimitBurst --value wireplumber.service)" = 5 ]
}

@test "behaviour: WirePlumber stopped cleanly while the daemon runs is started again" {
  mgr_up
  start_stack
  # SIGTERM is a clean exit for Restart=on-failure, as BindsTo's stop is.
  kill -TERM "$WP_PID"
  wait_new_pid wireplumber.service "$WP_PID" 5 || { show_stack; false; }
  # Only WirePlumber moved.
  [ "$(main_pid pipewire.service)" = "$PW_PID" ]
}

@test "behaviour: control — without Upholds= the harness reproduces the field failure" {
  mgr_up --without-upholds
  start_stack
  kill -KILL "$PW_PID"
  wait_new_pid pipewire.service "$PW_PID" 10 || { show_stack; false; }
  # Past the point the upheld case recovers in.
  sleep 3
  [ "$(pctl is-active wireplumber.service)" = inactive ]
}

#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# clock-gated-timers.bats — persistent calendar timers are started only once
# the wall clock is usable.
#
# The Rock 5B+ RTC has no battery, so a cold boot starts at /usr/lib/clock-epoch
# (the build date). A persistent timer started then finds its stamp "in the
# future", drops it and runs its job on every boot; on a board this made
# fstrim discard ~51 GiB within 100 minutes of each boot. The timers carry a
# ConditionPathExists drop-in and ceralive-clock-gate.service starts each one
# once the clock is usable (chrony synchronised, or the boot time is past the
# build-date floor), with a daily dpkg-db-backup fallback for a box that never
# gets a usable clock (runtime/clock/).
#
# Run:  run-tests   or   bats tests/clock-gated-timers.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  CLOCK_SRC="$ROOT/mkosi/runtime/clock"
  GATE="$CLOCK_SRC/ceralive-clock-gate.sh"
  UNIT="$CLOCK_SRC/ceralive-clock-gate.service"
  DROPIN="$CLOCK_SRC/50-ceralive-clock-gate.conf"
  SERVICES="$ROOT/mkosi/customize/postinst.d/services.sh"
  FLAG_PATH=/run/ceralive/clock-gate-open
  # The image's /bin/sh is dash; run the gate with it where available.
  GATE_SH="$(command -v dash || command -v sh)"
}

teardown() {
  # Only the real-manager test sets this; never an EXIT trap, which is bats' own.
  if [ -n "${REAL_CLEANUP+x}" ]; then
    local name="${REAL_CLEANUP[0]}" udir="${REAL_CLEANUP[1]}" sdir="${REAL_CLEANUP[2]}"
    systemctl --user disable --runtime --now "$name.timer" >/dev/null 2>&1 || true
    rm -rf "$udir/$name.timer" "$udir/$name.service" "$udir/$name.timer.d" "$sdir/stamp-$name.timer"
    systemctl --user daemon-reload || true
  fi
}

# A bare `! cmd` line never fails a bats test (set -e ignores negated
# commands); a function returning non-zero does.
refute() { ! "$@"; }

# A fake /etc/systemd/system with gated timers and one ungated timer, a stamp
# directory, and stubs that log every call:
#   chronyc   synchronised once the fake uptime reaches GATE_SYNC_AT (never if unset)
#   systemctl is-enabled answers from states/<timer> (one line consumed per
#             call, then states/<timer>.final, default enabled; "ERR" = manager
#             not reachable); start fails while startfail/<unit> has lines
#             left (one consumed per call) and records whether the flag existed
#   sleep     advances the fake uptime instead of sleeping
make_gate_fixture() {
  local root="$1"
  mkdir -p "$root/bin" "$root/units" "$root/states" "$root/startfail"
  : >"$root/calls"
  printf '100.00 400.00\n' >"$root/uptime"
  local timer
  for timer in fstrim.timer e2scrub_all.timer dpkg-db-backup.timer; do
    install -D -m 0644 "$DROPIN" "$root/units/$timer.d/50-ceralive-clock-gate.conf"
  done
  mkdir -p "$root/units/ceralive-typec-recheck.timer.d"
  printf '[Timer]\nOnUnitActiveSec=10s\n' >"$root/units/ceralive-typec-recheck.timer.d/10-other.conf"

  cat >"$root/bin/chronyc" <<'SH'
#!/bin/sh
up="$(cut -d. -f1 "$GATE_ROOT/uptime")"
printf 'chronyc %s up=%s\n' "$*" "$up" >>"$GATE_ROOT/calls"
echo "try: 1, refid: 00000000, correction: 0.000000000, skew: 0.000"
[ -n "${GATE_SYNC_AT:-}" ] && [ "$up" -ge "$GATE_SYNC_AT" ]
SH
  cat >"$root/bin/systemctl" <<'SH'
#!/bin/sh
pop() { # first line of $1, removed from the file
  [ -s "$1" ] || return 1
  head -n1 "$1"; sed -i 1d "$1"
}
case "$1" in
  is-enabled)
    f="$GATE_ROOT/states/$2"
    if [ -f "$f" ]; then s="$(pop "$f")" || s="$(cat "$f.final" 2>/dev/null || echo enabled)"; else s=enabled; fi
    printf 'systemctl is-enabled %s -> %s\n' "$2" "$s" >>"$GATE_ROOT/calls"
    case "$s" in
      ERR) echo "Failed to connect to bus: No such file or directory" >&2; exit 1 ;;
      enabled|enabled-runtime|static|alias|indirect|generated|transient) echo "$s"; exit 0 ;;
      *) echo "$s"; exit 1 ;;
    esac ;;
  start)
    shift
    nb=""; [ "$1" = --no-block ] && { nb="--no-block "; shift; }
    if [ -e "$CERALIVE_CLOCK_FLAG" ]; then flag=present; else flag=absent; fi
    printf 'systemctl start %s%s flag=%s up=%s\n' "$nb" "$1" "$flag" "$(cut -d. -f1 "$GATE_ROOT/uptime")" >>"$GATE_ROOT/calls"
    if pop "$GATE_ROOT/startfail/$1" >/dev/null; then exit 1; fi
    exit 0 ;;
  *) printf 'unexpected systemctl %s\n' "$*" >>"$GATE_ROOT/calls"; exit 99 ;;
esac
SH
  cat >"$root/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep %s\n' "$1" >>"$GATE_ROOT/calls"
up="$(cut -d. -f1 "$GATE_ROOT/uptime")"
# A gate that never finishes would loop here forever: end it (our parent).
[ "$up" -lt "${GATE_MAX_UPTIME:-20000}" ] || { echo "fixture: runaway gate loop" >&2; kill -TERM "$PPID"; exit 1; }
printf '%s.00 0.00\n' "$((up + $1))" >"$GATE_ROOT/uptime"
SH
  chmod +x "$root/bin/chronyc" "$root/bin/systemctl" "$root/bin/sleep"
}

# epoch <root> cold|usable: the build-date floor (/usr/lib/clock-epoch).
#   cold   the clock was set to the floor at boot (no RTC): floor = now - uptime
#   usable the floor is a year old, so the boot time came from an RTC or a person
epoch() {
  local up; up="$(cut -d. -f1 "$1/uptime")"
  case "$2" in
    cold)   touch -d "@$(( $(date +%s) - up ))" "$1/clock-epoch" ;;
    usable) touch -d "@$(( $(date +%s) - 365 * 86400 ))" "$1/clock-epoch" ;;
  esac
}

run_gate() {
  local root="$1"
  shift
  run env "$@" \
    PATH="$root/bin:$PATH" \
    GATE_ROOT="$root" \
    CERALIVE_CHRONYC="$root/bin/chronyc" \
    CERALIVE_SYSTEMCTL="$root/bin/systemctl" \
    CERALIVE_CLOCK_FLAG="$root/run/ceralive/clock-gate-open" \
    CERALIVE_CLOCK_GATE_UNIT_DIR="$root/units" \
    CERALIVE_CLOCK_GATE_EPOCH_FILE="$root/clock-epoch" \
    CERALIVE_CLOCK_GATE_RESTORED_FLOOR="$root/restored-floor" \
    CERALIVE_CLOCK_GATE_UPTIME_FILE="$root/uptime" \
    "$GATE_SH" "$GATE"
  printf '%s\n' "$output"
  cat "$root/calls"
}

@test "clock gate: a clock past the build floor (RTC, set by hand) releases all timers without NTP" {
  local root="$BATS_TEST_TMPDIR/usable"
  make_gate_fixture "$root"
  epoch "$root" usable
  run_gate "$root"
  [ "$status" -eq 0 ]
  local timer
  for timer in fstrim.timer e2scrub_all.timer dpkg-db-backup.timer; do
    grep -Fxq "systemctl start $timer flag=present up=100" "$root/calls"
  done
  refute grep -q '^sleep' "$root/calls"
  refute grep -Fq 'ceralive-typec-recheck' "$root/calls"
  [[ "$output" == *"clock usable (clock)"* ]]
}

@test "clock gate: cold boot at the build floor waits for chrony, even with no stamps at all" {
  # A fresh slot has no stamps; stamps do not decide anything.
  local root="$BATS_TEST_TMPDIR/coldboot"
  make_gate_fixture "$root"
  epoch "$root" cold
  run_gate "$root" GATE_SYNC_AT=130 CERALIVE_CLOCK_GATE_INTERVAL=10
  [ "$status" -eq 0 ]
  awk '/^systemctl start /{split($NF, a, "="); if (a[2] + 0 < 130) bad = 1} END {exit bad}' "$root/calls"
  grep -Fxq 'systemctl start fstrim.timer flag=present up=130' "$root/calls"
  grep -Fxq 'systemctl start dpkg-db-backup.timer flag=present up=130' "$root/calls"
  [ "$(grep -c '^sleep 10$' "$root/calls")" -eq 3 ]
  grep -Fxq 'chronyc -n waitsync 1 1 up=100' "$root/calls"
  refute grep -Eq '^chronyc -n waitsync 0' "$root/calls"
  [[ "$output" != *"try: 1"* ]]
  [[ "$output" == *"clock usable (synced)"* ]]
}

@test "clock gate: a saved floor alone keeps calendar timers gated until sync" {
  local root="$BATS_TEST_TMPDIR/restored"
  make_gate_fixture "$root"
  epoch "$root" usable
  printf '%s\n' "$(( $(date +%s) - 100 ))" >"$root/restored-floor"
  run_gate "$root" GATE_SYNC_AT=130
  [ "$status" -eq 0 ]
  refute grep -Eq '^systemctl start .* up=1[012][0-9]$' "$root/calls"
  grep -Fxq 'systemctl start fstrim.timer flag=present up=130' "$root/calls"
}

@test "clock gate: a missing build floor means only chrony can release" {
  local root="$BATS_TEST_TMPDIR/noepoch"
  make_gate_fixture "$root"
  run_gate "$root" GATE_SYNC_AT=120 CERALIVE_CLOCK_GATE_INTERVAL=10
  [ "$status" -eq 0 ]
  grep -Fxq 'systemctl start fstrim.timer flag=present up=120' "$root/calls"
  refute grep -Eq '^systemctl start .* up=1[01][0-9]$' "$root/calls"
}

@test "clock gate: with no usable clock, an enabled dpkg-db-backup runs after an hour and then daily; trims wait" {
  local root="$BATS_TEST_TMPDIR/offline"
  make_gate_fixture "$root"
  epoch "$root" cold
  # NTP only after a day and a half, to end the run.
  run_gate "$root" GATE_SYNC_AT=130000 GATE_MAX_UPTIME=200000 CERALIVE_CLOCK_GATE_INTERVAL=10 CERALIVE_CLOCK_GATE_SLOW_INTERVAL=600
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start dpkg-db-backup.service' "$root/calls")" -eq 2 ]
  grep -Fxq 'systemctl start dpkg-db-backup.service flag=absent up=3600' "$root/calls"
  grep -Eq '^systemctl start dpkg-db-backup\.service flag=absent up=(89|9[0-9])[0-9]{3}$' "$root/calls"
  refute grep -Eq '^systemctl start (fstrim|e2scrub_all)\.service' "$root/calls"
  awk '/^systemctl start [a-z_-]+\.timer /{split($NF, a, "="); if (a[2] + 0 < 130000) bad = 1} END {exit bad}' "$root/calls"
  grep -Eq '^systemctl start fstrim\.timer flag=present up=13[0-9]{4}$' "$root/calls"
  [[ "$output" == *"ran dpkg-db-backup.service without its timer"* ]]
}

@test "clock gate: the fallback leaves a disabled or masked backup timer alone" {
  local root="$BATS_TEST_TMPDIR/offline-disabled"
  make_gate_fixture "$root"
  epoch "$root" cold
  echo masked >"$root/states/dpkg-db-backup.timer.final"; : >"$root/states/dpkg-db-backup.timer"
  run_gate "$root" GATE_SYNC_AT=7300 CERALIVE_CLOCK_GATE_INTERVAL=10 CERALIVE_CLOCK_GATE_SLOW_INTERVAL=60
  [ "$status" -eq 0 ]
  refute grep -Fq 'start dpkg-db-backup' "$root/calls"
  grep -Eq '^systemctl start fstrim\.timer flag=present up=73[0-9]{2}$' "$root/calls"
}

@test "clock gate: a failed fallback run is retried on the next poll, not lost" {
  local root="$BATS_TEST_TMPDIR/offline-retry"
  make_gate_fixture "$root"
  epoch "$root" cold
  printf 'x\n' >"$root/startfail/dpkg-db-backup.service"
  run_gate "$root" GATE_SYNC_AT=4000 CERALIVE_CLOCK_GATE_INTERVAL=10 CERALIVE_CLOCK_GATE_SLOW_INTERVAL=60
  [ "$status" -eq 0 ]
  grep -Fxq 'systemctl start dpkg-db-backup.service flag=absent up=3600' "$root/calls"
  grep -Fxq 'systemctl start dpkg-db-backup.service flag=absent up=3660' "$root/calls"
  [ "$(grep -c '^systemctl start dpkg-db-backup.service' "$root/calls")" -eq 2 ]
  [[ "$output" == *"dpkg-db-backup.service failed, retrying"* ]]
}

@test "clock gate: an unreachable manager is retried, not taken as disabled; disabled, masked and static stay off" {
  local root="$BATS_TEST_TMPDIR/query"
  make_gate_fixture "$root"
  epoch "$root" usable
  printf 'ERR\nERR\n' >"$root/states/fstrim.timer"
  echo disabled >"$root/states/e2scrub_all.timer.final"; : >"$root/states/e2scrub_all.timer"
  echo static >"$root/states/dpkg-db-backup.timer.final"; : >"$root/states/dpkg-db-backup.timer"
  run_gate "$root" CERALIVE_CLOCK_GATE_INTERVAL=10
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl is-enabled fstrim.timer' "$root/calls")" -eq 3 ]
  grep -Fxq 'systemctl start fstrim.timer flag=present up=120' "$root/calls"
  refute grep -Fq 'start e2scrub_all.timer' "$root/calls"
  refute grep -Fq 'start dpkg-db-backup.timer' "$root/calls"
  [[ "$output" == *"not enabled: dpkg-db-backup.timer e2scrub_all.timer"* ]]
}

@test "clock gate: a start that fails for a while is retried until it succeeds" {
  local root="$BATS_TEST_TMPDIR/transient"
  make_gate_fixture "$root"
  epoch "$root" usable
  printf 'x\nx\n' >"$root/startfail/fstrim.timer"
  run_gate "$root" CERALIVE_CLOCK_GATE_INTERVAL=10
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start fstrim.timer' "$root/calls")" -eq 3 ]
  grep -Fxq 'systemctl start fstrim.timer flag=present up=120' "$root/calls"
}

@test "clock gate: a timer that keeps failing is given up after the budget (exit 2), the rest still start" {
  local root="$BATS_TEST_TMPDIR/budget"
  make_gate_fixture "$root"
  epoch "$root" usable
  yes x | head -n 100 >"$root/startfail/e2scrub_all.timer"
  run_gate "$root" CERALIVE_CLOCK_GATE_INTERVAL=10 CERALIVE_CLOCK_GATE_START_BUDGET=60
  [ "$status" -eq 2 ]
  grep -Fxq 'systemctl start fstrim.timer flag=present up=100' "$root/calls"
  grep -Fxq 'systemctl start dpkg-db-backup.timer flag=present up=100' "$root/calls"
  [ "$(grep -c '^systemctl start e2scrub_all.timer' "$root/calls")" -eq 7 ]
  [[ "$output" == *"gave up after 60s on: e2scrub_all.timer"* ]]
  grep -Fxq 'RestartPreventExitStatus=2' "$UNIT"
}

@test "clock gate: a flag that cannot be written exits 1 (retried), before any timer starts" {
  local root="$BATS_TEST_TMPDIR/flagfail"
  make_gate_fixture "$root"
  mkdir -p "$root/run/ceralive"
  # A dangling symlink whose target directory is missing: in dash a
  # redirection onto it would exit 2, the code reserved for start errors.
  ln -s "$root/missing-dir/flag" "$root/run/ceralive/clock-gate-open"
  run_gate "$root" GATE_SYNC_AT=0
  [ "$status" -eq 1 ]
  refute grep -q '^systemctl start' "$root/calls"
  [[ "$output" == *"timers stay held"* ]]
  grep -Fxq 'Restart=on-failure' "$UNIT"
}

@test "clock gate: with no gated timers installed it starts nothing and writes no flag" {
  local root="$BATS_TEST_TMPDIR/empty"
  make_gate_fixture "$root"
  rm -rf "$root"/units/*.timer.d
  run_gate "$root"
  [ "$status" -eq 0 ]
  [ ! -e "$root/run/ceralive/clock-gate-open" ]
  refute grep -q '^systemctl' "$root/calls"
}

@test "clock gate: drop-in, script and unit agree on the flag and the drop-in name" {
  [ "$(grep -Ev '^(#|$)' "$DROPIN")" = "[Unit]
ConditionPathExists=$FLAG_PATH" ]
  grep -Fq "CERALIVE_CLOCK_FLAG:-$FLAG_PATH}" "$GATE"
  grep -Fq "DROPIN=$(basename "$DROPIN")" "$GATE"
  grep -Fq "$FLAG_PATH" "$UNIT"
}

@test "clock gate unit: runs in the background and never becomes a boot gate" {
  # exec, not oneshot: no start job waits on the clock, so is-system-running
  # does not sit in "starting" until the clock is usable.
  grep -Fxq 'Type=exec' "$UNIT"
  refute grep -Eq '^Type=oneshot' "$UNIT"
  refute grep -Eq '^(Before|WantedBy|RequiredBy)=.*time-sync\.target' "$UNIT"
  refute grep -Eq '^Before=' "$UNIT"
  grep -Fxq 'WantedBy=multi-user.target' "$UNIT"
  grep -Fxq 'ExecStart=/usr/libexec/ceralive/ceralive-clock-gate' "$UNIT"
}

@test "clock gate units parse under systemd-analyze verify" {
  command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
  local dir="$BATS_TEST_TMPDIR/verify"
  mkdir -p "$dir/fstrim.timer.d"
  printf '[Unit]\nDescription=Discard unused filesystem blocks once a week\n[Timer]\nOnCalendar=weekly\nAccuracySec=1h\nPersistent=true\nRandomizedDelaySec=100min\n[Install]\nWantedBy=timers.target\n' >"$dir/fstrim.timer"
  printf '[Unit]\nDescription=fstrim\n[Service]\nType=oneshot\nExecStart=/bin/true\n' >"$dir/fstrim.service"
  cp "$DROPIN" "$dir/fstrim.timer.d/50-ceralive-clock-gate.conf"
  sed 's#^ExecStart=.*#ExecStart=/bin/true#' "$UNIT" >"$dir/ceralive-clock-gate.service"
  run systemd-analyze verify --man=no "$dir/fstrim.timer" "$dir/ceralive-clock-gate.service"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [[ "$output" != *"Unknown"* ]]
}

# Real systemd: the user manager runs the same timer code as PID 1. A test
# timer with the drop-in (pointing at a test flag) is skipped on start, then
# the gate starts it: with a recent stamp it keeps its weekly schedule, with a
# stamp a week old it catches up at once.
user_manager_ok() {
  command -v systemctl >/dev/null || return 1
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] || return 1
  local state
  state="$(systemctl --user is-system-running 2>/dev/null)"
  case "$state" in running|degraded) return 0 ;; *) return 1 ;; esac
}

@test "clock gate against a real systemd manager: skip at start, release, keep a recent stamp, catch up an old one" {
  user_manager_ok || skip "no systemd user manager"
  local name="clockgate-test-$$-$RANDOM"
  local udir="$XDG_RUNTIME_DIR/systemd/user"
  local sdir="${XDG_DATA_HOME:-$HOME/.local/share}/systemd/timers"
  local work="$BATS_TEST_TMPDIR/real"
  mkdir -p "$udir/$name.timer.d" "$sdir" "$work/bin" "$work/units/$name.timer.d"
  REAL_CLEANUP=("$name" "$udir" "$sdir")

  printf '[Unit]\nDescription=clock gate test\n[Timer]\nOnCalendar=weekly\nPersistent=true\nRandomizedDelaySec=0\nAccuracySec=1s\n[Install]\nWantedBy=timers.target\n' >"$udir/$name.timer"
  printf '[Service]\nType=oneshot\nExecStart=/bin/sh -c "echo ran >>%s/ran"\n' "$work" >"$udir/$name.service"
  sed "s#^ConditionPathExists=.*#ConditionPathExists=$work/flag#" "$DROPIN" >"$udir/$name.timer.d/50-ceralive-clock-gate.conf"
  cp "$udir/$name.timer.d/50-ceralive-clock-gate.conf" "$work/units/$name.timer.d/"
  printf '#!/bin/sh\nexec systemctl --user "$@"\n' >"$work/bin/systemctl"
  printf '#!/bin/sh\nexit 1\n' >"$work/bin/chronyc"
  chmod +x "$work/bin/systemctl" "$work/bin/chronyc"
  # The host clock is real: a build floor a year back.
  touch -d '-365 days' "$work/clock-epoch"
  systemctl --user daemon-reload
  systemctl --user enable --runtime "$name.timer" >/dev/null 2>&1

  gate() {
    env CERALIVE_CHRONYC="$work/bin/chronyc" CERALIVE_SYSTEMCTL="$work/bin/systemctl" \
      CERALIVE_CLOCK_FLAG="$work/flag" CERALIVE_CLOCK_GATE_UNIT_DIR="$work/units" \
      CERALIVE_CLOCK_GATE_EPOCH_FILE="$work/clock-epoch" "$GATE_SH" "$GATE"
  }

  # 1. Recent stamp: skipped at start, then released with its weekly schedule.
  touch -d '-1 hour' "$sdir/stamp-$name.timer"
  systemctl --user start "$name.timer"
  [ "$(systemctl --user show -p ActiveState --value "$name.timer")" = inactive ]
  run gate
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"started: $name.timer"* ]]
  [ "$(systemctl --user show -p ActiveState --value "$name.timer")" = active ]
  local next now
  next="$(systemctl --user show -p NextElapseUSecRealtime --value "$name.timer")"
  now="$(date +%s)"
  [ "$(( $(date -d "$next" +%s) - now ))" -gt 3600 ] || [ "$(date -d "$next" +%u)" = 1 ]
  sleep 2
  [ ! -e "$work/ran" ]

  # 2. Stamp eight days old: released and run at once (persistent catch-up).
  systemctl --user stop "$name.timer"
  rm -f "$work/flag"
  touch -d '-8 days' "$sdir/stamp-$name.timer"
  systemctl --user start "$name.timer"
  [ "$(systemctl --user show -p ActiveState --value "$name.timer")" = inactive ]
  run gate
  [ "$status" -eq 0 ]
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -e "$work/ran" ] && break; sleep 0.5; done
  [ "$(cat "$work/ran")" = ran ]
}

@test "clock gate installer: script, unit and one drop-in per listed timer; unit enabled" {
  local install_root="$BATS_TEST_TMPDIR/install"
  run env CERALIVE_RUNTIME_SRC="$ROOT/mkosi/runtime" \
    CERALIVE_CLOCK_GATE_UNIT_DIR="$install_root/units" \
    CERALIVE_CLOCK_GATE_HELPER_DIR="$install_root/helpers" \
    TEST_ENABLE_LOG="$install_root/enabled" bash -c '
      source "$1/mkosi/customize/postinst-lib.sh"
      enable_service() { printf "%s\n" "$1" >>"$TEST_ENABLE_LOG"; }
      setup_clock_gated_timers
    ' _ "$ROOT"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  cmp "$GATE" "$install_root/helpers/ceralive-clock-gate"
  [ -x "$install_root/helpers/ceralive-clock-gate" ]
  cmp "$UNIT" "$install_root/units/ceralive-clock-gate.service"
  [ "$(cat "$install_root/enabled")" = ceralive-clock-gate.service ]
  local timer
  for timer in fstrim.timer e2scrub_all.timer dpkg-db-backup.timer apt-daily.timer \
    apt-daily-upgrade.timer cert-rotation-expiry.timer; do
    cmp "$DROPIN" "$install_root/units/$timer.d/50-ceralive-clock-gate.conf"
  done
  [ "$(find "$install_root/units" -name 50-ceralive-clock-gate.conf | wc -l)" -eq 6 ]
}

@test "clock gate installer: a missing source fails the build before installing anything" {
  local src="$BATS_TEST_TMPDIR/runtime" install_root="$BATS_TEST_TMPDIR/install-missing"
  mkdir -p "$src/clock"
  cp "$GATE" "$UNIT" "$src/clock/"
  run env CERALIVE_RUNTIME_SRC="$src" \
    CERALIVE_CLOCK_GATE_UNIT_DIR="$install_root/units" \
    CERALIVE_CLOCK_GATE_HELPER_DIR="$install_root/helpers" bash -c '
      source "$1/mkosi/customize/postinst-lib.sh"
      enable_service() { :; }
      setup_clock_gated_timers
    ' _ "$ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"50-ceralive-clock-gate.conf"* ]]
  [ ! -e "$install_root" ]
}

@test "clock gate installer: wired into configure_services" {
  run bash -c "sed -n '/^configure_services() {/,/^}/p' '$SERVICES'"
  [[ "$output" == *"  setup_clock_gated_timers"* ]]
}

@test "clock gate script passes shellcheck as POSIX sh" {
  command -v shellcheck >/dev/null || skip "shellcheck not installed"
  shellcheck -s sh "$GATE"
}

install_floor() {
  CERALIVE_RUNTIME_SRC="$ROOT/mkosi/runtime" \
  CERALIVE_CLOCK_GATE_UNIT_DIR="$BATS_TEST_TMPDIR/etc/systemd/system" \
  CERALIVE_CLOCK_GATE_HELPER_DIR="$BATS_TEST_TMPDIR/usr/libexec/ceralive" \
    bash -e -c '
      source "$1/mkosi/customize/postinst-lib.sh"
      test_root="$2"
      enable_service() { systemctl --root="$test_root" --no-reload --quiet enable "$1"; }
      setup_clock_floor
    ' _ "$ROOT" "$BATS_TEST_TMPDIR"
}

floor_stamp() {
  printf '%s\n' "$1" >"$BATS_TEST_TMPDIR/stamp"
  chmod 0600 "$BATS_TEST_TMPDIR/stamp"
  touch -d "@${2:-$1}" "$BATS_TEST_TMPDIR/stamp"
}

run_floor() {
  run python3 -c '
import errno
import os
import runpy
from pathlib import Path
import stat
import sys
from types import SimpleNamespace
from unittest.mock import Mock, patch

root = Path(sys.argv[1])
unit = root / "etc/systemd/system" / sys.argv[2]
command = next(line for line in unit.read_text().splitlines() if line.startswith(sys.argv[3] + "="))
helper, action = command.split("=", 1)[1].split()
assert helper == "/usr/libexec/ceralive/ceralive-clock-floor"
callback = runpy.run_path(root / helper.lstrip("/"))[action]
now = int(sys.argv[4]) * 10**9
tracking = sys.argv[5]
clock_samples = [now, now] if len(sys.argv) == 6 else [now, int(sys.argv[6]) * 10**9]
fault = os.environ.get("FLOOR_TEST_FAULT")
if fault == "preempt":
    clock_samples[-1] += 999_000_000  # The last read is 1 ms below the floor.
wall_at_set = clock_samples[-1] + (4 * 10**9 if fault in ("preempt", "ffi-delay") else 0)
writes = []
calls = []
real_open, real_fstat, real_fsync = os.open, os.fstat, os.fsync
real_replace = os.replace
fail_directory = fault in ("sync-directory", "rollback-rename")
durable_marker = None
paths = {name: root / path for name, path in (
    ("BUILD_EPOCH", "epoch"), ("FLOOR", "stamp"), ("RESTORED", "restored"), ("SAVE_LOCK", "lock"))}

def open_file(path, *args, **kwargs):
    if path == paths["FLOOR"] and fault == "read":
        raise OSError(errno.EIO, "stamp read failed")
    return real_open(path, *args, **kwargs)

def file_stat(fd):
    info = real_fstat(fd)
    if fault == "owner":
        return SimpleNamespace(st_mode=info.st_mode, st_uid=os.geteuid() + 1,
                               st_mtime_ns=info.st_mtime_ns)
    return info

def sync_file(fd):
    global fail_directory, durable_marker
    directory = stat.S_ISDIR(real_fstat(fd).st_mode)
    after_replace = directory and not (root / "stamp.new").exists()
    before_replace = directory and not after_replace
    if ((after_replace and fail_directory) or (before_replace and fault == "sync-marker")
            or (not directory and fault == "sync-file")):
        fail_directory = False
        raise OSError(errno.EIO, "sync failed")
    real_fsync(fd)
    if directory and fault == "power-cut-after-save":
        marker = root / "stamp.previous"
        durable_marker = (marker.read_bytes(), marker.stat().st_mtime_ns) if marker.exists() else None

def replace_file(source, destination):
    if Path(source) == root / "stamp.previous" and fault == "rollback-rename":
        raise OSError(errno.EIO, "rollback rename failed")
    return real_replace(source, destination)

def increment_clock(data):
    adjustment = data._obj
    assert adjustment.modes == 0x2100
    assert 0 <= adjustment.time.tv_usec < 10**9
    writes.append(wall_at_set + adjustment.time.tv_sec * 10**9 + adjustment.time.tv_usec)
    return 5  # TIME_ERROR (unsynchronized) is a successful adjustment.

def load_libc(*args, **kwargs):
    if fault == "ffi-delay":
        clock_samples[-1] = wall_at_set
    return Mock(adjtimex=increment_clock)

def chrony_output(argv, **kwargs):
    calls.append(" ".join(argv))
    if argv[-1] == "tracking":
        return tracking
    if argv[-1] == "sources":
        selected = "^,*,192.0.2.1,2,6,377,2,0.010,0.010,0.025"
        agreeing = "^,+,192.0.2.2,2,6,377,2,-0.020,-0.020,0.025"
        return selected if fault == "single-source" else f"{selected}\n{agreeing}"
    assert "-m" in argv
    lines = []
    for command in argv[argv.index("-m") + 1:]:
        report, address = command.split()
        second = address == "192.0.2.2"
        if report == "sourcename":
            lines.append("other.example" if second and fault != "same-pool" else "pool.example")
        else:
            assert report == "ntpdata"
            remote_id = "C0000202" if second else "C0000201"
            upstream = "CB007102" if second and fault != "same-server" else "CB007101"
            lines.append(f"{address},{remote_id},123,198.51.100.1,C6336401,Normal,4,Server,"
                         f"2,6,64,-24,0.000000060,0.010,0.025,{upstream},,1700999990.0,"
                         "0.010,0.020,0.025,0,0,111,111,1111,0,0,K,K,16,16,16,16,0,0,0,0")
    return "\n".join(lines)

with patch.dict(callback.__globals__, paths), \
     patch("os.open", side_effect=open_file), \
     patch("os.fstat", side_effect=file_stat), \
     patch("os.fsync", side_effect=sync_file), \
     patch("os.replace", side_effect=replace_file), \
     patch("time.monotonic_ns", return_value=0), \
     patch("time.time_ns", side_effect=clock_samples), \
     patch("time.clock_settime_ns", side_effect=lambda clock, value: writes.append(value)), \
     patch("ctypes.CDLL", side_effect=load_libc), \
     patch("subprocess.check_output", side_effect=chrony_output):
    callback()
if fault == "power-cut-after-save" and durable_marker is not None:
    # Replay the marker state from the last successful directory fsync.
    # The committed primary inode was already synced before replacement.
    payload, timestamp = durable_marker
    marker = root / "stamp.previous"
    marker.write_bytes(payload)
    marker.chmod(0o600)
    os.utime(marker, ns=(timestamp, timestamp))
if writes:
    if writes[0] < wall_at_set:
        print("backwards")
    print(writes[0] // 10**9)
for call in calls:
    print(call)
' "$BATS_TEST_TMPDIR" "$@"
}

@test "clock floor: the installed boot and shutdown units are enabled and correctly ordered" {
  install_floor
  local units="$BATS_TEST_TMPDIR/etc/systemd/system"
  local restore="$units/ceralive-clock-floor.service"
  [ -x "$BATS_TEST_TMPDIR/usr/libexec/ceralive/ceralive-clock-floor" ]
  [ ! -L "$units/systemd-journald.service.wants/ceralive-clock-floor.service" ]
  [ -L "$units/sysinit.target.wants/ceralive-clock-floor.service" ]
  grep -Fxq 'DefaultDependencies=no' "$restore"
  grep -Eq '^Before=(.* )?systemd-journald\.service( |$)' "$restore"
  grep -Fxq 'Type=oneshot' "$restore"
  grep -Fxq 'RemainAfterExit=yes' "$restore"
  refute grep -Eq '^(RequiresMountsFor|After|Requires|ConditionPathExists)=' "$restore"
  [ -L "$units/multi-user.target.wants/ceralive-clock-floor-shutdown.service" ]
  grep -Fxq 'RemainAfterExit=yes' "$units/ceralive-clock-floor-shutdown.service"
  grep -Fxq 'After=chrony.service chronyd-restricted.service systemd-remount-fs.service' \
    "$units/ceralive-clock-floor-shutdown.service"
  [ -L "$units/timers.target.wants/ceralive-clock-floor-save.timer" ]
  grep -Fxq 'OnBootSec=1min' "$units/ceralive-clock-floor-save.timer"
  grep -Fxq 'OnUnitActiveSec=15min' "$units/ceralive-clock-floor-save.timer"
  [[ "$(sed -n '/^configure_services() {/,/^}/p' "$SERVICES")" == *"  setup_clock_floor"* ]]
}

@test "clock floor: boot and timer start and stop have explicit short timeouts" {
  install_floor
  local units="$BATS_TEST_TMPDIR/etc/systemd/system"
  grep -Fxq 'TimeoutStartSec=4s' "$units/ceralive-clock-floor.service"
  grep -Fxq 'TimeoutStopSec=1s' "$units/ceralive-clock-floor.service"
  grep -Fxq 'TimeoutStartSec=5s' "$units/ceralive-clock-floor-save.service"
  grep -Fxq 'TimeoutStopSec=5s' "$units/ceralive-clock-floor-save.service"
  local unit
  for unit in ceralive-clock-floor.service ceralive-clock-floor-save.service; do
    grep -Fxq 'TimeoutStartFailureMode=kill' "$units/$unit"
  done
  grep -Fxq 'TimeoutStopFailureMode=kill' "$units/ceralive-clock-floor-shutdown.service"
}

@test "clock floor: restore advances an older clock and records the applied floor" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1701000000 ]
  [ "$(cat "$BATS_TEST_TMPDIR/restored")" = 1701000000 ]
}

@test "clock floor: restore rejects pre-build, far-future, mismatched and malformed stamps" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  for value in 1699999999 2000000000; do
    floor_stamp "$value"
    run_floor ceralive-clock-floor.service ExecStart 1 ''
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  floor_stamp 1701000000 1702000000
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  floor_stamp 1701000000
  printf 'extra\n' >>"$BATS_TEST_TMPDIR/stamp"
  touch -d @1701000000 "$BATS_TEST_TMPDIR/stamp"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  floor_stamp 1701000000
  mv "$BATS_TEST_TMPDIR/stamp" "$BATS_TEST_TMPDIR/other-stamp"
  ln -s other-stamp "$BATS_TEST_TMPDIR/stamp"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: restore leaves equal and newer clocks alone, including one that advances during restore" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  for current in 1701000000 1701000001; do
    run_floor ceralive-clock-floor.service ExecStart "$current" ''
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  run_floor ceralive-clock-floor.service ExecStart 1700999999 '' 1701000000
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: a one millisecond gap requires no step even if the process is preempted" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  FLOOR_TEST_FAULT=preempt run_floor ceralive-clock-floor.service ExecStart 1700999999 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: catch-up during libc setup cancels a stale correction" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  FLOOR_TEST_FAULT=ffi-delay run_floor ceralive-clock-floor.service ExecStart 1700999997 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: a missing build epoch leaves boot on its existing clock" {
  install_floor
  floor_stamp 1701000000
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: a transient stamp I/O error completes the restore without moving the clock" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  FLOOR_TEST_FAULT=read run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: restore ignores writable and foreign-owned stamps" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701000000
  chmod 0660 "$BATS_TEST_TMPDIR/stamp"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  chmod 0600 "$BATS_TEST_TMPDIR/stamp"
  FLOOR_TEST_FAULT=owner run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$BATS_TEST_TMPDIR/restored" ]
}

@test "clock floor: clean shutdown saves a conservative synchronized stamp for the next boot" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  run_floor ceralive-clock-floor-shutdown.service ExecStop 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [[ "$output" == *'chronyc -n -c -h /run/chrony/chronyd.sock tracking'* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  [ "$(stat -c '%Y %a' "$BATS_TEST_TMPDIR/stamp")" = '1700999998 600' ]
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1700999998 ]
}

@test "clock floor: a fresh but year-ahead chrony sample cannot poison the next boot" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1732535990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  run_floor ceralive-clock-floor-save.service ExecStart 1732536000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
}

@test "clock floor: a synchronized save replaces a higher checkpoint after a backward step" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1701800000
  grep -Fxq 'makestep 1 3' "$ROOT/mkosi/customize/ceralive-ntp.conf"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1701800000 ]

  # The wall clock and both sources agree at the lower time after chrony steps.
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  [ "$(stat -c %Y "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1700999998 ]
}

@test "clock floor: restore rejects an internally consistent checkpoint just beyond 180 days" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp "$((1700000000 + 180 * 86400 + 1))"
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "clock floor: one selected network time source cannot overwrite a good stamp" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  FLOOR_TEST_FAULT=single-source run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
}

@test "clock floor: two addresses from one configured pool or server cannot corroborate" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  local fault
  for fault in same-server same-pool; do
    FLOOR_TEST_FAULT="$fault" run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
  done
}

@test "clock floor: a file or directory sync failure preserves the previous checkpoint" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  local fault
  for fault in sync-file sync-directory; do
    FLOOR_TEST_FAULT="$fault" run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
    [ "$status" -ne 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
    [ "$(stat -c %Y "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
    [ ! -e "$BATS_TEST_TMPDIR/stamp.new" ]
  done
}

@test "clock floor: a directory sync failure leaves the first checkpoint unpublished" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  FLOOR_TEST_FAULT=sync-directory run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/stamp" ]
  [ ! -e "$BATS_TEST_TMPDIR/stamp.new" ]
}

@test "clock floor: failed rollback keeps the committed checkpoint through restore and retry" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  FLOOR_TEST_FAULT=rollback-rename run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp.previous")" = 1700800000 ]

  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1700800000 ]

  FLOOR_TEST_FAULT=sync-file run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp.previous")" = 1700800000 ]
  FLOOR_TEST_FAULT=sync-marker run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp.previous")" = 1700800000 ]
  run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  [ ! -e "$BATS_TEST_TMPDIR/stamp.previous" ]
}

@test "clock floor: a successful save replaces an interrupted staging file" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  printf 'partial\n' >"$BATS_TEST_TMPDIR/stamp.new"
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
  [ ! -e "$BATS_TEST_TMPDIR/stamp.new" ]
}

@test "clock floor: a power cut after a successful save cannot resurrect the previous checkpoint marker" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  FLOOR_TEST_FAULT=power-cut-after-save run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1700999998 ]
}

@test "clock floor: a power cut after the first successful save cannot resurrect the empty marker" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  FLOOR_TEST_FAULT=power-cut-after-save run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  run_floor ceralive-clock-floor.service ExecStart 1700000010 ''
  [ "$status" -eq 0 ]
  [ "$output" = 1700999998 ]
}

@test "clock floor: slot mirroring preserves slot-local checkpoints and excludes staging" {
  local source="$BATS_TEST_TMPDIR/source" target="$BATS_TEST_TMPDIR/target"
  mkdir -p "$source/var/lib" "$target/var/lib"
  printf 'source\n' >"$source/var/lib/ceralive-clock-floor"
  printf 'target\n' >"$target/var/lib/ceralive-clock-floor"
  touch "$source/var/lib/ceralive-clock-floor.new" "$source/var/lib/ceralive-clock-floor.previous" \
    "$source/var/lib/.ceralive-clock-floor.abcd" "$source/var/lib/mirrored"
  rsync -a --checksum --delete --exclude-from="$ROOT/mkosi/runtime/ceralive-slot-sync.exclude" "$source/" "$target/"
  [ "$(cat "$target/var/lib/ceralive-clock-floor")" = target ]
  [ ! -e "$target/var/lib/ceralive-clock-floor.new" ]
  [ ! -e "$target/var/lib/ceralive-clock-floor.previous" ]
  [ ! -e "$target/var/lib/.ceralive-clock-floor.abcd" ]
  [ -f "$target/var/lib/mirrored" ]
}

@test "clock floor: periodic and shutdown writes require a fresh, synchronized, low-error sample" {
  install_floor
  touch -d @1700000000 "$BATS_TEST_TMPDIR/epoch"
  floor_stamp 1700800000
  local tracking='C0000201,192.0.2.1,2,1700999990.0,0.010,0,0,0,0,0,0.020,0.010,16.0,Normal'
  for unusable in '' "${tracking%Normal}Not synchronised" "${tracking/1700999990/1700900000}" \
      "${tracking/,0.010,0,/,2.010,0,}"; do
    run_floor ceralive-clock-floor-shutdown.service ExecStop 1701000000 "$unusable"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
  done
  run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking" 1701000010
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700800000 ]
  run_floor ceralive-clock-floor-save.service ExecStart 1701000000 "$tracking"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/stamp")" = 1700999998 ]
}

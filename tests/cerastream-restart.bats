#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# cerastream-restart.bats — an engine that could not start for a while comes back.
#
# The cerastream package ships Restart=on-failure, RestartSec=5 and a start limit
# of five in 60 s. An engine that dies during its own start is `failed` for good
# after about 25 s, and nothing on the device starts it again.
# setup_cerastream_restart (postinst.d/services.sh) bakes a drop-in that removes
# the limit.
#
# The behavioural cases run the shipped drop-in beside a stub of the packaged
# unit in the caller's user manager, under a name of their own. Only the main
# process and the pause between two starts are changed. No root, no image, no
# hardware.
#
# Run:  run-tests   or   bats tests/cerastream-restart.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  RUNTIME="$ROOT/mkosi/runtime"
  SRC="$RUNTIME/ceralive-cerastream-restart.dropin.conf"
  POSTINST_ENTRY="$ROOT/mkosi/customize/postinst-lib.sh"
  UNIT_NAME=""
}

teardown() {
  if [ -n "$UNIT_NAME" ]; then
    systemctl --user stop "$UNIT_NAME" >/dev/null 2>&1 || true
    systemctl --user reset-failed "$UNIT_NAME" >/dev/null 2>&1 || true
    rm -rf "${XDG_RUNTIME_DIR:?}/systemd/user/$UNIT_NAME" \
      "${XDG_RUNTIME_DIR:?}/systemd/user/$UNIT_NAME.d"
    systemctl --user daemon-reload || true
  fi
}

# --- installer ---------------------------------------------------------------

@test "cerastream restart: the installer bakes the drop-in for cerastream.service" {
  local dir="$BATS_TEST_TMPDIR/cerastream.service.d"
  run env CERALIVE_RUNTIME_SRC="$RUNTIME" CERASTREAM_RESTART_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_cerastream_restart"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$dir/50-ceralive-restart.conf")" = 644 ]
  cmp "$SRC" "$dir/50-ceralive-restart.conf"
  # Without an override it is a drop-in of the engine's own unit.
  grep -qF 'CERASTREAM_RESTART_DROPIN_DIR:-/etc/systemd/system/cerastream.service.d}' \
    "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "cerastream restart: missing runtime source FAILS the build (no drop-in)" {
  local dir="$BATS_TEST_TMPDIR/cerastream-fail.d"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" CERASTREAM_RESTART_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_cerastream_restart"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cerastream-restart source not found"* ]]
  [ ! -e "$dir/50-ceralive-restart.conf" ]
}

@test "cerastream restart: the runtime executor calls setup_cerastream_restart" {
  grep -Eq '^[[:space:]]*setup_cerastream_restart([[:space:]]|$)' \
    "$ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

@test "cerastream restart: the drop-in changes the start limit and nothing else" {
  run grep -vE '^(#.*)?$' "$SRC"
  [ "$status" -eq 0 ]
  [ "$output" = $'[Unit]\nStartLimitIntervalSec=0' ]
}

# --- behaviour under the user manager ----------------------------------------

# engine_up [--without-dropin] — the packaged restart lines, an engine that dies
# in its own start while $CAUSE exists, and 200 ms instead of 5 s between two
# starts. Waits for the sixth start, which is the one the package refuses.
engine_up() {
  local udir state
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] || skip "no systemd user manager"
  state="$(systemctl --user is-system-running 2>/dev/null || true)"
  [ "$state" = running ] || [ "$state" = degraded ] || skip "no systemd user manager"
  UNIT_NAME="cerastream-restart-test-$$-$BATS_TEST_NUMBER.service"
  CAUSE="$BATS_TEST_TMPDIR/cause"
  STARTS="$BATS_TEST_TMPDIR/starts"
  : >"$CAUSE"
  : >"$STARTS"
  udir="$XDG_RUNTIME_DIR/systemd/user"
  mkdir -p "$udir/$UNIT_NAME.d"
  cat >"$udir/$UNIT_NAME" <<UNIT
[Unit]
StartLimitIntervalSec=60
StartLimitBurst=5
[Service]
Type=simple
ExecStart=/bin/sh -c 'echo start >>$STARTS; [ ! -e $CAUSE ] || exit 1; exec sleep infinity'
Restart=on-failure
RestartSec=200ms
UNIT
  [ "${1:-}" = --without-dropin ] || cp "$SRC" "$udir/$UNIT_NAME.d/50-ceralive-restart.conf"
  systemctl --user daemon-reload
  systemctl --user start "$UNIT_NAME" || true
}

starts() { wc -l <"$STARTS"; }

@test "behaviour: with the drop-in the engine keeps trying and runs once the cause is gone" {
  engine_up
  local deadline=$((SECONDS + 20))
  while [ "$(starts)" -lt 8 ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
  [ "$(starts)" -ge 8 ] || { systemctl --user status --no-pager "$UNIT_NAME"; false; }
  rm "$CAUSE"
  deadline=$((SECONDS + 10))
  until systemctl --user is-active --quiet "$UNIT_NAME" \
    && [ "$(systemctl --user show -p SubState --value "$UNIT_NAME")" = running ] \
    || [ "$SECONDS" -ge "$deadline" ]; do sleep 0.1; done
  sleep 1
  [ "$(systemctl --user is-active "$UNIT_NAME")" = active ]
  # A deliberate stop still stops it.
  systemctl --user stop "$UNIT_NAME"
  sleep 1
  [ "$(systemctl --user is-active "$UNIT_NAME")" = inactive ]
}

@test "behaviour: control — with the packaged limit alone the engine stays down after the cause is gone" {
  engine_up --without-dropin
  local deadline=$((SECONDS + 20))
  until [ "$(systemctl --user is-active "$UNIT_NAME")" = failed ] \
    || [ "$SECONDS" -ge "$deadline" ]; do sleep 0.1; done
  [ "$(systemctl --user is-active "$UNIT_NAME")" = failed ]
  [ "$(starts)" -eq 5 ]
  rm "$CAUSE"
  sleep 3
  [ "$(systemctl --user is-active "$UNIT_NAME")" = failed ]
  [ "$(starts)" -eq 5 ]
}

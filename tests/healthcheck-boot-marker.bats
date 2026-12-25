#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export CERALIVE_HEALTHCHECK_ASSESSMENT="$BATS_TEST_TMPDIR/health-assessment"
  export CERALIVE_HEALTHCHECK_CONF="$BATS_TEST_TMPDIR/update.conf"
  export CERALIVE_HEALTHCHECK_MARKER="$BATS_TEST_TMPDIR/.slot-marked-good"
  export CERALIVE_HEALTHCHECK_BOOT_ID_FILE="$BATS_TEST_TMPDIR/boot_id"
  export CERALIVE_BOOT_STATE_FILE="$BATS_TEST_TMPDIR/boot_state.txt"
  export TEST_STATE_HELPER="$ROOT/mkosi/platform/boot/ceralive-boot-state.sh"
  export TEST_SLOT=B
  export TEST_CALLS="$BATS_TEST_TMPDIR/calls"
  export RAUC_BIN="$BATS_TEST_TMPDIR/rauc"
  export SYSTEMCTL_BIN="$BATS_TEST_TMPDIR/systemctl"
  export CERASTREAM_BIN="$BATS_TEST_TMPDIR/encoder"
  export SRTLA_SEND_BIN="$BATS_TEST_TMPDIR/sender"
  export CURL_BIN=true
  export DPKG_BIN="$BATS_TEST_TMPDIR/dpkg"
  export CERALIVE_DPKG_STATUS_FILE="$BATS_TEST_TMPDIR/status"
  export CERALIVE_DPKG_UPDATES_DIR="$BATS_TEST_TMPDIR/updates"
  export CERALIVE_DPKG_RECOVERED="$BATS_TEST_TMPDIR/dpkg-recovered"
  export CERALIVE_PARTLABEL_FAILURE="$BATS_TEST_TMPDIR/partlabel-guard.failed"
  export CERALIVE_HEALTHY_STATE_FILE="$BATS_TEST_TMPDIR/healthy-state.json"
  export CERALIVE_OS_RELEASE_FILE="$BATS_TEST_TMPDIR/os-release"
  export CERALIVE_HEALTHCHECK_CMDLINE_FILE="$BATS_TEST_TMPDIR/cmdline"
  export CERALIVE_DEBUG_MARKER="$BATS_TEST_TMPDIR/debug-image"
  export CERALIVE_FORCE_HEALTHCHECK_FAIL="$BATS_TEST_TMPDIR/force-healthcheck-fail"
  printf 'BUILD_ID="image-27"\n' > "$CERALIVE_OS_RELEASE_FILE"
  printf 'root=PARTLABEL=rootfs_b cera_slot=B\n' > "$CERALIVE_HEALTHCHECK_CMDLINE_FILE"
  printf 'Package: ceralive-device\nStatus: install ok installed\n' > "$CERALIVE_DPKG_STATUS_FILE"
  mkdir -p "$CERALIVE_DPKG_UPDATES_DIR"
  printf 'HEALTHCHECK_TIMEOUT=0\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '847ee4ac-0b00-4043-8d1b-5a5e1eb5b930\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  printf 'marked-good 2026-07-19T17:06:10Z\n' > "$CERALIVE_HEALTHCHECK_MARKER"
  : > "$TEST_CALLS"
  cat > "$RAUC_BIN" <<'SH'
#!/bin/bash
[[ "$*" == 'status mark-good' ]] || exit 90
printf 'mark-good %s\n' "$TEST_SLOT" >> "$TEST_CALLS"
[[ ${TEST_RAUC_FAIL:-0} == 0 ]] || exit 1
bash "$TEST_STATE_HELPER" set-state "$TEST_SLOT" good
SH
  # Boot uptime (CLOCK_BOOTTIME) and a sleep that advances it, so waits cost no
  # real time. The app entered active at TEST_SVC_ENTER seconds of uptime.
  export CERALIVE_HEALTHCHECK_UPTIME_FILE="$BATS_TEST_TMPDIR/uptime"
  export CERALIVE_HEALTHCHECK_SLEEP_BIN="$BATS_TEST_TMPDIR/sleep"
  printf '120.47 400.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  cat > "$CERALIVE_HEALTHCHECK_SLEEP_BIN" <<'SH'
#!/bin/bash
printf 'sleep %s\n' "$1" >> "$TEST_CALLS"
[[ -z ${TEST_ON_SLEEP:-} ]] || bash -c "$TEST_ON_SLEEP"
read -r up idle < "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
printf '%s.47 %s\n' "$(( ${up%%.*} + $1 ))" "$idle" > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
SH
  cat > "$SYSTEMCTL_BIN" <<'SH'
#!/bin/bash
# A test can change the app mid-run by writing TEST_SVC_* lines here.
# shellcheck disable=SC1091
[[ ! -e "$BATS_TEST_TMPDIR/svc-override" ]] || . "$BATS_TEST_TMPDIR/svc-override"
up="$(cut -d. -f1 "$CERALIVE_HEALTHCHECK_UPTIME_FILE")"
enter="${TEST_SVC_ENTER:-12}"
enter_us=$(( enter * 1000000 + 250000 ))
[[ -z ${TEST_SVC_ENTER_US:-} ]] || enter_us="$TEST_SVC_ENTER_US"
restarts="${TEST_SVC_RESTARTS:-0}"
invocation="${TEST_SVC_INVOCATION:-0f2d3c4b5a69788796a5b4c3d2e1f001}"
# The app crashes at TEST_SVC_CRASH_AT and systemd restarts it 2 s later.
if [[ -n ${TEST_SVC_CRASH_AT:-} ]] && (( up >= TEST_SVC_CRASH_AT )); then
  restarts=$(( restarts + 1 ))
  invocation=c0ffee00c0ffee00c0ffee00c0ffee00
  enter=$(( TEST_SVC_CRASH_AT + 2 ))
  enter_us=$(( enter * 1000000 ))
fi
# Watchdog: TEST_SVC_WATCHDOG (formatted WatchdogUSec, unset = no property);
# pulses every TEST_SVC_PULSE_EVERY s from the start until TEST_SVC_PULSE_STOP.
wd_stamp=0
if [[ -n ${TEST_SVC_WATCHDOG:-} ]]; then
  last=$(( up < ${TEST_SVC_PULSE_STOP:-999999} ? up : ${TEST_SVC_PULSE_STOP:-999999} ))
  every="${TEST_SVC_PULSE_EVERY:-1}"
  if (( last >= enter )); then
    wd_stamp=$(( (enter + (last - enter) / every * every) * 1000000 + 300000 ))
  fi
fi
if [[ ${TEST_SERVICE_FAIL:-0} != 0 ]]; then active=failed sub=failed
elif (( up < enter )); then active=activating sub=start
else active="${TEST_SVC_ACTIVE:-active}" sub="${TEST_SVC_SUB:-running}"
fi
case "$*" in
  'is-active --quiet ceralive.service')
    printf 'check-service\n' >> "$TEST_CALLS"
    [[ $active == active ]] ;;
  'show ceralive.service '*)
    printf 'check-service\n' >> "$TEST_CALLS"
    [[ ${TEST_SVC_SHOW_FAIL:-0} == 0 ]] || exit 1
    printf 'NRestarts=%s\n' "$restarts"
    printf 'InvocationID=%s\n' "$invocation"
    printf 'ActiveState=%s\nSubState=%s\n' "$active" "$sub"
    if [[ $active == active ]]; then
      printf 'ActiveEnterTimestampMonotonic=%s\n' "$enter_us"
    else
      printf 'ActiveEnterTimestampMonotonic=0\n'
    fi
    if [[ -n ${TEST_SVC_WATCHDOG:-} ]]; then
      printf 'WatchdogUSec=%s\nWatchdogTimestampMonotonic=%s\n' "$TEST_SVC_WATCHDOG" "$wd_stamp"
    fi ;;
  *) exit 90 ;;
esac
SH
  cat > "$DPKG_BIN" <<'SH'
#!/bin/bash
case "$*" in
  '--audit')
    printf 'audit\n' >> "$TEST_CALLS"
    [[ ${TEST_DPKG_BAD:-0} == 0 ]] || { printf 'broken package\n'; exit 1; }
    ;;
  '--configure -a')
    printf 'configure\n' >> "$TEST_CALLS"
    [[ ${TEST_CONFIGURE_FAIL:-0} == 0 ]] || exit 1
    rm -f "$CERALIVE_DPKG_UPDATES_DIR"/*
    ;;
  *) exit 90 ;;
esac
SH
  cat > "$CERASTREAM_BIN" <<'SH'
#!/bin/bash
printf 'check-encoder\n' >> "$TEST_CALLS"
if [[ ${TEST_ENCODER_FAIL:-0} == 1 ]]; then
  echo 'error while loading shared libraries: libsrt.so.1.5: cannot open shared object file'
  exit 127
fi
SH
  printf '#!/bin/bash\nexit 0\n' > "$SRTLA_SEND_BIN"
  chmod +x "$RAUC_BIN" "$SYSTEMCTL_BIN" "$CERASTREAM_BIN" "$SRTLA_SEND_BIN" "$DPKG_BIN" \
    "$CERALIVE_HEALTHCHECK_SLEEP_BIN"
  bash "$TEST_STATE_HELPER" init
  bash "$TEST_STATE_HELPER" set-state B bad
}

teardown() {
  if [[ -n "${DPKG_HOLDER_PID:-}" ]]; then
    kill "$DPKG_HOLDER_PID" 2>/dev/null || true
    wait "$DPKG_HOLDER_PID" 2>/dev/null || true
  fi
}

@test "broken dpkg refuses mark-good even when the current boot marker exists" {
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  export TEST_DPKG_BAD=1
  run assess_boot
  [ "$status" -ne 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  ! grep -q mark-good "$TEST_CALLS"
}

@test "pending dpkg updates or an unreadable audit refuses confirmation" {
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  rm "$CERALIVE_DPKG_UPDATES_DIR/0000" "$DPKG_BIN"
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
}

@test "an app restart during a live dpkg transaction cannot requeue the boot healthcheck" {
  local unit="$ROOT/mkosi/runtime/ceralive-healthcheck.service"
  local lock="$BATS_TEST_TMPDIR/lock-frontend"
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  flock -x "$lock" sleep 10 &
  DPKG_HOLDER_PID=$!
  local busy=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! flock -n "$lock" true; then busy=1; break; fi
    sleep 0.01
  done
  [ "$busy" -eq 1 ]

  # This is the exact dpkg state seen on the Orange Pi. An explicit check must
  # still refuse it; the unit must not be stopped/restarted by ceralive's restart.
  run assess_boot
  [ "$status" -ne 0 ]
  [[ "$output" == *'dpkg updates directory is not empty'* ]]
  ! grep -q mark-good "$TEST_CALLS"
  grep -Fxq 'Wants=ceralive.service' "$unit"
  grep -Eq '^After=.*ceralive\.service' "$unit"
  ! grep -Eq '^(Requires|BindsTo|PartOf|Requisite)=.*ceralive\.service' "$unit"
}

@test "an interrupted dpkg with no live transaction still fails closed" {
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run assess_boot
  [ "$status" -ne 0 ]
  [[ "$output" == *'dpkg updates directory is not empty'* ]]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "dpkg audit reporting a broken package refuses mark-good and triggers recovery" {
  export TEST_DPKG_BAD=1
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  [ "$status" -ne 0 ]
  grep -Fxq configure "$TEST_CALLS"
  grep -Fxq 'result=failure' "$CERALIVE_DPKG_RECOVERED"
}

@test "partlabel marker refuses confirmation even on the boot marker fast path" {
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_PARTLABEL_FAILURE"
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
}

@test "healthy record follows mark-good with boot slot build and status hash" {
  run assess_boot
  [ "$status" -eq 0 ]
  python3 - "$CERALIVE_HEALTHY_STATE_FILE" "$CERALIVE_DPKG_STATUS_FILE" "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE" <<'PY'
import hashlib, json, pathlib, sys
record = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert set(record) == {'boot_id', 'slot', 'build_id', 'dpkg_status_sha256', 'recorded_at'}
assert record['boot_id'] == pathlib.Path(sys.argv[3]).read_text().strip()
assert record['slot'] == 'B' and record['build_id'] == 'image-27'
assert record['dpkg_status_sha256'] == hashlib.sha256(pathlib.Path(sys.argv[2]).read_bytes()).hexdigest()
assert record['recorded_at'].endswith('Z')
PY
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE.tmp" ]
}

@test "record falls back to the image's baked build commit when os-release lacks BUILD_ID" {
  printf 'VERSION_ID=13\n' > "$CERALIVE_OS_RELEASE_FILE"
  export CERALIVE_IMAGE_VERSION_FILE="$BATS_TEST_TMPDIR/image-build-commit"
  printf 'd92a84b8284541bc34bf0118662fad769bd80466\n' > "$CERALIVE_IMAGE_VERSION_FILE"
  run assess_boot
  [ "$status" -eq 0 ]
  grep -Fq '"build_id":"d92a84b8284541bc34bf0118662fad769bd80466"' "$CERALIVE_HEALTHY_STATE_FILE"
  grep -Fq '/etc/ceralive/image-build-commit' "$ROOT/mkosi/runtime/ceralive-slot-sync.sh"
}

@test "failed mark-good never writes healthy state" {
  export TEST_RAUC_FAIL=1
  run assess_boot
  [ "$status" -ne 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "debug force-fail requires BOTH markers; either marker alone is inert" {
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  run assess_boot
  [ "$status" -eq 0 ]
  rm "$CERALIVE_FORCE_HEALTHCHECK_FAIL" "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_DEBUG_MARKER"
  run assess_boot
  [ "$status" -eq 0 ]
  rm "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  : > "$TEST_CALLS"
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
}

@test "debug marker honors the /etc testing hook before an already-good fast path" {
  touch "$CERALIVE_DEBUG_MARKER" "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  run assess_boot
  [ "$status" -ne 0 ]
  [[ "$output" == *'debug-image healthcheck failure injection armed'* ]]
  ! grep -q mark-good "$TEST_CALLS"
}

@test "without debug marker the same /etc testing hook is inert" {
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  run assess_boot
  [ "$status" -eq 0 ]
  [[ "$output" != *'healthcheck failure injection armed'* ]]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  grep -Fq '/etc/ceralive/testing/force-healthcheck-fail' "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
}

@test "dpkg recovery skips clean state, repairs pending state, and records failure" {
  local recover="$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  run bash "$recover"
  [ "$status" -eq 0 ]
  ! grep -q configure "$TEST_CALLS"
  touch "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$recover"
  [ "$status" -eq 0 ]
  grep -Fxq configure "$TEST_CALLS"
  grep -Fxq 'result=success' "$CERALIVE_DPKG_RECOVERED"
  export TEST_CONFIGURE_FAIL=1
  touch "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$recover"
  [ "$status" -ne 0 ]
  grep -Fxq 'result=failure' "$CERALIVE_DPKG_RECOVERED"
}

@test "recovery times out dpkg --configure -a at exactly 600 seconds" {
  grep -Fq 'timeout 600s' "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  grep -Fxq 'TimeoutStartSec=610s' "$ROOT/mkosi/runtime/ceralive-dpkg-recover.service"
}

@test "dpkg recovery installer installs and enables the committed unit from configure_services" {
  local install_root="$BATS_TEST_TMPDIR/install"
  run bash -c '
    source "$1/mkosi/customize/postinst-lib.sh"
    setup_dpkg_recovery
  ' _ "$ROOT"
  [ "$status" -ne 0 ]
  run env CERALIVE_RUNTIME_SRC="$ROOT/mkosi/runtime" \
    CERALIVE_DPKG_RECOVER_UNIT_DIR="$install_root/units" \
    CERALIVE_DPKG_RECOVER_HELPER_DIR="$install_root/helpers" \
    TEST_ENABLE_LOG="$install_root/enabled" bash -c '
      source "$1/mkosi/customize/postinst-lib.sh"
      enable_service() { printf "%s\n" "$1" >"$TEST_ENABLE_LOG"; }
      setup_dpkg_recovery
    ' _ "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$ROOT/mkosi/runtime/ceralive-dpkg-recover.service" "$install_root/units/ceralive-dpkg-recover.service"
  cmp "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh" "$install_root/helpers/ceralive-dpkg-recover"
  [ -x "$install_root/helpers/ceralive-dpkg-recover" ]
  grep -Fxq ceralive-dpkg-recover.service "$install_root/enabled"
  grep -Fq '  setup_dpkg_recovery' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "stale Rock marker cannot skip checks or leave current B budget exhausted" {
  run assess_boot
  [ "$status" -eq 0 ]
  grep -Fxq check-service "$TEST_CALLS"
  grep -Fxq check-encoder "$TEST_CALLS"
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  grep -Fxq BOOT_B_LEFT=3 "$CERALIVE_BOOT_STATE_FILE"
  grep -Fxq "boot-id $(cat "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" "$CERALIVE_HEALTHCHECK_MARKER"
  grep -Fxq 'invocation 0f2d3c4b5a69788796a5b4c3d2e1f001' "$CERALIVE_HEALTHCHECK_MARKER"
}

@test "stale marker cannot confirm a dead encoder" {
  export TEST_ENCODER_FAIL=1
  run assess_boot
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
  grep -Fxq BOOT_B_LEFT=0 "$CERALIVE_BOOT_STATE_FILE"
}

@test "stale marker cannot confirm an inactive control service" {
  export TEST_SERVICE_FAIL=1
  run assess_boot
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "same boot is idempotent but a later boot of the same slot verifies again" {
  assess_boot
  : > "$TEST_CALLS"
  run assess_boot
  [ "$status" -eq 0 ]
  ! grep -qE 'check-service|mark-good' "$TEST_CALLS"
  printf '2d7b1750-d034-4d34-91e3-a1d4c7a71257\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  bash "$TEST_STATE_HELPER" set-state B bad
  run assess_boot
  [ "$status" -eq 0 ]
  [[ "$output" == *'belongs to an earlier boot'* ]]
  [[ "$output" != *'names this boot'* ]]
  grep -Fxq check-encoder "$TEST_CALLS"
  grep -Fxq BOOT_B_LEFT=3 "$CERALIVE_BOOT_STATE_FILE"
}

@test "a previous B boot cannot confirm a later A boot" {
  assess_boot
  export TEST_SLOT=A
  printf '2d7b1750-d034-4d34-91e3-a1d4c7a71257\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  bash "$TEST_STATE_HELPER" set-state A bad
  : > "$TEST_CALLS"
  run assess_boot
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good A' "$TEST_CALLS"
  grep -Fxq BOOT_A_LEFT=3 "$CERALIVE_BOOT_STATE_FILE"
}

@test "a refused RAUC mark-good never refreshes the old marker" {
  export TEST_RAUC_FAIL=1
  run assess_boot
  [ "$status" -ne 0 ]
  [ "$(cat "$CERALIVE_HEALTHCHECK_MARKER")" = 'marked-good 2026-07-19T17:06:10Z' ]
}

@test "unreadable boot identity cannot treat a persistent marker as current" {
  rm "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  run assess_boot
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "systemd must dispatch the boot-aware predicate even with a persistent marker" {
  run grep -Eq '^ConditionPathExists=.*slot-marked-good' "$ROOT/mkosi/runtime/ceralive-healthcheck.service"
  [ "$status" -eq 1 ]
  grep -Fxq Wants=ceralive.service "$ROOT/mkosi/runtime/ceralive-healthcheck.service"
}

@test "dormant hawkBit has no legacy path watcher that loops on an existing bundle" {
  local postinst="$ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  # PathExistsGlob is level-triggered. A retained bundle retriggers its oneshot
  # forever when that oneshot removes only the marker, not the bundle.
  run grep -E '^[[:space:]]*(cat >|enable_service ).*ceralive-hawkbit-marker-clear' "$postinst"
  [ "$status" -eq 1 ]
  run grep -F 'PathExistsGlob=/data/ceralive/rauc-downloads/*.raucb' "$postinst"
  [ "$status" -eq 1 ]
  [ ! -e "$ROOT/mkosi/runtime/ceralive-hawkbit-marker-clear.path" ]
  [ ! -e "$ROOT/mkosi/runtime/ceralive-hawkbit-marker-clear.service" ]
  grep -Fxq '    disable_service rauc-hawkbit-updater.service' "$postinst"
  grep -Fxq '    mask_service rauc-hawkbit-updater.service' "$postinst"
  run grep -F 'enable_service rauc-hawkbit-updater.service' "$postinst"
  [ "$status" -eq 1 ]
}


@test "data growth failure refuses mark-good" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 1\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "data growth pending refuses mark-good even with a current boot marker" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 75\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "completed data growth allows healthy boot confirmation" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 0\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  run assess_boot
  [ "$status" -eq 0 ]
  grep -q 'mark-good B' "$TEST_CALLS"
  [ -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}


# Readiness that holds for the first $1 checks and is lost after that.
readiness_lost_after() {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  cat >"$CERALIVE_DATA_READY_BIN" <<SH
#!/bin/bash
echo readiness >>"\$TEST_CALLS"
(( \$(grep -cx readiness "\$TEST_CALLS") <= $1 ))
SH
  chmod +x "$CERALIVE_DATA_READY_BIN"
}

# The assessment and the confirmation are separate runs here (assess_boot), so
# the change can come before the confirmation phase starts or inside it.
@test "a readiness change after startup still prevents mark-good" {
  readiness_lost_after 1
  run assess_boot
  [ "$status" -ne 0 ]
  [ "$(grep -cx readiness "$TEST_CALLS")" = 2 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "a readiness change just before the RAUC call still prevents mark-good" {
  readiness_lost_after 2
  run assess_boot
  [ "$status" -ne 0 ]
  [ "$(grep -cx readiness "$TEST_CALLS")" = 3 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "terminal capacity refusal cannot confirm health or refresh boot attempts" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 78\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  cp "$CERALIVE_BOOT_STATE_FILE" "$BATS_TEST_TMPDIR/old-boot-state"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  cmp "$CERALIVE_BOOT_STATE_FILE" "$BATS_TEST_TMPDIR/old-boot-state"
}

# Replay systemd's health -> boot-complete -> confirmation sequence.
assess_boot() {
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" &&
    bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
}

# Replace streaming binary $1 by one that answers --version the way $2 names. The
# loader's words and exit codes are glibc's own; the crash is a real signal.
stub_probe() {
  case "$2" in
    version-error)
      cat > "$1" <<'SH'
#!/bin/bash
echo "$0: /lib/aarch64-linux-gnu/libc.so.6: version \`GLIBC_2.42' not found (required by $0)" >&2
exit 1
SH
      ;;
    symbol-error)
      cat > "$1" <<'SH'
#!/bin/bash
echo "$0: symbol lookup error: $0: undefined symbol: srt_getsockstate" >&2
exit 127
SH
      ;;
    illegal-instruction) printf '#!/bin/bash\nkill -ILL $$\n' > "$1" ;;
    engine)
      cat > "$1" <<'SH'
#!/bin/bash
[[ "$*" == --version ]] || exit 2
echo 'allocator policy enabled: PeriodicThresholds' >&2
echo 'cerastream 2026.12.0+e132347'
SH
      ;;
    sender)
      cat > "$1" <<'SH'
#!/bin/bash
[[ "$*" == --version ]] || exit 2
echo '4.3.0+git20261224.25908c6.osb7 [srtla_send]'
SH
      ;;
  esac
}

@test "an engine or sender that cannot start is refused, whatever its loader says" {
  local bin fault want
  for bin in "$CERASTREAM_BIN" "$SRTLA_SEND_BIN"; do
    for fault in version-error:1 symbol-error:127 illegal-instruction:132; do
      stub_probe "$CERASTREAM_BIN" engine
      stub_probe "$SRTLA_SEND_BIN" sender
      stub_probe "$bin" "${fault%:*}"
      want="FAIL: streaming binary '$bin' does not start (--version exit ${fault#*:}):"
      run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
      echo "$bin $fault: $output"
      [ "$status" -ne 0 ]
      grep -Fq "$want" <<< "$output"
      run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
      [ "$status" -ne 0 ]
      run grep -q mark-good "$TEST_CALLS"
      [ "$status" -eq 1 ]
    done
  done
  grep -Fxq BOOT_B_LEFT=0 "$CERALIVE_BOOT_STATE_FILE"
}

@test "an engine and a sender that answer --version pass the probe and confirm the slot" {
  stub_probe "$CERASTREAM_BIN" engine
  stub_probe "$SRTLA_SEND_BIN" sender
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  echo "$output"
  [ "$status" -eq 0 ]
  grep -Fq "OK: streaming binary '$CERASTREAM_BIN' present and loads" <<< "$output"
  grep -Fq "OK: streaming binary '$SRTLA_SEND_BIN' present and loads" <<< "$output"
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "health verdict does not confirm the slot before boot completion" {
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -ne 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "boot assessment requires health and confirms only after boot-complete" {
  local health="$ROOT/mkosi/runtime/ceralive-healthcheck.service"
  local confirm="$ROOT/mkosi/runtime/ceralive-mark-good.service"
  grep -Fxq 'Before=boot-complete.target' "$health"
  grep -Fxq 'RequiredBy=boot-complete.target' "$health"
  grep -Fxq 'Requires=boot-complete.target' "$confirm"
  grep -Fxq 'After=boot-complete.target' "$confirm"
  grep -Fxq 'WantedBy=multi-user.target' "$confirm"
  grep -Fxq 'ExecStart=/usr/local/bin/ceralive-healthcheck.sh --mark-good' "$confirm"
  local consumer
  for consumer in ceralive-slot-sync ceralive-boot-script-sync; do
    if [[ "$consumer" = ceralive-slot-sync ]]; then
      grep -Fxq 'Wants=ceralive-mark-good.service' "$ROOT/mkosi/runtime/$consumer.service"
      run ! grep -q '^Requires=ceralive-mark-good.service' "$ROOT/mkosi/runtime/$consumer.service"
    else
      grep -Fxq 'Requires=ceralive-mark-good.service' "$ROOT/mkosi/runtime/$consumer.service"
    fi
    grep -Fxq 'After=ceralive-mark-good.service' "$ROOT/mkosi/runtime/$consumer.service"
  done
  grep -Fq 'enable_service ceralive-mark-good.service' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "systemd verifies the enabled boot assessment graph and both ordering edges" {
  command -v systemd-analyze >/dev/null
  local root="$BATS_TEST_TMPDIR/root" units
  units="$root/etc/systemd/system"
  mkdir -p "$units" "$root/usr/local/bin" "$root/usr/bin" "$root/usr/libexec/ceralive"
  cp "$ROOT/mkosi/runtime/ceralive-"{healthcheck,mark-good}.service "$units/"
  cp "$ROOT/mkosi/runtime/ceralive-trial-retry."{service,timer} "$units/"
  cp /usr/lib/systemd/system/boot-complete.target "$units/"
  touch "$root/usr/bin/touch" "$root/usr/libexec/ceralive/ceralive-trial-retry"
  chmod +x "$root/usr/bin/touch" "$root/usr/libexec/ceralive/ceralive-trial-retry"
  local name
  for name in basic.target sysinit.target shutdown.target multi-user.target timers.target; do
    printf '[Unit]\nDescription=Fixture target\n' > "$units/$name"
  done
  for name in ceralive NetworkManager; do
    printf '[Service]\nExecStart=/usr/bin/true\n' > "$units/$name.service"
  done
  touch "$root/usr/local/bin/ceralive-healthcheck.sh" "$root/usr/bin/true"     "$root/usr/libexec/ceralive/ceralive-slot-sync"
  chmod +x "$root/usr/local/bin/ceralive-healthcheck.sh" "$root/usr/bin/true"     "$root/usr/libexec/ceralive/ceralive-slot-sync"
  systemctl --root="$root" enable ceralive-healthcheck.service ceralive-mark-good.service
  systemctl --root="$root" enable ceralive-trial-retry.timer
  [ -L "$units/timers.target.wants/ceralive-trial-retry.timer" ]
  [ -L "$units/boot-complete.target.requires/ceralive-healthcheck.service" ]
  [ -L "$units/multi-user.target.wants/ceralive-mark-good.service" ]
  run systemd-analyze --man=no --root="$root" verify multi-user.target ceralive-mark-good.service ceralive-trial-retry.timer
  [ "$status" -eq 0 ]
  # An inverse edge must close a cycle: proves the edges are in the loaded graph.
  local edge
  for edge in 'boot-complete.target ceralive-healthcheck.service' 'ceralive-mark-good.service boot-complete.target'; do
    read -r later earlier <<< "$edge"
    printf '[Unit]\nDescription=Ordering probe\nAfter=%s\nBefore=%s\n[Service]\nExecStart=/usr/bin/true\n' "$later" "$earlier" > "$units/probe.service"
    run systemd-analyze --man=no --root="$root" verify multi-user.target probe.service
    [[ "$output" == *'ordering cycle'* ]]
  done
}

replay_hostname_retry() {
  local original="$SYSTEMCTL_BIN"
  export TEST_HEALTH_SYSTEMCTL="$original" TEST_HEALTH_SCRIPT="$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  local ctl="$BATS_TEST_TMPDIR/hostname-systemctl"
  cat > "$ctl" <<'SH'
#!/bin/bash
case "$*" in
  'is-active --quiet '*) exec "$TEST_HEALTH_SYSTEMCTL" "$@" ;;
  'show ceralive.service '*) exec "$TEST_HEALTH_SYSTEMCTL" "$@" ;;
  '--no-block restart ceralive-healthcheck.service'|'--no-block start ceralive-healthcheck.service')
    printf '%s\n' "$*" >>"$TEST_CALLS"
    bash "$TEST_HEALTH_SCRIPT" ;;
  '--no-block restart '*) exit 0 ;;
  'show --property=ActiveState --value ceralive-healthcheck.service')
    echo "${HOSTNAME_HEALTH_ACTIVE_STATE:-failed}" ;;
  '--no-block start ceralive-mark-good.service') bash "$TEST_HEALTH_SCRIPT" --mark-good ;;
  *) exit 90 ;;
esac
SH
  chmod +x "$ctl"
  eval "$(sed -n '/^restart_identity_consumers() {/,/^}/p' "$ROOT/mkosi/customize/postinst.d/hostname.sh")"
  eval "$(sed -n '/^CONSUMER_UNITS=(/,/^)/p' "$ROOT/mkosi/customize/postinst.d/hostname.sh")"
  SYSTEMCTL_BIN="$ctl" restart_identity_consumers
}

@test "hostname retry confirms a slot when the failed first assessment recovers" {
  TEST_SERVICE_FAIL=1 run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run replay_hostname_retry
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "hostname retry leaves the slot unconfirmed when assessment fails again" {
  export TEST_SERVICE_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run replay_hostname_retry
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "confirmation requires a successful assessment for this boot" {
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  printf '2d7b1750-d034-4d34-91e3-a1d4c7a71257\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
}

@test "a failed reassessment invalidates an earlier successful verdict" {
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  TEST_SERVICE_FAIL=1 run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "hostname reconciliation restarts an activating assessment after app refresh" {
  HOSTNAME_HEALTH_ACTIVE_STATE=activating run replay_hostname_retry
  [ "$status" -eq 0 ]
  grep -Fxq -- '--no-block restart ceralive-healthcheck.service' "$TEST_CALLS"
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

# --- stable-service gate: a slowly crash-looping release is never confirmed ---

uptime_now() { cut -d. -f1 "$CERALIVE_HEALTHCHECK_UPTIME_FILE"; }

@test "an app that restarted this boot is refused at once, without waiting out the deadline" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  export TEST_SVC_RESTARTS=2
  run assess_boot
  [ "$status" -ne 0 ]
  [[ "$output" == *'restarted 2 time(s) this boot'* ]]
  [ "$(grep -cx check-service "$TEST_CALLS")" = 1 ]
  run ! grep -q '^sleep ' "$TEST_CALLS"
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "an app between restarts or reloading is not active/running" {
  local state
  for state in activating/auto-restart active/reload deactivating/stop-sigterm; do
    : > "$TEST_CALLS"
    TEST_SVC_ACTIVE="${state%/*}" TEST_SVC_SUB="${state#*/}" run assess_boot
    [ "$status" -ne 0 ]
    ! grep -q mark-good "$TEST_CALLS"
  done
}

@test "a young app is assessed only after 30 s active, and the verdict names its invocation" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  export TEST_SVC_ENTER=110
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -q '^sleep ' "$TEST_CALLS"
  (( $(uptime_now) >= 140 ))
  grep -Fxq 'invocation 0f2d3c4b5a69788796a5b4c3d2e1f001' "$CERALIVE_HEALTHCHECK_ASSESSMENT"
  grep -Fxq "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" "$CERALIVE_HEALTHCHECK_ASSESSMENT"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "an unreadable service state fails closed" {
  export TEST_SVC_SHOW_FAIL=1
  run assess_boot
  [ "$status" -ne 0 ]
  run ! grep -q mark-good "$TEST_CALLS"
  printf 'garbage\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  TEST_SVC_SHOW_FAIL=0 run assess_boot
  [ "$status" -ne 0 ]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "update.conf cannot shorten the 30 s window or the 60 s confirmation floor" {
  printf 'HEALTHCHECK_TIMEOUT=0\nHEALTHCHECK_MIN_ACTIVE_SEC=0\nHEALTHCHECK_MIN_UPTIME_SEC=0\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=15
  run assess_boot
  [ "$status" -eq 0 ]
  (( $(uptime_now) >= 60 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "confirmation re-checks the app and refuses one that restarted after the assessment" {
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  TEST_SVC_RESTARTS=1 run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  run ! grep -q mark-good "$TEST_CALLS"
  [ "$(cat "$CERALIVE_HEALTHCHECK_MARKER")" = 'marked-good 2026-07-19T17:06:10Z' ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "a new app invocation after the assessment must serve its own 60 s before confirmation" {
  # 30 s of budget: with none, the window would end at the deadline itself.
  printf 'HEALTHCHECK_TIMEOUT=30\n' > "$CERALIVE_HEALTHCHECK_CONF"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  : > "$TEST_CALLS"
  TEST_SVC_INVOCATION=a1b2c3d4e5f60718293a4b5c6d7e8f90 TEST_SVC_ENTER=118 \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  [[ "$output" == *'invocation changed since the assessment'* ]]
  grep -q '^sleep ' "$TEST_CALLS"
  (( $(uptime_now) >= 178 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  # The marker names the invocation confirmed, not the one assessed.
  grep -Fxq 'invocation a1b2c3d4e5f60718293a4b5c6d7e8f90' "$CERALIVE_HEALTHCHECK_MARKER"
  # Restarting the confirmation unit for a later app start is a no-op: the
  # marker keeps the invocation that was actually confirmed.
  TEST_SVC_INVOCATION=ffffffffffffffffffffffffffffffff TEST_SVC_ENTER=200 \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  [[ "$output" == *'no-op'* ]]
  grep -Fxq 'invocation a1b2c3d4e5f60718293a4b5c6d7e8f90' "$CERALIVE_HEALTHCHECK_MARKER"
}

@test "a reconfirmation later in the same boot keeps the first confirmed invocation" {
  printf 'HEALTHCHECK_TIMEOUT=30\n' > "$CERALIVE_HEALTHCHECK_CONF"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  first="$(sed -n 's/^invocation //p' "$CERALIVE_HEALTHCHECK_MARKER")"
  [[ "$first" =~ ^[0-9a-f]{32}$ ]]
  # A package change restarts the app and invalidates the receipt, so a rerun
  # confirms again in full; the receipt follows the new package state, the
  # marker still names the app start that was confirmed first.
  printf 'Package: ceralive-device\nStatus: install ok installed\nVersion: 2\n' > "$CERALIVE_DPKG_STATUS_FILE"
  : > "$TEST_CALLS"
  TEST_SVC_INVOCATION=ffffffffffffffffffffffffffffffff TEST_SVC_ENTER="$(uptime_now)" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  [[ "$output" != *'no-op'* ]]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  sha="$(sha256sum "$CERALIVE_DPKG_STATUS_FILE" | cut -d' ' -f1)"
  grep -Fq "\"dpkg_status_sha256\":\"$sha\"" "$CERALIVE_HEALTHY_STATE_FILE"
  grep -Fxq "invocation $first" "$CERALIVE_HEALTHCHECK_MARKER"
  [ -z "$(grep -F 'invocation ffffffffffffffffffffffffffffffff' "$CERALIVE_HEALTHCHECK_MARKER")" ]
}

# A first confirmation in this boot: the pin in /run names its invocation.
confirm_first() {
  printf 'HEALTHCHECK_TIMEOUT=30\n' > "$CERALIVE_HEALTHCHECK_CONF"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  first="$(sed -n 's/^invocation //p' "$CERALIVE_HEALTHCHECK_MARKER")"
  [[ "$first" =~ ^[0-9a-f]{32}$ ]]
}

@test "a rerun after a manual install deleted the marker keeps the first confirmed invocation" {
  confirm_first
  # ceralive-update deletes the /data marker before a manual RAUC install; the
  # app restarts and the confirmation unit runs again in the same boot.
  rm -f "$CERALIVE_HEALTHCHECK_MARKER"
  : > "$TEST_CALLS"
  TEST_SVC_INVOCATION=ffffffffffffffffffffffffffffffff TEST_SVC_ENTER="$(uptime_now)" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  grep -Fxq "invocation $first" "$CERALIVE_HEALTHCHECK_MARKER"
  run ! grep -F ffffffffffffffffffffffffffffffff "$CERALIVE_HEALTHCHECK_MARKER"
  # The pin in /run, which the update does not touch, still names the first.
  [ "$(cat "$BATS_TEST_TMPDIR/confirmed-invocation")" = \
    "$(printf 'boot-id %s\ninvocation %s' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" "$first")" ]
}

@test "a reconfirmation refuses when the first confirmed invocation cannot be read or is gone" {
  confirm_first
  pin="$BATS_TEST_TMPDIR/confirmed-invocation"
  cp "$CERALIVE_HEALTHCHECK_MARKER" "$BATS_TEST_TMPDIR/marker.first"
  # A package change invalidates the receipt, so each rerun confirms in full.
  printf 'Package: ceralive-device\nStatus: install ok installed\nVersion: 2\n' > "$CERALIVE_DPKG_STATUS_FILE"
  for broken in unreadable malformed gone; do
    rm -rf "$pin"
    case "$broken" in
      unreadable) mkdir "$pin" ;;
      malformed) printf 'boot-id %s\ninvocation \n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$pin" ;;
    esac
    : > "$TEST_CALLS"
    TEST_SVC_INVOCATION=ffffffffffffffffffffffffffffffff TEST_SVC_ENTER="$(uptime_now)" \
      run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
    [ "$status" -ne 0 ]
    [[ "$output" == *'not confirming again'* ]]
    # The marker names this boot; only the healthy state moved on.
    [[ "$output" == *'names this boot but the healthy state does not match it'* ]]
    [[ "$output" != *'earlier boot'* ]]
    run ! grep -q mark-good "$TEST_CALLS"
    cmp "$CERALIVE_HEALTHCHECK_MARKER" "$BATS_TEST_TMPDIR/marker.first"
  done
}

@test "an unreadable marker without a pin refuses the first confirmation" {
  rm -f "$CERALIVE_HEALTHCHECK_MARKER"
  mkdir "$CERALIVE_HEALTHCHECK_MARKER"
  run assess_boot
  [ "$status" -ne 0 ]
  [[ "$output" == *'unreadable — cannot tell whether this boot was confirmed'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$BATS_TEST_TMPDIR/confirmed-invocation" ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

# Marker or pin reads that take 2 s once the guards are done, and a guard that
# ends 1 s before the deadline: a read after the final sample would reach RAUC late.
slow_marker_reads_after_guards() {
  local tool real
  mkdir -p "$BATS_TEST_TMPDIR/slow-bin"
  for tool in grep sed cat head; do
    real="$(command -v "$tool")"
    cat > "$BATS_TEST_TMPDIR/slow-bin/$tool" <<SH
#!/bin/bash
if [ -e "$BATS_TEST_TMPDIR/stall.armed" ] && [ ! -e "$BATS_TEST_TMPDIR/stall.done" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "\$CERALIVE_HEALTHCHECK_MARKER" ] || [ "\$arg" = "$BATS_TEST_TMPDIR/confirmed-invocation" ]; then
      read -r up idle < "\$CERALIVE_HEALTHCHECK_UPTIME_FILE"
      printf '%s.47 %s\n' "\$(( \${up%%.*} + 2 ))" "\$idle" > "\$CERALIVE_HEALTHCHECK_UPTIME_FILE"
      touch "$BATS_TEST_TMPDIR/stall.done"
      break
    fi
  done
fi
exec "$real" "\$@"
SH
    chmod +x "$BATS_TEST_TMPDIR/slow-bin/$tool"
  done
  # The third readiness check is the guard right before the final sample
  # (assessment, confirmation start, guard).
  cat > "$BATS_TEST_TMPDIR/slow-bin/data-ready" <<SH
#!/bin/bash
echo readiness >> "$BATS_TEST_TMPDIR/readiness"
if [ "\$(grep -c . "$BATS_TEST_TMPDIR/readiness")" = 3 ]; then
  read -r up idle < "\$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  printf '%s.47 %s\n' "\$(( $1 - 1 ))" "\$idle" > "\$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  touch "$BATS_TEST_TMPDIR/stall.armed"
fi
SH
  chmod +x "$BATS_TEST_TMPDIR/slow-bin/data-ready"
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/slow-bin/data-ready"
}

@test "the marker is read before the final sample, so a slow read cannot carry RAUC past the deadline" {
  printf 'HEALTHCHECK_TIMEOUT=60\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '110.00 200.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s'
  slow_marker_reads_after_guards 230
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  PATH="$BATS_TEST_TMPDIR/slow-bin:$PATH" run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [ -e "$BATS_TEST_TMPDIR/stall.done" ]
  [ "$(grep -c . "$BATS_TEST_TMPDIR/readiness")" = 3 ]
  [[ "$output" == *'past its 230s deadline'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "no confirmation before 60 s of boot uptime, past the stream start decision" {
  printf '45.00 90.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=10
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run ! grep -q '^sleep ' "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  grep -q '^sleep ' "$TEST_CALLS"
  (( $(uptime_now) >= 60 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "a wall-clock step during the assessment does not expire the deadline" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  # chrony steps a box without an RTC forward by months about 21 s into boot.
  cat > "$BATS_TEST_TMPDIR/bin/date" <<'SH'
#!/bin/bash
if [[ "$*" == +%s ]]; then
  n="$(cat "$BATS_TEST_TMPDIR/date-calls" 2>/dev/null || echo 0)"
  printf '%s\n' "$(( n + 1 ))" > "$BATS_TEST_TMPDIR/date-calls"
  (( n == 0 )) && echo 1000000 || echo 9000000
  exit 0
fi
exec /usr/bin/date "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/date"
  export TEST_SVC_ENTER=125
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run assess_boot
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "an unreachable receiver warns but does not fail a slot that can stream" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "2: eth0: <UP> mtu 1500 state UP"\n' > "$BATS_TEST_TMPDIR/bin/ip"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/nc"
  chmod +x "$BATS_TEST_TMPDIR/bin/ip" "$BATS_TEST_TMPDIR/bin/nc"
  printf 'HEALTHCHECK_TIMEOUT=0\nIRL_SERVER_HOST=receiver.invalid\n' > "$CERALIVE_HEALTHCHECK_CONF"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" IP_BIN="$BATS_TEST_TMPDIR/bin/ip" run assess_boot
  [ "$status" -eq 0 ]
  [[ "$output" == *'WARN: SRT port NOT reachable'* ]]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "an app that dies 45 s after READY is never confirmed (A9 bench case)" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_CRASH_AT=65
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'restarted 1 time(s) this boot'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "confirmation waits for 60 s of the app, not only 60 s of uptime" {
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  (( $(uptime_now) >= 80 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "a frozen main loop is not confirmed while it still looks active/running" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  # The main loop stops at 26 s, before READY+60; the boot assessment (stream
  # decision) does not look at pulses and passes.
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s' TEST_SVC_PULSE_STOP=26
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'last watchdog pulse'*'main loop not progressing'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  # Same freeze, and the 90 s watchdog kills it at 116 s: the restart is final.
  : > "$TEST_CALLS"
  export TEST_SVC_CRASH_AT=116
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'restarted 1 time(s) this boot'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "a restart while the guards run is caught by the last sample before RAUC" {
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=15 TEST_SVC_CRASH_AT=200
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  # Second call is the re-check after the wait: the app crashes while it runs.
  cat > "$BATS_TEST_TMPDIR/bin/data-ready" <<SH
#!/bin/sh
if [ -e "$BATS_TEST_TMPDIR/data-ready.seen" ]; then
  printf '201.00 300.00\\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
fi
touch "$BATS_TEST_TMPDIR/data-ready.seen"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/data-ready"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/bin/data-ready" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  grep -Fxq '201.00 300.00' "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  [[ "$output" == *'changed after the confirmation wait'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "a watchdog app is confirmed once a fresh pulse is seen, at either pulse cadence" {
  local every
  for every in 1 45; do
    : > "$TEST_CALLS"
    rm -f "$CERALIVE_HEALTHCHECK_MARKER" "$CERALIVE_HEALTHY_STATE_FILE"
    printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
    TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s' TEST_SVC_PULSE_EVERY="$every" run assess_boot
    [ "$status" -eq 0 ]
    grep -Fxq 'mark-good B' "$TEST_CALLS"
  done
  # A unit without a watchdog has no progress signal and is not held back.
  : > "$TEST_CALLS"
  rm -f "$CERALIVE_HEALTHCHECK_MARKER" "$CERALIVE_HEALTHY_STATE_FILE"
  TEST_SVC_WATCHDOG=0 run assess_boot
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "storage or dpkg state that changes during the confirmation wait still refuses" {
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=15
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  TEST_ON_SLEEP="printf 'pending\\n' > '$CERALIVE_DPKG_UPDATES_DIR/0000'" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  grep -q '^sleep ' "$TEST_CALLS"
  run ! grep -q mark-good "$TEST_CALLS"
  rm -f "$CERALIVE_DPKG_UPDATES_DIR/0000"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/data-ready"
  chmod +x "$BATS_TEST_TMPDIR/bin/data-ready"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/bin/data-ready" \
  TEST_ON_SLEEP="printf '#!/bin/sh\\nexit 1\\n' > '$BATS_TEST_TMPDIR/bin/data-ready'" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'persistent data is not ready'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "a raised uptime floor still leaves a healthy box its full confirmation budget" {
  printf 'HEALTHCHECK_TIMEOUT=90\nHEALTHCHECK_MIN_UPTIME_SEC=180\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '45.00 90.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=15
  run assess_boot
  [ "$status" -eq 0 ]
  (( $(uptime_now) >= 180 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "the stable window is measured in microseconds, not truncated seconds" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '60.00 90.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=30 TEST_SVC_ENTER_US=30990000
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *'active for 29s, needs 30s'* ]]
  grep -q '^sleep ' "$TEST_CALLS"
}

# Data-ready helper whose second call (the re-check after the wait) takes $1 s
# (default 30).
slow_second_data_ready() {
  local secs="${1:-30}"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/data-ready" <<SH
#!/bin/bash
if [ -e "$BATS_TEST_TMPDIR/data-ready.seen" ] && [ ! -e "$BATS_TEST_TMPDIR/data-ready.slow" ]; then
  read -r up idle < "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  printf '%s.47 %s\n' "\$(( \${up%%.*} + $secs ))" "\$idle" > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  touch "$BATS_TEST_TMPDIR/data-ready.slow"
fi
touch "$BATS_TEST_TMPDIR/data-ready.seen"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/data-ready"
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/bin/data-ready"
}

@test "a pulse that goes stale while slow guards run refuses at the last sample" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s' TEST_SVC_PULSE_STOP=80
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  slow_second_data_ready
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [ -e "$BATS_TEST_TMPDIR/data-ready.slow" ]
  [[ "$output" == *'pulse went stale while the guards ran'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "slow guards do not refuse an app that keeps pulsing" {
  printf 'HEALTHCHECK_TIMEOUT=90\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s'
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  slow_second_data_ready
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  [ -e "$BATS_TEST_TMPDIR/data-ready.slow" ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "a long retry interval still finds an older backend's 45 s pulse" {
  printf 'HEALTHCHECK_TIMEOUT=60\nHEALTHCHECK_RETRY_INTERVAL=15\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '76.00 90.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s' TEST_SVC_PULSE_EVERY=45
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  : > "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  run ! grep -Eq '^sleep ([6-9]|[1-9][0-9])' "$TEST_CALLS"
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "a replacement invocation must serve a raised assessment window before confirmation" {
  printf 'HEALTHCHECK_TIMEOUT=200\nHEALTHCHECK_MIN_ACTIVE_SEC=120\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '140.00 200.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=12
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  : > "$TEST_CALLS"
  TEST_SVC_INVOCATION=a1b2c3d4e5f60718293a4b5c6d7e8f90 TEST_SVC_ENTER=139 \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  (( $(uptime_now) >= 259 ))
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

# Data-ready helper that takes $1 seconds on every call: the boot assessment and
# the guard pass of the confirmation alike.
slow_data_ready_every() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/data-ready" <<SH
#!/bin/bash
printf 'data-ready\\n' >> "$TEST_CALLS"
read -r up idle < "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
printf '%s.47 %s\\n' "\$(( \${up%%.*} + $1 ))" "\$idle" > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/data-ready"
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/bin/data-ready"
}

# The r3 case: an older backend pulsing every 45 s (WatchdogSec=90) and guards
# that take 12 s on every pass, so the pulse is always stale after them.
older_backend_slow_guards() {
  printf 'HEALTHCHECK_TIMEOUT=60\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s' TEST_SVC_PULSE_EVERY=45
  slow_data_ready_every 12
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  : > "$TEST_CALLS"
}

@test "an older backend with 45 s pulses and 12 s guards is confirmed without repeating the guards" {
  older_backend_slow_guards
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -eq 0 ]
  [[ "$output" == *'pulse went stale while the guards ran'* ]]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  # Data readiness runs at entry and in the one guard pass; the wait after the
  # guards re-samples the app only, 1 s apart.
  [ "$(grep -c '^data-ready$' "$TEST_CALLS")" -eq 2 ]
  grep -Fxq 'sleep 1' "$TEST_CALLS"
  # The wait saw the pulse at 110.3 s; the guards left it 12 s old; confirmed
  # on the next one, at 155.3 s, within a second of it.
  (( $(uptime_now) >= 155 && $(uptime_now) <= 156 ))
}

@test "a main loop that freezes after the confirmation wait is refused at its missed pulse" {
  # Last pulse at 110.3 s, seen fresh by the wait; the next one (155.3 s) never
  # comes. Refused once the pulse is 45 + 10 s old, before the 90 s watchdog
  # would kill the app at 200.3 s.
  older_backend_slow_guards
  export TEST_SVC_PULSE_STOP=150
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'pulse went stale while the guards ran'* ]]
  [[ "$output" == *'missed its watchdog pulse'*'main loop not progressing'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  (( $(uptime_now) >= 165 && $(uptime_now) <= 166 ))
  # A 1 s pulser whose last pulse (84.3 s) is the one the wait sees, so it
  # freezes as the guards start, is refused the same way.
  : > "$TEST_CALLS"
  printf '20.00 40.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_PULSE_EVERY=1 TEST_SVC_PULSE_STOP=84
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  : > "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'missed its watchdog pulse'* ]]
  [[ "$output" == *'pulse went stale while the guards ran'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  (( $(uptime_now) >= 139 && $(uptime_now) <= 141 ))
}

@test "a backend that restarts while the last sample waits for its pulse is refused" {
  # A new invocation (manual restart, NRestarts still 0) pulses at once.
  older_backend_slow_guards
  TEST_ON_SLEEP="[[ \$(tail -n1 '$TEST_CALLS') == 'sleep 1' ]] || exit 0
    up=\$(cut -d. -f1 '$CERALIVE_HEALTHCHECK_UPTIME_FILE')
    printf 'TEST_SVC_INVOCATION=a1b2c3d4e5f60718293a4b5c6d7e8f90\\nTEST_SVC_ENTER=%s\\nTEST_SVC_PULSE_EVERY=1\\n' \$up > '$BATS_TEST_TMPDIR/svc-override'" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [ -e "$BATS_TEST_TMPDIR/svc-override" ]
  [[ "$output" == *'changed after the confirmation wait'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  # NRestarts going up with the same invocation id is refused as well.
  rm -f "$BATS_TEST_TMPDIR/svc-override" "$CERALIVE_HEALTHCHECK_ASSESSMENT"
  older_backend_slow_guards
  TEST_ON_SLEEP="[[ \$(tail -n1 '$TEST_CALLS') == 'sleep 1' ]] || exit 0
    printf 'TEST_SVC_RESTARTS=1\\n' > '$BATS_TEST_TMPDIR/svc-override'" \
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'restarted 1 time(s) this boot'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "a final sample past CONFIRM_DEADLINE is refused" {
  # The r3 case: confirmation from 110.47 s, deadline 230 s, a 125 s guard and
  # an app that keeps pulsing. Without the check it was confirmed at 235.47 s.
  printf 'HEALTHCHECK_TIMEOUT=60\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '110.00 200.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_ENTER=20 TEST_SVC_WATCHDOG='1min 30s'
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  slow_second_data_ready 125
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [ -e "$BATS_TEST_TMPDIR/data-ready.slow" ]
  (( $(uptime_now) >= 230 ))
  [[ "$output" == *'past its 230s deadline'* ]]
  run ! grep -q mark-good "$TEST_CALLS"
  # The wait for an older backend's next pulse stops at the deadline too.
  # Deadline 250 s: the pulse at 145.3 s ends the wait, a 100 s guard leaves it
  # stale at 245.47 s, and the next one (280.3 s) is past the deadline.
  : > "$TEST_CALLS"
  unset CERALIVE_DATA_READY_BIN
  rm -f "$BATS_TEST_TMPDIR/data-ready.seen" "$BATS_TEST_TMPDIR/data-ready.slow"
  printf '130.00 200.00\n' > "$CERALIVE_HEALTHCHECK_UPTIME_FILE"
  export TEST_SVC_PULSE_EVERY=45 TEST_SVC_ENTER=55
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  slow_second_data_ready 100
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh" --mark-good
  [ "$status" -ne 0 ]
  [[ "$output" == *'pulse went stale while the guards ran'* ]]
  [[ "$output" == *'not stable for confirmation in time'* ]]
  (( $(uptime_now) >= 250 && $(uptime_now) <= 251 ))
  run ! grep -q mark-good "$TEST_CALLS"
}

@test "an unwritable health record never replenishes trial attempts" {
  export CERALIVE_HEALTHY_STATE_FILE="$BATS_TEST_TMPDIR/status/healthy.json"
  run assess_boot
  [ "$status" -ne 0 ]
  ! grep -q mark-good "$TEST_CALLS"
  [ "$(cat "$CERALIVE_HEALTHCHECK_MARKER")" = 'marked-good 2026-07-19T17:06:10Z' ]
}

@test "trial timer refuses uncertain, busy and confirmed boots and persists the restart limit without data" {
  python3 "$ROOT/tests/trial-retry-contract.py"
}

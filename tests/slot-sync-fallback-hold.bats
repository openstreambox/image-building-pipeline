#!/usr/bin/env bats

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WORK="${BATS_TEST_TMPDIR}"
  source "${BATS_TEST_DIRNAME}/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  STAGE_FIXTURE_UNCONFIRMED=1 stage_fixture_reset
  cat >"${WORK}/mirror-rauc" <<'SH'
#!/bin/bash
case "$*" in
  'status --detailed --output-format=json') cat "${FIXTURE}/rauc.json" ;;
  'status mark-bad other'|'status mark-good other') printf '%s\n' "$*" >>"${FIXTURE}/mirror-writes" ;;
  *) exit 2 ;;
esac
SH
  chmod +x "${WORK}/mirror-rauc"
  cat >"${FIXTURE}/bin/logger" <<'SH'
#!/bin/bash
printf '%s\n' "$@" >>"${FIXTURE}/journal"
SH
  chmod +x "${FIXTURE}/bin/logger"
  healthy_boot 1
}

healthy_boot() {
  local boot_id
  printf -v boot_id 'aaaaaaaa-aaaa-4aaa-8aaa-%012d' "$1"
  printf '%s\n' "${boot_id}" >"${CERALIVE_HEALTHCHECK_BOOT_ID_FILE}"
  edit_json "${CERALIVE_HEALTHY_STATE_FILE}" ".boot_id=\"$boot_id\""
}

edit_json() {
  jq -c "$2" "$1" >"${WORK}/json"
  mv "${WORK}/json" "$1"
}

mirror() {
  RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync "${CERALIVE_SLOT_SYNC_LIB}" "$1"
}

held() {
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *fallback-hold* && "$output" == *"$1/3 healthy boots"* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
}

@test "check is read-only and boots one and two hold; the third distinct healthy boot mirrors" {
  run mirror check
  [ "$status" -eq 0 ]
  jq -e '.would_refuse and .refuse_reason == "fallback-hold"' <<<"$output"
  [ ! -e "${FIXTURE}/state/healthy-boots-A" ]
  run mirror observe
  [ "$status" -eq 0 ]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  healthy_boot 2
  held 2
  held 2
  healthy_boot 3
  run mirror run
  [ "$status" -eq 0 ]
  [ "$(cat "${FIXTURE}/mirror-writes")" = $'status mark-bad other\nstatus mark-good other' ]
}

@test "root confirmation releases only the current generation and still requires health" {
  held 1
  run env UID_FIXTURE=1000 RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" confirm
  [ "$status" -ne 0 ]
  held 1
  [ ! -e "${FIXTURE}/journal" ]
  run mirror confirm
  [ "$status" -eq 0 ]
  [[ "$output" == *"fallback hold cleared for the current slot generation"* ]]
  [ "$(cat "${FIXTURE}/journal")" = $'-t\nceralive-slot-sync\n--\nfallback hold cleared for the current slot generation' ]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  printf 'stale\n' >"${CERALIVE_HEALTHCHECK_BOOT_ID_FILE}"
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *healthy-state-mismatch* ]]
  healthy_boot 2
  run mirror run
  [ "$status" -eq 0 ]
  rm "${FIXTURE}/mirror-writes"
  edit_json "${FIXTURE}/rauc.json" '.slots[0]["rootfs.0"].slot_status.installed.count += 1'
  held 1
}

@test "power loss before rename leaves the previous observation intact" {
  held 1
  cp "${FIXTURE}/state/healthy-boots-A" "${WORK}/before"
  healthy_boot 2
  cat >"${WORK}/cut-power" <<'SH'
#!/bin/bash
if [[ "$1" == *healthy-boots-A.tmp.* ]]; then
  kill -KILL "$PPID"
fi
SH
  chmod +x "${WORK}/cut-power"
  run env SYNC_BIN="${WORK}/cut-power" RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 137 ]
  cmp "${WORK}/before" "${FIXTURE}/state/healthy-boots-A"
  [ ! -e "${FIXTURE}/mirror-writes" ]
  healthy_boot 3
  held 2
  healthy_boot 4
  run mirror run
  [ "$status" -eq 0 ]
}

@test "a factory pair mirrors but the first OTA protects its factory predecessor" {
  edit_json "${FIXTURE}/rauc.json" 'del(.slots[1]["rootfs.1"].slot_status)'
  held 1
  edit_json "${FIXTURE}/rauc.json" 'del(.slots[0]["rootfs.0"].slot_status)'
  run mirror run
  [ "$status" -eq 0 ]
}

@test "rollback can boot the untouched previous slot without inheriting the newer slot count" {
  held 1
  healthy_boot 2
  held 2
  STAGE_FIXTURE_UNCONFIRMED=1 stage_fixture_boot_b
  edit_json "${FIXTURE}/rauc.json" '.slots[0]["rootfs.0"].boot_status="bad"'
  healthy_boot 3
  held 1
  [ "$(cat "${FIXTURE}/eligibility")" = good ]
}

@test "kernel staging also waits before changing eligibility or writing the target" {
  run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *fallback-hold* ]]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  ! grep -q 'mark-bad\|^mirror$' "${FIXTURE}/events"
  [ "$(cat "${FIXTURE}/eligibility")" = good ]
  run mirror confirm
  [ "$status" -eq 0 ]
  run stage_run
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "${FIXTURE}/state/kernel-state.json")" = staged ]
}

uptime_at() { printf '%s.00 1.00\n' "$1" >"${CERALIVE_SLOT_SYNC_UPTIME_FILE}"; }
counted() { cat "${FIXTURE}/state/healthy-boots-A" 2>/dev/null | grep -c '^aaaaaaaa-' || true; }

@test "the boot is counted ten minutes in by a timer, not by the confirmation itself" {
  [ -z "$(grep '^ExecStartPost=' "${REPO}/mkosi/runtime/ceralive-mark-good.service")" ]
  local unit="${REPO}/mkosi/runtime/ceralive-slot-sync-observe"
  grep -Fxq 'OnBootSec=10min' "${unit}.timer"
  grep -Fxq 'WantedBy=timers.target' "${unit}.timer"
  grep -Fxq 'ExecStart=/usr/libexec/ceralive/ceralive-slot-sync observe' "${unit}.service"
  # Late confirmation, a busy lock or a gate refusing for now: retried until counted.
  [ -z "$(grep '^ExecCondition=' "${unit}.service")" ]
  grep -Fxq 'Restart=on-failure' "${unit}.service"
  grep -Fxq 'RestartSec=5min' "${unit}.service"
  grep -Fxq 'StartLimitIntervalSec=0' "${unit}.service"
  [ -z "$(grep '^\[Install\]' "${unit}.service")" ]
  grep -Fq 'enable_service ceralive-slot-sync-observe.timer' "${REPO}/mkosi/customize/postinst.d/persistence.sh"
  grep -Fxq 'readonly STABLE_UPTIME_SEC=600' "${CERALIVE_SLOT_SYNC_LIB}"
}

@test "a boot that crashes or restarts its app before the stability gate is never counted" {
  # Confirmed but not yet ten minutes up (a reset after this never reaches the timer).
  uptime_at 599
  run mirror observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-stability-pending* ]]
  [ "$(counted)" -eq 0 ]
  uptime_at 700
  # The app crashed after confirmation and systemd restarted it.
  run env APP_RESTARTS=1 APP_ENTER=400000000 RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  # A restart by hand resets NRestarts but starts an invocation the healthcheck never
  # confirmed; restarting mark-good afterwards is a no-op that keeps the marker.
  run env APP_INVOCATION=ffffffffffffffffffffffffffffffff RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* && "$output" == *"not 0123456789abcdef0123456789abcdef"* ]]
  # A marker from before this field existed names no invocation.
  printf 'marked-good 2026-10-01T00:00:00Z\nboot-id aaaaaaaa-aaaa-4aaa-8aaa-000000000001\n' >"${CERALIVE_HEALTHCHECK_MARKER}"
  run mirror observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  printf 'invocation 0123456789abcdef0123456789abcdef\n' >>"${CERALIVE_HEALTHCHECK_MARKER}"
  local state
  for state in failed activating; do
    run env APP_STATE="${state}" RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
    [ "$status" -eq 75 ]
    [[ "$output" == *boot-unstable* ]]
  done
  # The healthcheck never confirmed this boot.
  run env MARK_GOOD_STATE=inactive RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  # A hung main loop: last pulse 100 s ago with WatchdogSec=20s (limit 10 s + 10 s).
  run env APP_WATCHDOG=20s APP_PULSE=600000000 RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  [ ! -e "${FIXTURE}/sleeps" ]
  # A frozen main loop whose last pulse (15 s ago) is still inside the 90 s watchdog's
  # missed-pulse limit (45 s + 10 s): re-sampled until the limit, never counted.
  printf '685000000\n' >"${FIXTURE}/app-pulse"
  run env APP_WATCHDOG="1min 30s" RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* && "$output" == *"missed its watchdog pulse"* ]]
  [ "$(wc -l <"${FIXTURE}/sleeps")" -gt 1 ]
  rm -f "${FIXTURE}/app-pulse" "${FIXTURE}/sleeps"
  # systemd cannot answer.
  run env APP_ENTER=unknown RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-stability-unreadable* ]]
  [ "$(counted)" -eq 0 ]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  uptime_at 300
  run mirror check
  [ "$status" -eq 0 ]
  jq -e '(.boot_stable | not) and .would_refuse and .refuse_reason == "boot-stability-pending"' <<<"$output"
  # check stays one JSON object on an unstable boot: the gate logs nothing there.
  uptime_at 700
  APP_RESTARTS=1 run mirror check
  [ "$status" -eq 0 ]
  [ "$(jq -s length <<<"$output")" -eq 1 ]
  jq -e '(.boot_stable | not) and .would_refuse and .refuse_reason == "boot-unstable"' <<<"$output"
}

@test "a stable boot is counted once; crashed boots in between do not count toward three" {
  # Fresh pulse (4 s old) with a 20 s watchdog: stable.
  run env APP_WATCHDOG=20s APP_PULSE=696000000 RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" observe
  [ "$status" -eq 0 ]
  [[ "$output" == *"1/3 healthy boots"* ]]
  run mirror observe
  [ "$status" -eq 0 ]
  [ "$(counted)" -eq 1 ]
  [ ! -e "${FIXTURE}/sleeps" ]
  healthy_boot 2
  run env APP_RESTARTS=2 APP_ENTER=500000000 RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  healthy_boot 3
  uptime_at 120
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-stability-pending* ]]
  [ "$(counted)" -eq 1 ]
  uptime_at 700
  # A pulse 15 s old is waited out, like the healthcheck's final sample: the next
  # one arrives after a single pause and the boot counts.
  printf '685000000\n' >"${FIXTURE}/app-pulse"
  printf '699000000\n' >"${FIXTURE}/next-pulse"
  run env APP_WATCHDOG=20s RAUC_BIN="${WORK}/mirror-rauc" "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 75 ]
  [[ "$output" == *fallback-hold* && "$output" == *"2/3 healthy boots"* ]]
  [ "$(cat "${FIXTURE}/sleeps")" = 2 ]
  rm -f "${FIXTURE}/app-pulse" "${FIXTURE}/sleeps"
  held 2
  healthy_boot 4
  run mirror check
  jq -e '.boot_stable and (.would_refuse | not)' <<<"$output"
  run mirror run
  [ "$status" -eq 0 ]
  [ "$(counted)" -eq 3 ]
}

@test "a confirmed hold still never overwrites the other slot before the boot proved stable" {
  run mirror confirm
  [ "$status" -eq 0 ]
  uptime_at 300
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-stability-pending* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-stability-pending* ]]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  [ -z "$(grep 'mark-bad' "${FIXTURE}/events")" ]
  uptime_at 700
  APP_INVOCATION=ffffffffffffffffffffffffffffffff run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  run stage_run
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "${FIXTURE}/state/kernel-state.json")" = staged ]
}

@test "stability is rechecked right before the other slot is marked bad" {
  run mirror confirm
  [ "$status" -eq 0 ]
  # The app is replaced after the first sample, between the gates and mark-bad.
  APP_REPLACED_AFTER=1 run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  # Kernel staging rechecks after its synced staging record: a refusal there
  # removes the record and leaves the other slot as it is.
  rm -f "${FIXTURE}/app-samples"
  APP_REPLACED_AFTER=1 run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  [ -z "$(grep 'mark-bad' "${FIXTURE}/events" 2>/dev/null)" ]
  rm -f "${FIXTURE}/app-samples"
  run stage_run
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "${FIXTURE}/state/kernel-state.json")" = staged ]
  # An earlier finished attempt's record comes back byte for byte.
  jq -c '.state = "succeeded"' "${FIXTURE}/state/kernel-state.json" >"${FIXTURE}/previous-state.json"
  cp "${FIXTURE}/previous-state.json" "${FIXTURE}/state/kernel-state.json"
  : >"${FIXTURE}/events"
  rm -f "${FIXTURE}/app-samples"
  APP_REPLACED_AFTER=1 run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* ]]
  cmp "${FIXTURE}/previous-state.json" "${FIXTURE}/state/kernel-state.json"
  [ -z "$(grep 'mark-bad' "${FIXTURE}/events")" ]
}

@test "a stage cancelled during the recheck's pulse wait restores the record, not the other slot" {
  run mirror confirm
  [ "$status" -eq 0 ]
  # A fresh pulse at the first gate; at the recheck after the staging record the
  # pulse is 20 s old (90 s watchdog), so the recheck waits, and TERM arrives.
  printf '699000000\n' >"${FIXTURE}/app-pulse"
  APP_WATCHDOG="1min 30s" APP_PULSE_AFTER=1:680000000 TERM_ON_SLEEP=1 run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *kernel_interrupted* ]]
  [ -s "${FIXTURE}/sleeps" ]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  [ -z "$(grep 'mark-bad' "${FIXTURE}/events" 2>/dev/null)" ]
  [ "$(cat "${FIXTURE}/eligibility")" = good ]
  [ "$(jq -r .status "${FIXTURE}/state/slot-overlay-B.json")" = confirmed ]
  # With an earlier finished record, that record comes back byte for byte,
  # also when its writer left no trailing newline (the CeraUI writer does not).
  rm -f "${FIXTURE}/app-samples" "${FIXTURE}/sleeps"
  run stage_run
  [ "$status" -eq 0 ]
  jq -cj '.state = "succeeded"' "${FIXTURE}/state/kernel-state.json" >"${FIXTURE}/previous-state.json"
  [ "$(tail -c1 "${FIXTURE}/previous-state.json")" = '}' ]
  cp "${FIXTURE}/previous-state.json" "${FIXTURE}/state/kernel-state.json"
  printf good >"${FIXTURE}/eligibility"
  : >"${FIXTURE}/events"
  rm -f "${FIXTURE}/app-samples"
  printf '699000000\n' >"${FIXTURE}/app-pulse"
  APP_WATCHDOG="1min 30s" APP_PULSE_AFTER=1:680000000 TERM_ON_SLEEP=1 run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *kernel_interrupted* ]]
  cmp "${FIXTURE}/previous-state.json" "${FIXTURE}/state/kernel-state.json"
  [ -z "$(grep 'mark-bad' "${FIXTURE}/events")" ]
  [ "$(cat "${FIXTURE}/eligibility")" = good ]
}

@test "the stability sample uses uptime read after systemd answered" {
  run mirror confirm
  [ "$status" -eq 0 ]
  # Pulse at 695 s against a 90 s watchdog (limit 55 s). The uptime read before
  # the query says 700 s; the query itself returns at 780 s.
  printf '695000000\n' >"${FIXTURE}/app-pulse"
  APP_WATCHDOG="1min 30s" APP_SAMPLE_UPTIME=780 run mirror observe
  [ "$status" -eq 75 ]
  [[ "$output" == *boot-unstable* && "$output" == *"missed its watchdog pulse"* ]]
  [ "$(counted)" -eq 0 ]
  # check never waits for the next pulse: one 25 s old is pending, not stable.
  uptime_at 700
  APP_WATCHDOG="1min 30s" APP_SAMPLE_UPTIME=720 run mirror check
  [ "$status" -eq 0 ]
  jq -e '(.boot_stable | not) and .refuse_reason == "boot-stability-pending"' <<<"$output"
  uptime_at 700
  printf '699000000\n' >"${FIXTURE}/app-pulse"
  APP_WATCHDOG="1min 30s" run mirror check
  [ "$status" -eq 0 ]
  jq -e '.boot_stable' <<<"$output"
}

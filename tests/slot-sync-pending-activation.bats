#!/usr/bin/env bats
# An unactivated install record on the other slot either refuses with a named,
# bounded reason or is mirrored over and recorded as consumed. Never forever.

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WORK="${BATS_TEST_TMPDIR}"
  source "${BATS_TEST_DIRNAME}/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  STAGE_FIXTURE_UNCONFIRMED=1 stage_fixture_reset
  # RAUC's mark-active sets the slot's activation stamp and count, nothing else
  # in slot_status; the fixture boot order is the booted slot first.
  cat >"${WORK}/mirror-rauc" <<'SH'
#!/bin/bash
activate() {
  jq -c --arg slot "$1" '.slots |= map(if has($slot) then .[$slot].slot_status |=
    (.activated = {"timestamp": "2026-12-19T09:00:00Z", "count": ((.activated.count // 0) + 1)}) else . end)' \
    "${FIXTURE}/rauc.json" >"${FIXTURE}/rauc.json.new" && mv "${FIXTURE}/rauc.json.new" "${FIXTURE}/rauc.json"
}
case "$*" in
  'status --detailed --output-format=json') cat "${FIXTURE}/rauc.json" ;;
  'status mark-bad other'|'status mark-good other') printf '%s\n' "$*" >>"${FIXTURE}/mirror-writes" ;;
  'status mark-active other')
    printf '%s\n' "$*" >>"${FIXTURE}/mirror-writes"
    [[ "${TERM_DURING_ACTIVATION:-0}" != 1 ]] || kill -TERM "${PPID}"
    activate rootfs.1 ;;
  'status mark-active booted')
    printf '%s\n' "$*" >>"${FIXTURE}/mirror-writes"
    activate rootfs.0 ;;
  *) exit 2 ;;
esac
SH
  chmod +x "${WORK}/mirror-rauc"
  printf '#!/bin/bash\n' >"${FIXTURE}/bin/logger"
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

# A RAUC 1.15 install clears the activation stamp, stamps the install and
# records its result ("ok" or "failed"; "pending" survives a crash mid-write).
other_installed() {
  edit_json "${FIXTURE}/rauc.json" ".slots[1][\"rootfs.1\"].slot_status |=
    (del(.activated) | .installed = {\"timestamp\": \"2026-12-18T10:00:00Z\", \"count\": 3} | .status = \"$1\")"
}

arm() { printf '%s' "$1" >"${FIXTURE}/state/activation-armed"; }

mirror() {
  RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync "${CERALIVE_SLOT_SYNC_LIB}" "$1"
}

check_field() {
  run mirror check
  [ "$status" -eq 0 ]
  jq -e "$1" <<<"$output"
}

consumed() {
  [ "$(cat "${FIXTURE}/mirror-writes")" = $'status mark-bad other\nstatus mark-good other\nstatus mark-active other\nstatus mark-active booted' ]
  check_field '.other_slot_disposition == "clean" and .other_slot_activated'
  jq -e '.slots[1]["rootfs.1"].slot_status.activated.timestamp > .slots[1]["rootfs.1"].slot_status.installed.timestamp' \
    "${FIXTURE}/rauc.json"
}

@test "a failed install is mirrored at once, without the fallback hold, and then reads as consumed" {
  other_installed failed
  check_field '.would_refuse == false and .other_slot_disposition == "failed-install"'
  [ ! -e "${FIXTURE}/state/healthy-boots-A" ]
  run mirror run
  [ "$status" -eq 0 ]
  [[ "$output" == *"failed install (rootfs.1 2026-12-18T10:00:00Z 3)"* ]]
  [[ "$output" == *"replaced the unactivated install record on rootfs.1"* ]]
  consumed
  [ "$(jq -r .target_slot "${CERALIVE_SYNC_RECEIPT_FILE}")" = rootfs.1 ]
}

@test "an install nothing armed is counted by observe, held for three healthy boots, then mirrored" {
  other_installed ok
  check_field '.refuse_reason == "fallback-hold" and .other_slot_disposition == "unarmed-install"'
  run mirror observe
  [ "$status" -eq 0 ]
  [[ "$output" == *"install nothing armed (rootfs.1 2026-12-18T10:00:00Z 3)"* ]]
  healthy_boot 2
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *"fallback-hold"* && "$output" == *"2/3 healthy boots"* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  healthy_boot 3
  run mirror run
  [ "$status" -eq 0 ]
  consumed
  rm "${FIXTURE}/mirror-writes"
  run mirror run
  [ "$status" -eq 0 ]
  [ "$(cat "${FIXTURE}/mirror-writes")" = $'status mark-bad other\nstatus mark-good other' ]
}

@test "an armed install refuses with its identity logged until the helper activates it" {
  other_installed ok
  arm 'rootfs.1 2026-12-18T10:00:00Z 3'
  check_field '.refuse_reason == "other-slot-pending-activation" and .other_slot_disposition == "armed-install"'
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *"armed install (rootfs.1 2026-12-18T10:00:00Z 3)"* ]]
  [[ "$output" == *"refuse: other-slot-pending-activation"* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  run mirror observe
  [ "$status" -eq 75 ]
  # The helper refuses a marker for another install, so it protects nothing.
  arm 'rootfs.1 2026-12-18T10:00:00Z 2'
  check_field '.refuse_reason == "fallback-hold" and .other_slot_disposition == "unarmed-install"'
  arm 'rootfs.1 2026-12-18T10:00:00Z 3'
  edit_json "${FIXTURE}/rauc.json" '.slots[1]["rootfs.1"].slot_status.activated = {"timestamp": "2026-12-18T22:00:00Z", "count": 3}'
  check_field '.other_slot_disposition == "clean" and .refuse_reason == "fallback-hold"'
}

@test "an install cut by a crash keeps RAUC's pending result and waits for the fallback hold" {
  other_installed pending
  check_field '.refuse_reason == "fallback-hold" and .other_slot_disposition == "unarmed-install"'
  run mirror confirm
  [ "$status" -eq 0 ]
  run mirror run
  [ "$status" -eq 0 ]
  consumed
}

@test "SIGTERM between the two activations waits until the booted slot is primary again" {
  other_installed failed
  run env TERM_DURING_ACTIVATION=1 RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync \
    "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 0 ]
  [[ "$output" == *"SIGTERM deferred until the booted slot is primary again"* ]]
  consumed
}

@test "a failed second activation is reported, never a silent success" {
  other_installed failed
  sed -i "s/^    activate rootfs.0 ;;/    exit 1 ;;/" "${WORK}/mirror-rauc"
  run mirror run
  [ "$status" -eq 1 ]
  [[ "$output" == *"mark-active booted failed (rc=1); rootfs.1 holds the verified mirror and may boot next"* ]]
}

@test "kernel staging refuses any unactivated install until a mirror records it as consumed" {
  other_installed failed
  run stage_run
  [ "$status" -eq 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  [ ! -e "${FIXTURE}/state/kernel-state.json" ]
  run mirror run
  [ "$status" -eq 0 ]
  run mirror confirm
  [ "$status" -eq 0 ]
  run stage_run
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "${FIXTURE}/state/kernel-state.json")" = staged ]
}

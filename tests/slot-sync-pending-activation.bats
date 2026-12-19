#!/usr/bin/env bats
# An unactivated install record on the other slot either refuses with a named,
# bounded reason or is invalidated before the mirror changes a byte and recorded
# as activated only after the mirror is verified. Never forever, never armable
# once the slot's bytes may change, and no power cut boots an unverified slot.

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WORK="${BATS_TEST_TMPDIR}"
  source "${BATS_TEST_DIRNAME}/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  STAGE_FIXTURE_UNCONFIRMED=1 stage_fixture_reset
  # RAUC 1.15 with boot-state-core: mark-bad drops the slot from the boot order,
  # mark-good appends it, and mark-active stamps its activation and moves it to
  # the front. The shell status carries the keys the activation helper reads.
  printf 'rootfs.0 rootfs.1\n' >"${FIXTURE}/boot-order"
  cat >"${WORK}/mirror-rauc" <<'SH'
#!/bin/bash
order() {
  local -a slots
  read -r -a slots <"${FIXTURE}/boot-order"
  case "$1" in
    remove) slots=($(printf '%s\n' "${slots[@]}" | grep -vx "$2")) ;;
    append) printf '%s\n' "${slots[@]}" | grep -qx "$2" || slots+=("$2") ;;
    front) slots=("$2" $(printf '%s\n' "${slots[@]}" | grep -vx "$2")) ;;
  esac
  printf '%s\n' "${slots[*]}" >"${FIXTURE}/boot-order"
  jq -c --arg primary "${slots[0]:-}" '.boot_primary = $primary' "${FIXTURE}/rauc.json" >"${FIXTURE}/rauc.json.new" \
    && mv "${FIXTURE}/rauc.json.new" "${FIXTURE}/rauc.json"
}
activate() {
  jq -c --arg slot "$1" --arg stamp "${ACTIVATION_STAMP:-2026-12-19T09:00:00Z}" '.slots |= map(if has($slot) then .[$slot].slot_status |=
    (.activated = {"timestamp": $stamp, "count": ((.activated.count // 0) + 1)}) else . end)' \
    "${FIXTURE}/rauc.json" >"${FIXTURE}/rauc.json.new" && mv "${FIXTURE}/rauc.json.new" "${FIXTURE}/rauc.json"
  order front "$1"
}
shell_status() {
  jq -r 'def q: "'"'"'" + (. // "" | tostring) + "'"'"'";
    [.slots[] | to_entries[0]] as $s
    | "RAUC_SYSTEM_BOOTED_BOOTNAME=\(.booted | q)",
      "RAUC_BOOT_PRIMARY=\(.boot_primary | q)",
      "RAUC_SYSTEM_SLOTS=\([$s[].key] | join(" ") | q)",
      "RAUC_SLOTS=\([range(1; ($s | length) + 1) | tostring] | join(" ") | q)",
      ($s | to_entries[] | (.key + 1 | tostring) as $i | .value.value as $v
        | "RAUC_SLOT_BOOTNAME_\($i)=\($v.bootname | q)",
          "RAUC_SLOT_STATE_\($i)=\($v.state | q)",
          "RAUC_SLOT_STATUS_STATUS_\($i)=\($v.slot_status.status | q)",
          "RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_\($i)=\($v.slot_status.installed.timestamp | q)",
          "RAUC_SLOT_STATUS_INSTALLED_COUNT_\($i)=\($v.slot_status.installed.count | q)",
          "RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_\($i)=\($v.slot_status.activated.timestamp | q)")' \
    "${FIXTURE}/rauc.json"
}
case "$*" in
  'status --detailed --output-format=json') cat "${FIXTURE}/rauc.json"; exit 0 ;;
  'status --detailed --output-format=shell') shell_status; exit 0 ;;
esac
printf '%s\n' "$*" >>"${FIXTURE}/mirror-writes"
# CRASH_AFTER=<n>: power is cut right after the n-th selector write lands.
if [[ -n "${CRASH_AFTER:-}" && "$(wc -l <"${FIXTURE}/mirror-writes")" -eq "${CRASH_AFTER}" ]]; then
  trap 'kill -KILL "${PPID}"' EXIT
fi
case "$*" in
  'status mark-bad other') order remove rootfs.1 ;;
  'status mark-good other') order append rootfs.1 ;;
  'status mark-active other')
    # The unit stops its whole control group; this client must outlive that.
    [[ "${TERM_DURING_ACTIVATION:-0}" != 1 ]] || kill -TERM "${PPID}" "$$"
    activate rootfs.1 ;;
  'status mark-active booted') activate rootfs.0 ;;
  *) exit 2 ;;
esac
SH
  chmod +x "${WORK}/mirror-rauc"
  mkdir -p "${WORK}/helper-bin"
  ln -s "${WORK}/mirror-rauc" "${WORK}/helper-bin/rauc"
  printf '#!/bin/bash\n' >"${FIXTURE}/bin/logger"
  chmod +x "${FIXTURE}/bin/logger"
  export CERALIVE_STREAMING_MARKER="${FIXTURE}/streaming"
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

# The real activation helper, against the same RAUC record.
helper() {
  PATH="${WORK}/helper-bin:${PATH}" bash "${REPO}/mkosi/runtime/ceralive-rauc-activate.sh" "$@"
}

mirror() {
  RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync "${CERALIVE_SLOT_SYNC_LIB}" "$1"
}

check_field() {
  run mirror check
  [ "$status" -eq 0 ]
  jq -e "$1" <<<"$output"
}

MARKER_ID='rootfs.1 2026-12-18T10:00:00Z 3'

consumed() {
  [ "$(cat "${FIXTURE}/mirror-writes")" = $'status mark-bad other\nstatus mark-good other\nstatus mark-active other\nstatus mark-active booted' ]
  [ ! -e "${FIXTURE}/state/slot-sync-invalidated" ]
  [ "$(jq -r .target_slot "${CERALIVE_SYNC_RECEIPT_FILE}")" = rootfs.1 ]
  [ "$(cat "${FIXTURE}/boot-order")" = 'rootfs.0 rootfs.1' ]
  check_field '.other_slot_disposition == "clean" and .other_slot_activated'
  jq -e '.boot_primary == "rootfs.0" and .slots[1]["rootfs.1"].slot_status.activated.timestamp > .slots[1]["rootfs.1"].slot_status.installed.timestamp' \
    "${FIXTURE}/rauc.json"
}

@test "a failed install is mirrored at once, without the fallback hold, and then reads as consumed" {
  other_installed failed
  check_field '.would_refuse == false and .other_slot_disposition == "failed-install"'
  [ ! -e "${FIXTURE}/state/healthy-boots-A" ]
  run mirror run
  [ "$status" -eq 0 ]
  [[ "$output" == *"failed install (rootfs.1 2026-12-18T10:00:00Z 3)"* ]]
  [[ "$output" == *"recorded the install on rootfs.1 (rootfs.1 2026-12-18T10:00:00Z 3) as invalidated before overwriting it"* ]]
  [[ "$output" == *"recorded the replaced install on rootfs.1 as activated; booted slot stays primary"* ]]
  consumed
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

@test "an interrupted mirror leaves nothing the activation helper will arm, and the next run finishes it" {
  other_installed ok
  # Isolate the RAUC record: no stale overlay may be what stops the helper.
  rm "${FIXTURE}/state/slot-overlay-B.json"
  run helper --arm
  [ "$status" -eq 0 ]
  run helper --disarm
  [ "$status" -eq 0 ]
  run mirror confirm
  [ "$status" -eq 0 ]
  printf '#!/bin/bash\nkill -TERM "${PPID}"\nsleep 5\n' >"${WORK}/rsync-interrupted"
  chmod +x "${WORK}/rsync-interrupted"
  run env RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN="${WORK}/rsync-interrupted" "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 143 ]
  [[ "$output" == *"SIGTERM received — aborting; target slot stays bad"* ]]
  [ "$(cat "${FIXTURE}/boot-order")" = rootfs.0 ]
  [ "$(cat "${FIXTURE}/state/slot-sync-invalidated")" = "${MARKER_ID}" ]
  run helper --arm
  [ "$status" -eq 1 ]
  [[ "$output" == *"slot-sync began overwriting this install; nothing to activate"* ]]
  [ ! -e "${FIXTURE}/state/activation-armed" ]
  # Even a matching arm cannot select it, at shutdown or by the escalation.
  arm "${MARKER_ID}"
  for action in --stop --now; do
    run helper "${action}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"slot-sync began overwriting this install; nothing to activate"* ]]
  done
  rm "${FIXTURE}/state/activation-armed"
  [ "$(cat "${FIXTURE}/boot-order")" = rootfs.0 ]
  check_field '.would_refuse == false and .other_slot_disposition == "invalidated-install"'
  rm "${FIXTURE}/mirror-writes"
  run mirror run
  [ "$status" -eq 0 ]
  [[ "$output" == *"an earlier mirror began overwriting (rootfs.1 2026-12-18T10:00:00Z 3)"* ]]
  consumed
}

@test "power cut after each selector write never boots an unverified slot or leaves it armable" {
  local n order
  for n in 1 2 3 4; do
    STAGE_FIXTURE_UNCONFIRMED=1 stage_fixture_reset
    printf 'rootfs.0 rootfs.1\n' >"${FIXTURE}/boot-order"
    rm -f "${FIXTURE}/mirror-writes" "${FIXTURE}/state/slot-sync-invalidated" "${FIXTURE}/state/slot-overlay-B.json"
    healthy_boot 1
    other_installed ok
    run mirror confirm
    [ "$status" -eq 0 ]
    run env CRASH_AFTER="$n" RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync "${CERALIVE_SLOT_SYNC_LIB}" run
    [ "$status" -eq 137 ]
    [ "$(wc -l <"${FIXTURE}/mirror-writes")" -eq "$n" ]
    order="$(cat "${FIXTURE}/boot-order")"
    # rootfs.1 may boot only once it holds the verified mirror.
    if [[ " ${order} " == *" rootfs.1 "* ]]; then
      [ "$(jq -r .target_slot "${CERALIVE_SYNC_RECEIPT_FILE}")" = rootfs.1 ]
    fi
    run helper --arm
    [ "$status" -eq "$(( n == 1 ? 0 : 1 ))" ]
    case "$n" in
      # Cut before the marker: not one byte changed, so the install may still be armed.
      1) [ "${order}" = rootfs.0 ]
         [ ! -e "${FIXTURE}/state/slot-sync-invalidated" ]
         [ "$(cat "${CERALIVE_SYNC_RECEIPT_FILE}")" = '{"old":"receipt"}' ]
         helper --disarm ;;
      2) [ "${order}" = 'rootfs.0 rootfs.1' ]
         [[ "$output" == *"slot-sync began overwriting this install"* ]] ;;
      # The verified mirror is primary until mark-active booted runs.
      3) [ "${order}" = 'rootfs.1 rootfs.0' ]
         [[ "$output" == *"primary/booted rootfs mismatch"* ]] ;;
      4) [ "${order}" = 'rootfs.0 rootfs.1' ]
         [[ "$output" == *"already activated; no pending install"* ]] ;;
    esac
    # The next run always completes, without waiting for another hold.
    rm "${FIXTURE}/mirror-writes"
    [ "$n" -ne 1 ] || { run mirror confirm; [ "$status" -eq 0 ]; }
    run mirror run
    [ "$status" -eq 0 ]
    [ "$(cat "${FIXTURE}/boot-order")" = 'rootfs.0 rootfs.1' ]
    jq -e '.boot_primary == "rootfs.0"' "${FIXTURE}/rauc.json"
    [ ! -e "${FIXTURE}/state/slot-sync-invalidated" ]
    check_field '.other_slot_disposition == "clean"'
  done
}

@test "SIGTERM to the whole group while recording the activation completes both RAUC calls" {
  other_installed failed
  run env TERM_DURING_ACTIVATION=1 RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync \
    "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 143 ]
  [[ "$output" == *"SIGTERM received while recording the activation; rootfs.1 holds the verified mirror"* ]]
  consumed
}

@test "a clock behind the install stamp keeps the install invalidated and never blocks the next mirror" {
  other_installed ok
  rm "${FIXTURE}/state/slot-overlay-B.json"
  run mirror confirm
  [ "$status" -eq 0 ]
  run env ACTIVATION_STAMP=2026-12-18T09:00:00Z RAUC_BIN="${WORK}/mirror-rauc" RSYNC_BIN=/usr/bin/rsync \
    "${CERALIVE_SLOT_SYNC_LIB}" run
  [ "$status" -eq 0 ]
  [[ "$output" == *"is the clock behind the install stamp?"* ]]
  [ "$(cat "${FIXTURE}/boot-order")" = 'rootfs.0 rootfs.1' ]
  [ "$(cat "${FIXTURE}/state/slot-sync-invalidated")" = "${MARKER_ID}" ]
  run helper --arm
  [ "$status" -eq 1 ]
  [[ "$output" == *"slot-sync began overwriting this install"* ]]
  check_field '.would_refuse == false and .other_slot_disposition == "invalidated-install"'
}

@test "an activation in progress makes the mirror refuse instead of racing the arm" {
  other_installed ok
  run mirror confirm
  [ "$status" -eq 0 ]
  run flock -x "${CERALIVE_ACTIVATION_LOCK}" bash -c \
    'RAUC_BIN="$1" RSYNC_BIN=/usr/bin/rsync "${CERALIVE_SLOT_SYNC_LIB}" run' _ "${WORK}/mirror-rauc"
  [ "$status" -eq 75 ]
  [[ "$output" == *"refuse: activation-lock-busy"* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
  check_field '.other_slot_disposition == "unarmed-install"'
}

@test "an unreadable activation marker refuses rather than mirroring a possibly armed install" {
  other_installed ok
  run mirror confirm
  [ "$status" -eq 0 ]
  mkdir "${FIXTURE}/state/activation-armed"
  run mirror run
  [ "$status" -eq 75 ]
  [[ "$output" == *"refuse: activation-marker-unreadable"* ]]
  [ ! -e "${FIXTURE}/mirror-writes" ]
}

@test "a failed activation after the mirror is reported, and only the verified mirror can boot" {
  other_installed failed
  sed -i "s/^  'status mark-active booted') activate rootfs.0 ;;/  'status mark-active booted') exit 1 ;;/" "${WORK}/mirror-rauc"
  run mirror run
  [ "$status" -eq 1 ]
  [[ "$output" == *"mark-active booted failed (rc=1); rootfs.1 holds the verified mirror and may boot next"* ]]
  [ "$(cat "${FIXTURE}/boot-order")" = 'rootfs.1 rootfs.0' ]
  [ "$(jq -r .target_slot "${CERALIVE_SYNC_RECEIPT_FILE}")" = rootfs.1 ]
}

@test "an unreadable invalidation marker stops the helper and only loses slot-sync's shortcut" {
  other_installed ok
  rm "${FIXTURE}/state/slot-overlay-B.json"
  mkdir "${FIXTURE}/state/slot-sync-invalidated"
  run helper --arm
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read slot-sync invalidation marker"* ]]
  check_field '.refuse_reason == "fallback-hold" and .other_slot_disposition == "unarmed-install"'
}

@test "kernel staging refuses any unactivated install until a mirror records it as activated" {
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

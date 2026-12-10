#!/usr/bin/env bash
set -uo pipefail

STATE_DIR="${CERALIVE_ACTIVATION_STATE_DIR:-${CERALIVE_UPDATE_STATE_DIR:-/data/ceralive/update-state}}"
ARMED="${STATE_DIR}/activation-armed"
TAKEN_BACK="${STATE_DIR}/activation-taken-back"
STREAMING="${CERALIVE_STREAMING_MARKER:-/run/ceralive/streaming}"
LOCK="${CERALIVE_ACTIVATION_LOCK:-/run/lock/ceralive-rauc-activate.lock}"

log() { printf 'ceralive-rauc-activate: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

state_lib="$(dirname "${BASH_SOURCE[0]}")/ceralive-kernel-state-lib.sh"
[[ -f "${state_lib}" ]] || state_lib=/usr/lib/ceralive/ceralive-kernel-state-lib.sh
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-${state_lib}}"

[[ $# -le 1 ]] || die 'usage: ceralive-rauc-activate [--arm|--disarm|--take-back|--now]'
action="${1:---stop}"
case "$action" in --arm|--disarm|--take-back|--now|--stop) ;; *) die "invalid action: $action" ;; esac
[[ $(id -u) -eq 0 ]] || die 'root is required (use systemctl start ceralive-rauc-arm@<action>.service)'

exec {lock_fd}>"$LOCK" || die 'cannot open activation lock'
flock -w 10 "$lock_fd" || die 'cannot acquire activation lock'
kernel_load_state "${STATE_DIR}" || die 'invalid kernel state'

if [[ "$action" == --disarm ]]; then
  if [[ "${KERNEL_STATE}" == armed ]]; then
    kernel_transition staged || die 'cannot disarm kernel state'
  fi
  rm -f -- "$ARMED" || die 'cannot remove activation marker'
  log 'activation disarmed'
  exit 0
fi
if [[ "$action" == --stop && ! -f "$ARMED" ]]; then
  exit 0
fi
if [[ -e "$STREAMING" ]]; then
  if [[ "$action" == --stop ]]; then
    log 'streaming still present: deferring activation'
    exit 0
  fi
  [[ "$action" == --arm || "$action" == --take-back ]] || die 'streaming still present: activation refused'
fi

if [[ "$action" == --take-back ]]; then
  operation=$(busctl get-property de.pengutronix.rauc / de.pengutronix.rauc.Installer Operation) \
    || die 'RAUC operation unavailable'
  [[ "$operation" == 's "idle"' ]] || die 'RAUC operation is busy'
fi

# The asynchronous unit can outlive its caller. Bind the write-ahead intent
# to the still-present receipt and the current RAUC install before disarming.
assert_take_back_receipt() {
  local receipt intent identity field
  for field in os-staged.json os-taken-back.json; do
    [[ -f "${STATE_DIR}/$field" && ! -L "${STATE_DIR}/$field" ]] || die 'invalid OS take-back state file'
  done
  receipt=$(<"${STATE_DIR}/os-staged.json") || die 'staged OS receipt unavailable'
  intent=$(<"${STATE_DIR}/os-taken-back.json") || die 'OS take-back intent unavailable'
  kernel_json_valid "$receipt" && kernel_json_valid "$intent" || die 'invalid OS take-back state'
  for field in channel version; do
    [[ -n $(kernel_json_string "$receipt" "$field") &&
      $(kernel_json_string "$receipt" "$field") == "$(kernel_json_string "$intent" "$field")" ]] \
      || die 'take-back intent differs from the staged receipt'
  done
  [[ "$receipt" =~ \"stagedAt\"[[:space:]]*:[[:space:]]*([0-9]+)[[:space:]]*[,}] ]] &&
    [[ "$intent" =~ \"stagedAt\"[[:space:]]*:[[:space:]]*${BASH_REMATCH[1]}[[:space:]]*[,}] ]] \
    || die 'take-back intent differs from the staged receipt'
  identity=$(kernel_json_object "$receipt" installedImage) || true
  if [[ -z "$identity" ]]; then
    [[ $(kernel_json_string "$intent" installKey) == "$arm_identity" &&
      ${bundle_versions[$other_idx]:-} == "$(kernel_json_string "$receipt" version)" ]] \
      || die 'staged OS install identity unavailable'
    return 0
  fi
  [[ $(kernel_json_string "$identity" slot) == "$other" &&
    $(kernel_json_string "$identity" installedAt) == "$stamp" &&
    "$identity" =~ \"installedCount\"[[:space:]]*:[[:space:]]*${count}[[:space:]]*[,}] ]] \
    || die 'staged OS receipt differs from the pending install'
}

# The pinned RAUC 1.15.2 reports per-slot install/activation timestamps in the detailed
# shell status. Never source that output: slot metadata may contain bundle text.
status="$(rauc status --detailed --output-format=shell)" || die 'RAUC status unavailable'
declare -A bootnames=() states=() installed=() installed_counts=() activated=() install_results=() bundle_versions=()
primary='' booted='' slot_names='' slot_indexes=''
while IFS= read -r line; do
  key="${line%%=*}"
  value="${line#*=}"
  case "$key" in
    RAUC_BOOT_PRIMARY|RAUC_SYSTEM_BOOTED_BOOTNAME|RAUC_SYSTEM_SLOTS|RAUC_SLOTS|\
    RAUC_SLOT_BOOTNAME_*|RAUC_SLOT_STATE_*|RAUC_SLOT_STATUS_STATUS_*|RAUC_SLOT_STATUS_BUNDLE_VERSION_*|\
    RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*|RAUC_SLOT_STATUS_INSTALLED_COUNT_*|RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) ;;
    *) continue ;;
  esac
  [[ "$value" == "'"*"'" && ${#value} -ge 2 ]] || die "invalid RAUC shell value for $key"
  value="${value:1:${#value}-2}"
  [[ "$value" != *"'"* ]] || die "unsupported RAUC shell quoting in $key"
  case "$key" in
    RAUC_BOOT_PRIMARY) primary="$value" ;;
    RAUC_SYSTEM_BOOTED_BOOTNAME) booted="$value" ;;
    RAUC_SYSTEM_SLOTS) slot_names="$value" ;;
    RAUC_SLOTS) slot_indexes="$value" ;;
    RAUC_SLOT_BOOTNAME_*) bootnames["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATE_*) states["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_STATUS_*) install_results["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_BUNDLE_VERSION_*) bundle_versions["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*) installed["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_INSTALLED_COUNT_*) installed_counts["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) activated["${key##*_}"]="$value" ;;
  esac
done <<<"$status"

[[ -n "$primary" && -n "$booted" ]] || die 'RAUC booted/primary identity missing'
read -r -a names <<<"$slot_names"
read -r -a indexes <<<"$slot_indexes"
[[ ${#names[@]} -eq ${#indexes[@]} && ${#names[@]} -gt 0 ]] || die 'RAUC slot indexes/names mismatch'
booted_name='' other='' other_idx='' rootfs_count=0
for position in "${!names[@]}"; do
  idx="${indexes[$position]}"
  [[ "$idx" =~ ^[1-9][0-9]*$ ]] || die 'invalid RAUC slot index'
  [[ "${names[$position]}" == rootfs.* ]] || continue
  [[ -n "${bootnames[$idx]:-}" ]] || die 'RAUC rootfs bootname missing'
  rootfs_count=$((rootfs_count + 1))
  if [[ "${bootnames[$idx]}" == "$booted" ]]; then
    booted_name="${names[$position]}"
  else
    other="${names[$position]}"
    other_idx="$idx"
    [[ "${states[$idx]:-}" == inactive ]] || die 'other rootfs is not inactive'
  fi
done
[[ "$rootfs_count" == 2 && "$booted_name" == "$primary" && -n "$other_idx" ]] \
  || die 'RAUC primary/booted rootfs mismatch or not exactly two bootable slots'

kernel_pending=0
case "${KERNEL_STATE}" in
  staged|armed)
    [[ "${KERNEL_TARGET}" == "${bootnames[$other_idx]}" && "${KERNEL_BOOTED}" == "${booted}" ]] \
      || die 'kernel target differs from inactive slot'
    kernel_overlay_matches "${STATE_DIR}/slot-overlay-${KERNEL_TARGET}.json" pending \
      || die 'kernel overlay does not match staged attempt'
    kernel_pending=1 ;;
  staging|activating|activated) die 'kernel transaction is not ready for activation' ;;
esac
if [[ "${kernel_pending}" == 0 && -e "${STATE_DIR}/slot-overlay-${bootnames[$other_idx]}.json" ]]; then
  die 'other slot has no staged kernel identity'
fi

if [[ "${kernel_pending}" == 0 ]]; then
  stamp="${installed[$other_idx]:-}"
  previous="${activated[$other_idx]:-}"
  if [[ -z "$stamp" ]]; then
    [[ "$action" == --arm || "$action" == --take-back ]] && die 'no installed other rootfs'
    log 'no installed other rootfs: activation deferred'
    exit 0
  fi
  install_epoch="$(rauc_activation_stamp "$stamp")" || die 'invalid RAUC installed timestamp'
  activation_epoch=''
  if [[ -n "$previous" ]]; then
    activation_epoch="$(rauc_activation_stamp "$previous")" || die 'invalid RAUC activated timestamp'
  fi
  if [[ -n "$activation_epoch" && ! "$install_epoch" > "$activation_epoch" ]]; then
    [[ "$action" == --arm || "$action" == --take-back ]] && die 'other rootfs already activated; no pending install'
    log 'other rootfs has no unactivated install'
    exit 0
  fi
  # RAUC timestamps failed writes, and two installs can share a timestamp.
  [[ "${install_results[$other_idx]:-}" == ok ]] || die 'other rootfs has no successful installation result'
  count="${installed_counts[$other_idx]:-}"
  [[ "$count" =~ ^[1-9][0-9]*$ ]] || die 'invalid RAUC installed count'
  arm_identity="$other $stamp $count"
else
  # Kernel arms keep the attempt and target in their validated state and overlay.
  arm_identity=''
fi

if [[ "$action" == --take-back ]]; then
  [[ "$kernel_pending" == 0 ]] || die 'OS take-back cannot disarm a kernel update'
  assert_take_back_receipt
  kernel_atomic_write "$TAKEN_BACK" "$arm_identity" || die 'cannot persist OS take-back'
  rm -f -- "$ARMED" || die 'cannot remove activation marker'
  "${SYNC_BIN:-sync}" "$STATE_DIR" || die 'cannot sync activation marker removal'
  log "took back pending $other"
  exit 0
fi
if [[ "$kernel_pending" == 0 && ( -e "$TAKEN_BACK" || -L "$TAKEN_BACK" ) ]]; then
  [[ -f "$TAKEN_BACK" && ! -L "$TAKEN_BACK" ]] || die 'invalid OS take-back marker'
  cancelled_identity=$(<"$TAKEN_BACK") || die 'cannot read OS take-back marker'
  [[ "$cancelled_identity" != "$arm_identity" ]] || die 'the pending install was taken back'
fi

if [[ "$action" == --arm ]]; then
  install -d -m 0750 "$STATE_DIR" || die 'cannot create activation state directory'
  if [[ "${kernel_pending}" == 1 ]]; then
    kernel_transition armed || die 'cannot persist armed kernel state'
  fi
  kernel_atomic_write "$ARMED" "$arm_identity" || die 'cannot persist activation marker'
  log "armed pending $other"
  exit 0
fi
if [[ -f "$ARMED" ]]; then
  armed_identity=$(<"$ARMED") || die 'cannot read activation marker'
  [[ "$armed_identity" == "$arm_identity" ]] || die 'activation marker does not match this install; arm it again'
elif [[ -e "$ARMED" || -L "$ARMED" || "$action" != --now || "$kernel_pending" != 1 || "$KERNEL_STATE" != armed ]]; then
  die 'activation is not armed'
fi
[[ ! -e "$STREAMING" ]] || die 'streaming began during activation check'
if [[ "${kernel_pending}" == 1 ]]; then
  boot_id="$(<"${CERALIVE_HEALTHCHECK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}")" \
    || die 'cannot read activation boot identity'
  kernel_uuid_valid "${boot_id}" || die 'invalid activation boot identity'
  kernel_transition activating "" "${boot_id}" || die 'cannot persist activating kernel state'
fi
rauc status mark-active other || die 'RAUC mark-active other failed'
if [[ "${kernel_pending}" == 1 ]]; then
  kernel_transition activated || die 'cannot persist activated kernel state'
fi
rm -f -- "$ARMED" || die 'marked active but failed to disarm; inspect RAUC state'
log "activated staged $other ($action); no reboot requested"

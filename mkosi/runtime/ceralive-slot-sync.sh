#!/bin/bash
#
# ceralive-slot-sync.sh — verified local mirror of the healthy running slot into
# the other (lagged) slot (task 26, Metis G3/G4/G14).
#
# WHY THIS EXISTS: RAUC's own A/B model only knows about slots it wrote through
# `rauc install`. Every OTHER way a slot's content can legitimately fall behind
# the booted one — an apt package update on the running slot, a manual package
# pin change, anything CeraUI's software-update path does — leaves the OTHER
# slot silently stale. If that stale slot is ever activated (rollback, a bench
# A/B flip, an operator mistake) it boots an OLD, unpatched image. This script
# closes that gap by RSYNC-MIRRORING the booted slot's verified content onto the
# other slot, entirely locally (no network, no RAUC bundle, no `rauc install`),
# gated on the booted slot's content having survived a reboot and a healthcheck
# (G3 "lagged mirror" — see the healthy-state.json gate below).
#
# THIS IS NOT A RAUC INSTALL. RAUC never writes an OS bundle here; we bypass its
# install path entirely and drive its slot bookkeeping directly (`rauc status
# mark-bad/mark-good other`) so the SAME state machine every other RAUC
# consumer already trusts also governs a slot this script wrote.
#
# SUBCOMMANDS:
#   check   — print the current value of every gate input as JSON and exit 0.
#             Read-only: takes no locks, mounts nothing, changes nothing. This
#             is what an operator or CeraUI calls to see WHY a sync would (or
#             would not) be refused, without triggering one.
#   run     — take both locks, evaluate every gate, and on unanimous pass
#             perform the actual mirror. Refuses (exit 75, named reason) on the
#             first failing gate; performs full read-verified, fail-closed
#             mirror otherwise.
#
#   observe — record a healthy boot without mirroring (run by
#             ceralive-slot-sync-observe.timer ten minutes into the boot).
#   confirm — root-only acknowledgement of the current slot generation.
#             Takes both locks and requires every preceding gate to pass.
#             Allows a subsequent mirror or kernel stage without copying now.
#
# REFUSAL GATES (every one must pass before mirroring):
#   1. /run/ceralive/partlabel-guard.failed exists (the boot healthcheck's own
#      partition-safety observation; the same file ceralive-healthcheck.sh
#      writes and reads).
#   2. `dpkg --audit` is non-empty (a half-configured package database must
#      never be mirrored onto the other slot).
#   3. RAUC `Operation` != idle (via busctl; a real install/streaming operation
#      is in progress and must never race a local mirror).
#   4. the OTHER (non-booted) rootfs-class slot holds an ARMED pending install
#      (from `rauc status --detailed --output-format=json`: an `installed`
#      record without an `activated` one, and an activation-armed marker that
#      names exactly that install). A genuine pending OTA is staged there and
#      must never be silently overwritten by a mirror. The refusal ends when
#      the activation helper selects the slot at an idle shutdown (or CeraUI's
#      escalation does). An install nothing can activate is never a reason to
#      refuse forever: see classify_other_slot for the failed and unarmed cases.
#      `run`, `observe` and `confirm` also refuse activation-lock-busy while the
#      helper holds its lock, and activation-marker-unreadable for a marker
#      that exists but cannot be read.
#   5. rauc-hawkbit-updater.service is active (an automatic OTA install may be
#      staging into the very slot this script is about to overwrite).
#   6. healthy-state.json does not match the CURRENT boot_id + dpkg status
#      sha256 + build_id (the G3 lagged-mirror gate: only a state that has
#      already survived a reboot and the boot healthcheck may ever be mirrored
#      — an absent or stale healthy-state.json refuses closed).
#
#   7. boot-stability-pending / boot-unstable: the boot has been up less than
#      ten minutes, or the app invocation the healthcheck confirmed has since
#      crashed, restarted or stopped its watchdog pulse (gate_boot_stable).
#      Applies to run, observe and kernel staging; only such a boot is counted.
#
#   8. fallback-hold: after a bundle install, retain the other slot until
#      three distinct healthy boots have been observed or support confirms.
#      A failed install has already destroyed that fallback, so it skips this.
#
# RAUC METADATA AFTER A MIRROR: RAUC has no interface to rewrite a slot's
# bundle record, so bundle version/build/hash, checksum and status keep naming
# the last bundle RAUC wrote there. The sync receipt is the authority for what
# the slot holds (CeraUI overlays its image_version). What must not stay stale
# is the PENDING state. Before a mirror touches a slot with an unactivated
# install record, slot-sync writes that install's identity to
# `slot-sync-invalidated` (atomic, fsynced, under the activation helper's
# lock); the helper refuses to arm or activate that identity, so an interrupted
# mirror is never selected as the bundle. RAUC's boot selection is not touched
# until the mirror is verified and marked good: only then does slot-sync run
# `mark-active other` then `mark-active booted`, so the record reads as
# consumed (activated at or after installed), and remove the marker. Power loss
# between those two calls boots the verified mirror of the healthy slot, never
# the overwritten install.
#
# LOCK ORDER (for commands that write state, both `flock -n`, both held for the whole operation):
#   1. /run/lock/ceralive-update.lock  — the SAME lock /usr/local/bin/ceralive-
#      update takes, so a local mirror and a real bundle install can never race.
#   2. /var/lib/dpkg/lock-frontend      — so a concurrent apt/dpkg transaction on
#      the booted slot cannot mutate package state mid-mirror.
#   3. /run/lock/ceralive-rauc-activate.lock — the activation helper's lock,
#      taken by gate 4 (`run`/`observe`, `flock -n`) and released once the
#      install is recorded as invalidated, just before the destructive mirror.
#
# THE NON-RECURSIVE BIND MOUNT (why `mount --bind`, never `--rbind`): the FAT
# `/boot` partition is mounted OVER an ext4 `/boot` directory that also exists
# on the root filesystem itself (mkosi/platform/boot/install-boot.sh:171-180).
# A recursive bind would carry that FAT submount into the source view, so a
# rsync of "/boot" would copy FAT content back onto the target's own ext4
# `/boot` — exactly backwards, and it would also shadow the ext4-level content
# a plain (non-recursive) bind exposes instead: `mount --bind <root>
# /run/ceralive/slot-sync/source` gives a NEW vfsmount over `<root>`'s dentry
# tree with NO submounts carried over, so `/run/ceralive/slot-sync/source/boot`
# resolves to the ROOT FILESYSTEM'S OWN (ext4) `/boot` directory — the same
# mechanism that also lets the ext4-level `/dev` be seen instead of whatever the
# running system's devtmpfs currently shows there.
#
# `--checksum` IS MANDATORY, not an optimisation flag: this image's build is
# `SOURCE_DATE_EPOCH`-normalized, so two files across a rebuild can legitimately
# share the exact same size AND mtime while differing in content. rsync's
# default "quick check" (size+mtime only) would silently SKIP such a file, and
# a slot-sync that can silently skip a changed file is not a mirror.
#
# `/dev/*` is excluded like `/proc/*`/`/sys/*`/`/run/*` EXCEPT the handful of
# conventional static device special files a minimal Debian rootfs may bake at
# the ext4 level (POSIX-required nodes, never devtmpfs's live population, which
# the non-recursive bind above never exposes in the first place). These are
# admitted via explicit `--include=` rules placed BEFORE `--exclude-from=` on
# the rsync command line, since a plain `--exclude-from` file cannot itself
# express an include-override.
#
# `dpkg --verify` comparison: "IDENTICAL", not "empty" — the image legitimately
# modifies some conffiles in normal operation, so a clean `dpkg --verify` on a
# healthy system is not necessarily empty. What must be identical is the
# post-mirror OUTPUT on both sides: if rsync faithfully mirrored the content,
# `dpkg --verify` run against each root reports the exact same findings. The
# comparison is filtered through /usr/lib/ceralive/prune-paths.list (todo 29)
# when that file exists; its absence is a safe no-op (compare raw output).
#
# Before mounting the already-bad TARGET, clear our stale mounts, refuse if it is
# still mounted anywhere and repair it with `e2fsck -fy`. A crash can leave
# orphan-list metadata that rsync cannot fix. Only repair rc 0/1 permits copying.
# The final unmounted `e2fsck -fn` still independently verifies the mirrored result.
#
# SIGTERM: unmount whatever is mounted, leave the target slot marked BAD (it
# was marked bad at the very start, before anything destructive happened), and
# exit 143. `mark-good` is the LAST thing this script ever does — every other
# exit path, by construction, leaves the target un-confirmed.
#
# This is a standalone DEVICE script: `device-daemon` shell profile (see
# docs/shell-profiles.md) — no `set -e` (every check is evaluated explicitly so
# a single failing probe never aborts a decision the script needs to make about
# WHY it failed), self-contained log()/die(), no dependency on the repo's lib/.
#
# shellcheck shell=bash
# allow: SIZE_OK — standalone device mirror transaction shares gate, lock and trap state; repository libraries are unavailable on-device.

set -uo pipefail

# Also sourced by kernel staging for the shared preflight gates.
# shellcheck source=mkosi/runtime/ceralive-slot-mirror-lib.sh
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/ceralive-slot-mirror-lib.sh" ]]; then
  source "$(dirname "${BASH_SOURCE[0]}")/ceralive-slot-mirror-lib.sh"
else
  source "${CERALIVE_SLOT_MIRROR_LIB:-/usr/lib/ceralive/ceralive-slot-mirror-lib.sh}"
fi
state_lib="$(dirname "${BASH_SOURCE[0]}")/ceralive-kernel-state-lib.sh"
[[ -f "${state_lib}" ]] || state_lib=/usr/lib/ceralive/ceralive-kernel-state-lib.sh
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-${state_lib}}"

PROG="ceralive-slot-sync"

# --- config: overridable for the offline/loop-mounted test harness -----------
LOCK_UPDATE="${CERALIVE_UPDATE_LOCK_PATH:-/run/lock/ceralive-update.lock}"
LOCK_DPKG_FRONTEND="${CERALIVE_DPKG_LOCK_FRONTEND:-/var/lib/dpkg/lock-frontend}"
PARTLABEL_FAILURE="${CERALIVE_PARTLABEL_FAILURE:-/run/ceralive/partlabel-guard.failed}"
DATA_ROOT="${CERALIVE_SLOT_SYNC_DATA_ROOT:-/data}"
UPDATE_STATE_DIR="${CERALIVE_UPDATE_STATE_DIR:-${DATA_ROOT}/ceralive/update-state}"
HEALTHY_STATE_FILE="${CERALIVE_HEALTHY_STATE_FILE:-${UPDATE_STATE_DIR}/healthy-state.json}"
SYNC_RECEIPT_FILE="${CERALIVE_SYNC_RECEIPT_FILE:-${UPDATE_STATE_DIR}/sync-receipt.json}"
RAUC_DATA_DIR="${CERALIVE_RAUC_DATA_DIR:-${DATA_ROOT}/ceralive/rauc}"
# The activation helper's marker and lock (ceralive-rauc-activate.sh); same resolution.
ACTIVATION_ARMED="${CERALIVE_ACTIVATION_STATE_DIR:-${UPDATE_STATE_DIR}}/activation-armed"
# Names an install whose slot this script began overwriting; the helper refuses it.
SLOT_SYNC_INVALIDATED="${CERALIVE_ACTIVATION_STATE_DIR:-${UPDATE_STATE_DIR}}/slot-sync-invalidated"
ACTIVATION_LOCK="${CERALIVE_ACTIVATION_LOCK:-/run/lock/ceralive-rauc-activate.lock}"
SOURCE_MNT="${CERALIVE_SLOT_SYNC_SOURCE:-/run/ceralive/slot-sync/source}"
TARGET_MNT="${CERALIVE_SLOT_SYNC_TARGET:-/run/ceralive/slot-sync/target}"
# The bind-mount SOURCE ROOT — real device: the live "/". Overridable so the
# offline harness can bind a small fixture tree instead of the host's actual
# root filesystem.
BIND_SOURCE_ROOT="${CERALIVE_SLOT_SYNC_BIND_SOURCE:-/}"
EXCLUDE_FILE="${CERALIVE_SLOT_SYNC_EXCLUDE:-/usr/lib/ceralive/slot-sync.exclude}"
PRUNE_PATHS_FILE="${CERALIVE_PRUNE_PATHS_LIST:-/usr/lib/ceralive/prune-paths.list}"
BOOT_ID_FILE="${CERALIVE_HEALTHCHECK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
DPKG_STATUS_FILE="${CERALIVE_DPKG_STATUS_FILE:-/var/lib/dpkg/status}"
HAWKBIT_SERVICE="${CERALIVE_HAWKBIT_SERVICE:-rauc-hawkbit-updater.service}"
OS_RELEASE_FILE="${CERALIVE_OS_RELEASE_FILE:-/etc/os-release}"
IMAGE_VERSION_FILE="${CERALIVE_IMAGE_VERSION_FILE:-/etc/ceralive/image-build-commit}"
OS_RELEASE_VERSION_FILE="${CERALIVE_OS_RELEASE_VERSION_FILE:-/etc/ceralive/os-release-version}"
UPTIME_FILE="${CERALIVE_SLOT_SYNC_UPTIME_FILE:-/proc/uptime}"
CERALIVE_SERVICE="${CERALIVE_SERVICE:-ceralive.service}"
MARK_GOOD_SERVICE="${CERALIVE_MARK_GOOD_SERVICE:-ceralive-mark-good.service}"
# Written by the healthcheck on confirmation; names the app invocation it confirmed.
HEALTHCHECK_MARKER="${CERALIVE_HEALTHCHECK_MARKER:-/data/ceralive/.slot-marked-good}"

# Test seams: stubbed in the offline proof harness; the real tools on device.
RAUC_BIN="${RAUC_BIN:-rauc}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
BUSCTL_BIN="${CERALIVE_BUSCTL:-busctl}"
DPKG_BIN="${DPKG_BIN:-dpkg}"
RSYNC_BIN="${RSYNC_BIN:-rsync}"
MOUNT_BIN="${MOUNT_BIN:-mount}"
UMOUNT_BIN="${UMOUNT_BIN:-umount}"
E2FSCK_BIN="${E2FSCK_BIN:-e2fsck}"
FINDMNT_BIN="${FINDMNT_BIN:-findmnt}"
SYNC_BIN="${SYNC_BIN:-sync}"
SHA256SUM_BIN="${SHA256SUM_BIN:-sha256sum}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"

readonly EX_REFUSE=75
# A boot counts toward the fallback hold, and may overwrite the other slot, only
# after it has stayed up this long (ceralive-slot-sync-observe.timer fires then).
readonly STABLE_UPTIME_SEC=600
# As in the healthcheck: a pulse at most MAX_PULSE_AGE_SEC old shows a progressing
# main loop; one older than WatchdogSec/2 + MAX_PULSE_AGE_SEC is a missed pulse.
readonly MAX_PULSE_AGE_SEC=10
readonly PULSE_POLL_SEC=2

ts()   { date -u +%H:%M:%SZ; }
log()  { printf '%s %s: %s\n' "$(ts)" "${PROG}" "$*"; }
fail() { printf '%s %s: FAIL: %s\n' "$(ts)" "${PROG}" "$*" >&2; }

# --- mount bookkeeping (globals so the SIGTERM trap can see them) ------------
TARGET_MOUNTED=0
SOURCE_MOUNTED=0
WORKER_PID=""
OTHER_SLOT_NAME=""
OTHER_SLOT_DEVICE=""
OTHER_SLOT_OBJECT=""
OTHER_SLOT_DISPOSITION=""
OTHER_SLOT_INSTALL=""
OTHER_SLOT_MARKER_ERROR=0
TERM_PENDING=0
RAUC_STATUS_JSON=""
RAUC_OPERATION=""
REFUSE_REASON=""
HEALTHY_STATE_BOOT_MATCH=0
HEALTHY_STATE_SHA_MATCH=0
HEALTHY_STATE_BUILD_MATCH=0
BOOT_STABLE=0

cleanup_mounts() {
  if [[ "${SOURCE_MOUNTED}" -eq 1 ]]; then
    "${UMOUNT_BIN}" "${SOURCE_MNT}" 2>/dev/null || true
    SOURCE_MOUNTED=0
  fi
  if [[ "${TARGET_MOUNTED}" -eq 1 ]]; then
    "${UMOUNT_BIN}" "${TARGET_MNT}" 2>/dev/null || true
    TARGET_MOUNTED=0
  fi
}

# die — an OPERATIONAL failure after the gates already passed (mid-rsync, a
# failed mount, a verify mismatch, ...). Always leaves the target slot bad: it
# was marked bad before anything destructive happened, and this path never
# reaches mark-good. Distinct from a pre-flight refusal (exit 75); this exits 1.
die() {
  fail "$*"
  cleanup_mounts
  exit 1
}

on_sigterm() {
  fail "SIGTERM received — aborting; target slot stays bad"
  if [[ -n "${WORKER_PID}" ]] && kill -0 "${WORKER_PID}" 2>/dev/null; then
    # `set -m` (below, before launching fsck/rsync) makes WORKER_PID a PROCESS
    # GROUP LEADER, so `-WORKER_PID` signals the whole group, not just one PID.
    # This matters because rsync itself forks a generator/sender pair even for
    # a purely local copy: killing only the top-level PID can leave a
    # grandchild running — inheriting, and continuing to hold open, THIS
    # script's own flock'd fd 9/8 — for as long as that grandchild survives.
    kill -TERM -- "-${WORKER_PID}" 2>/dev/null || kill -TERM "${WORKER_PID}" 2>/dev/null || true
    wait "${WORKER_PID}" 2>/dev/null || true
  fi
  cleanup_mounts
  exit 143
}

# --- minimal JSON helpers (no jq on a production image; see lib/fetch/verify.sh
# ::_bsp_json_field for the same flat-field precedent this mirrors) -----------

json_str() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
json_bool() { [[ "${1:-0}" -eq 1 ]] && printf 'true' || printf 'false'; }

# _json_flat_field <file> <field> — a flat "field":"value" string out of a
# small, non-nested JSON document (healthy-state.json). Absent/malformed -> "".
_json_flat_field() {
  local file="$1" field="$2"
  [[ -f "${file}" ]] || { printf ''; return 0; }
  sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "${file}" | head -n1
}

# RAUC emits compact JSON with a slots array of single-key objects. Recursion
# balances arbitrary object depth (including slot_status.bundle on RAUC 1.15);
# quoted strings are atomic so braces in values do not change the depth.
json_slots_array() {
  printf '%s' "$1" | grep -oP '(?(DEFINE)(?<obj>\{(?:[^{}"]|"(?:\\.|[^"\\])*"|(?&obj))*\}))"slots":\K\[(?:(?&obj),?)*\]' 2>/dev/null
}

# json_slot_names <json> — only immediate children of the slots array, not
# object keys nested within a slot (e.g. RAUC 1.15's slot_status.bundle).
json_slot_names() {
  json_slots_array "$1" | grep -oP '(?<=\[|\},)\{"\K[^"]+(?=":\{)' 2>/dev/null
}

# json_slot_object <json> <name> — the COMPLETE slot detail object, even when
# a field contains another nested object. Only search the slots array.
json_slot_object() {
  local json="$1" name="$2" esc
  esc="$(printf '%s' "${name}" | sed 's/[.[$*^\\]/\\&/g')"
  json_slots_array "${json}" | grep -oP "(?(DEFINE)(?<obj>\\{(?:[^{}\"]|\"(?:\\\\.|[^\"\\\\])*\"|(?&obj))*\\}))\\{\"${esc}\":\\K(?&obj)" 2>/dev/null | head -n1
}

# json_field <obj> <field> — a flat string field ANYWHERE inside a slot object
# (works for both top-level slot fields like "device" and
# nested ones like "bundle":{"version":...} — RAUC's field names never repeat
# across that boundary, so an unscoped search is unambiguous in practice).
json_field() {
  local obj="$1" field="$2"
  printf '%s' "${obj}" | grep -oP "\"${field}\":\"\\K[^\"]*" 2>/dev/null | head -n1
}

# json_has_object <obj> <field> — true iff <field> is present as a NESTED
# OBJECT (not merely a string). Used to distinguish "never installed" (no
# "installed" key at all) from "installed but never activated" (has
# "installed", lacks "activated") — exactly RAUC's own readable-formatter rule.
json_has_object() {
  local obj="$1" field="$2"
  printf '%s' "${obj}" | grep -qP "\"${field}\":\\{"
}

load_rauc_status() {
  RAUC_STATUS_JSON="$("${RAUC_BIN}" status --detailed --output-format=json 2>/dev/null)" || RAUC_STATUS_JSON=""
}

rauc_status_json() {
  [[ -n "${RAUC_STATUS_JSON}" ]] || load_rauc_status
  printf '%s' "${RAUC_STATUS_JSON}"
}

# --- gate 3: RAUC Operation ---------------------------------------------------
rauc_operation_value() {
  local out
  out="$("${BUSCTL_BIN}" get-property de.pengutronix.rauc / de.pengutronix.rauc.Installer Operation 2>/dev/null)" || {
    printf 'unknown'
    return 1
  }
  # busctl prints `s "idle"` for a string property.
  printf '%s' "${out}" | sed -n 's/^s "\(.*\)"$/\1/p'
}

# --- other-slot resolution (never hardcodes a PARTLABEL) ----------------------
# Walks every "rootfs"-class slot rauc status reports and returns the one whose
# state is NOT "booted" — a two-slot A/B setup has exactly one such slot.
resolve_other_rootfs_slot() {
  local json name obj state
  json="$(rauc_status_json)"
  if [[ -z "${json}" ]]; then
    REFUSE_REASON="rauc-status-unavailable"
    return 1
  fi
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    obj="$(json_slot_object "${json}" "${name}")"
    [[ -n "${obj}" ]] || continue
    [[ "$(json_field "${obj}" class)" == "rootfs" ]] || continue
    state="$(json_field "${obj}" state)"
    if [[ "${state}" != "booted" ]]; then
      OTHER_SLOT_NAME="${name}"
      OTHER_SLOT_OBJECT="${obj}"
      OTHER_SLOT_DEVICE="$(json_field "${obj}" device)"
      return 0
    fi
  done < <(json_slot_names "${json}")
  REFUSE_REASON="other-slot-not-found"
  return 1
}

booted_rootfs_slot_object() {
  local json name obj
  json="$(rauc_status_json)"
  [[ -n "${json}" ]] || return 1
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    obj="$(json_slot_object "${json}" "${name}")"
    [[ -n "${obj}" ]] || continue
    if [[ "$(json_field "${obj}" class)" == "rootfs" && "$(json_field "${obj}" state)" == "booted" ]]; then
      printf '%s' "${obj}"
      return 0
    fi
  done < <(json_slot_names "${json}")
  return 1
}

source_bundle_version() {
  local obj
  obj="$(booted_rootfs_slot_object)" || { printf ''; return 0; }
  json_field "${obj}" version
}

# --- gate functions: each sets REFUSE_REASON and returns 1 on refusal --------

gate_partlabel_guard() {
  if [[ -e "${PARTLABEL_FAILURE}" ]]; then
    REFUSE_REASON="partlabel-guard-failed"
    return 1
  fi
  return 0
}

gate_kernel_pending() {
  if ! kernel_load_state "${UPDATE_STATE_DIR}"; then
    REFUSE_REASON="kernel_state_invalid"
    return 1
  fi
  case "${KERNEL_STATE}" in
    staging|staged|armed|activating|activated)
      REFUSE_REASON="kernel_staged_pending"
      return 1 ;;
  esac
  return 0
}

DPKG_AUDIT_OUTPUT=""
gate_dpkg_audit() {
  DPKG_AUDIT_OUTPUT="$("${DPKG_BIN}" --audit 2>&1)"
  if [[ -n "${DPKG_AUDIT_OUTPUT}" ]]; then
    REFUSE_REASON="dpkg-audit-nonempty"
    return 1
  fi
  return 0
}

gate_rauc_idle() {
  RAUC_OPERATION="$(rauc_operation_value)"
  [[ -n "${RAUC_OPERATION}" ]] || RAUC_OPERATION="unknown"
  if [[ "${RAUC_OPERATION}" != "idle" ]]; then
    REFUSE_REASON="rauc-operation-busy"
    return 1
  fi
  return 0
}

# classify_other_slot — what the OTHER slot's RAUC record means. RAUC clears
# the activation stamp on every install and sets it only on `mark-active`. Like
# the activation helper, an install counts as pending until an activation stamp
# at or after its install stamp exists (a backward clock step can leave an
# older one). Sets OTHER_SLOT_DISPOSITION to one of:
#   clean            no install record, or the last install was activated.
#   failed-install   RAUC recorded the write as failed (an interrupted stream,
#                    a write error). The helper never activates it and the
#                    slot's previous content is gone.
#   armed-install    the activation-armed marker names exactly this install
#                    ("<slot> <installed timestamp> <installed count>", the
#                    helper's identity): a genuine OTA waiting for activation.
#   unarmed-install  any other unactivated install (a manual or bench install,
#                    a lost or stale arm, a crash mid-install). Nothing will
#                    activate it, so only the fallback hold protects it.
#   invalidated-install  slot-sync already began overwriting exactly this
#                    install (its identity is in slot-sync-invalidated), so its
#                    content is gone: mirrored at once, like a failed install.
# A marker that exists but cannot be read sets OTHER_SLOT_MARKER_ERROR.
classify_other_slot() {
  local installed stamp count result armed="" activated install_epoch activation_epoch
  OTHER_SLOT_DISPOSITION="clean"
  OTHER_SLOT_INSTALL=""
  OTHER_SLOT_MARKER_ERROR=0
  json_has_object "${OTHER_SLOT_OBJECT}" installed || return 0
  installed="$(kernel_json_object "${OTHER_SLOT_OBJECT}" installed | head -n1)"
  stamp="$(json_field "${installed}" timestamp)"
  count="$(printf '%s' "${installed}" | grep -oP '"count":\K[0-9]+' | head -n1)"
  if json_has_object "${OTHER_SLOT_OBJECT}" activated; then
    activated="$(json_field "$(kernel_json_object "${OTHER_SLOT_OBJECT}" activated | head -n1)" timestamp)"
    # An unparsable stamp counts as pending: it can only hold, never overwrite.
    if [[ -n "${stamp}" && -n "${activated}" ]] &&
       install_epoch="$(date -u -d "${stamp}" +%s 2>/dev/null)" &&
       activation_epoch="$(date -u -d "${activated}" +%s 2>/dev/null)" &&
       (( install_epoch <= activation_epoch )); then
      return 0
    fi
  fi
  OTHER_SLOT_INSTALL="${OTHER_SLOT_NAME} ${stamp} ${count}"
  # An unreadable invalidation marker only loses the shortcut: the hold remains.
  if [[ -n "${stamp}" && -n "${count}" && -f "${SLOT_SYNC_INVALIDATED}" ]] &&
     [[ "$(<"${SLOT_SYNC_INVALIDATED}")" == "${OTHER_SLOT_INSTALL}" ]] 2>/dev/null; then
    OTHER_SLOT_DISPOSITION="invalidated-install"
    return 0
  fi
  # "status" never collides with "boot_status": json_field anchors on the quote.
  result="$(json_field "${OTHER_SLOT_OBJECT}" status)"
  if [[ "${result}" == failed ]]; then
    OTHER_SLOT_DISPOSITION="failed-install"
    return 0
  fi
  # Bash reads a directory as empty, so anything but a readable file is an error.
  if [[ -e "${ACTIVATION_ARMED}" || -L "${ACTIVATION_ARMED}" ]] &&
     { [[ ! -f "${ACTIVATION_ARMED}" || ! -r "${ACTIVATION_ARMED}" ]] || ! armed="$(<"${ACTIVATION_ARMED}")"; }; then
    OTHER_SLOT_MARKER_ERROR=1
    armed=""
  fi
  if [[ -n "${stamp}" && -n "${count}" && "${armed}" == "${OTHER_SLOT_INSTALL}" ]]; then
    OTHER_SLOT_DISPOSITION="armed-install"
  else
    OTHER_SLOT_DISPOSITION="unarmed-install"
  fi
  return 0
}

# Kernel staging keeps the strict rule: it never builds on any unactivated
# install. A slot-sync mirror invalidates every record it may overwrite and
# consumes it once the mirror is verified (see consume_install_record), which
# also releases kernel staging.
gate_other_slot_pending() {
  # Reuse the same RAUC status snapshot for both slots throughout preflight.
  [[ -n "${RAUC_STATUS_JSON}" ]] || load_rauc_status
  resolve_other_rootfs_slot || return 1
  classify_other_slot
  if [[ "${OTHER_SLOT_DISPOSITION}" != clean ]]; then
    REFUSE_REASON="other-slot-pending-activation"
    return 1
  fi
  return 0
}

# gate_other_slot_activation <mode> — slot-sync's gate 4. Only an armed install
# refuses here; its refusal is bounded by the activation helper. A failed
# install is mirrored at once, an unarmed one waits for the fallback hold.
# Outside `check` it first takes the helper's activation lock and keeps it
# until cmd_run has consumed the record, so no arm can land in between.
gate_other_slot_activation() {
  local mode="$1"
  if [[ "${mode}" != check ]]; then
    if ! exec 7>"${ACTIVATION_LOCK}" || ! flock -n -x 7; then
      REFUSE_REASON="activation-lock-busy"
      return 1
    fi
  fi
  [[ -n "${RAUC_STATUS_JSON}" ]] || load_rauc_status
  resolve_other_rootfs_slot || return 1
  classify_other_slot
  if [[ "${OTHER_SLOT_MARKER_ERROR}" -eq 1 && "${OTHER_SLOT_DISPOSITION}" == unarmed-install ]]; then
    [[ "${mode}" == check ]] || log "cannot read ${ACTIVATION_ARMED}; treating the install on ${OTHER_SLOT_NAME} as possibly armed"
    REFUSE_REASON="activation-marker-unreadable"
    return 1
  fi
  [[ "${mode}" == check ]] || case "${OTHER_SLOT_DISPOSITION}" in
    armed-install)
      log "other slot holds an armed install (${OTHER_SLOT_INSTALL}); waiting for its activation at the next idle shutdown" ;;
    failed-install)
      log "other slot holds a failed install (${OTHER_SLOT_INSTALL}); its previous content is gone, so it is mirrored without the fallback hold" ;;
    invalidated-install)
      log "other slot holds an install an earlier mirror began overwriting (${OTHER_SLOT_INSTALL}); it is mirrored without the fallback hold" ;;
    unarmed-install)
      log "other slot holds an install nothing armed (${OTHER_SLOT_INSTALL}); it is kept only for the fallback hold" ;;
  esac
  if [[ "${OTHER_SLOT_DISPOSITION}" == armed-install ]]; then
    REFUSE_REASON="other-slot-pending-activation"
    return 1
  fi
  return 0
}

gate_hawkbit_idle() {
  if "${SYSTEMCTL_BIN}" is-active --quiet "${HAWKBIT_SERVICE}" 2>/dev/null; then
    REFUSE_REASON="hawkbit-updater-active"
    return 1
  fi
  return 0
}

current_boot_id() { cat "${BOOT_ID_FILE}" 2>/dev/null; }

current_dpkg_status_sha256() {
  [[ -r "${DPKG_STATUS_FILE}" ]] || { printf ''; return 0; }
  "${SHA256SUM_BIN}" "${DPKG_STATUS_FILE}" 2>/dev/null | awk '{print $1}'
}

current_build_id() {
  local id=""
  if [[ -r "${OS_RELEASE_FILE}" ]]; then
    id="$(sed -n 's/^BUILD_ID=//p' "${OS_RELEASE_FILE}" | head -n1 | tr -d '"')"
  fi
  if [[ -z "${id}" && -r "${IMAGE_VERSION_FILE}" ]]; then
    id="$(tr -d '\n' <"${IMAGE_VERSION_FILE}" 2>/dev/null)"
  fi
  printf '%s' "${id}"
}

gate_healthy_state() {
  if [[ ! -r "${HEALTHY_STATE_FILE}" ]]; then
    REFUSE_REASON="healthy-state-missing"
    return 1
  fi
  local hs_boot hs_sha hs_build cur_boot cur_sha cur_build
  hs_boot="$(_json_flat_field "${HEALTHY_STATE_FILE}" boot_id)"
  hs_sha="$(_json_flat_field "${HEALTHY_STATE_FILE}" dpkg_status_sha256)"
  hs_build="$(_json_flat_field "${HEALTHY_STATE_FILE}" build_id)"
  cur_boot="$(current_boot_id)"
  cur_sha="$(current_dpkg_status_sha256)"
  cur_build="$(current_build_id)"

  HEALTHY_STATE_BOOT_MATCH=0
  HEALTHY_STATE_SHA_MATCH=0
  HEALTHY_STATE_BUILD_MATCH=0
  [[ -n "${hs_boot}" && "${hs_boot}" == "${cur_boot}" ]] && HEALTHY_STATE_BOOT_MATCH=1
  [[ -n "${hs_sha}" && "${hs_sha}" == "${cur_sha}" ]] && HEALTHY_STATE_SHA_MATCH=1
  [[ -n "${hs_build}" && "${hs_build}" == "${cur_build}" ]] && HEALTHY_STATE_BUILD_MATCH=1

  if [[ "${HEALTHY_STATE_BOOT_MATCH}" -eq 1 && "${HEALTHY_STATE_SHA_MATCH}" -eq 1 && "${HEALTHY_STATE_BUILD_MATCH}" -eq 1 ]]; then
    return 0
  fi
  REFUSE_REASON="healthy-state-mismatch"
  return 1
}

# systemd prints WatchdogUSec as a timespan ("1min 30s", "30s", "1.500000s").
# Prints microseconds; fails on anything else. Same parser as the healthcheck.
timespan_us() {
  local token total=0 whole frac mult
  [[ -n "${1}" ]] || return 1
  for token in ${1}; do
    [[ "${token}" =~ ^([0-9]{1,9})(\.([0-9]{1,6}))?(us|ms|s|min|h|d|w)$ ]] || return 1
    whole=$(( 10#${BASH_REMATCH[1]} ))
    frac="${BASH_REMATCH[3]}000000"
    case "${BASH_REMATCH[4]}" in
      us) mult=1 ;;
      ms) mult=1000 ;;
      s) mult=1000000 ;;
      min) mult=60000000 ;;
      h) mult=3600000000 ;;
      d) mult=86400000000 ;;
      w) mult=604800000000 ;;
    esac
    total=$(( total + whole * mult + 10#${frac:0:6} * mult / 1000000 ))
  done
  printf '%s' "${total}"
}

# Prints the named properties of a unit as key=value lines; fails when systemd
# cannot answer.
unit_properties() {
  local unit="$1"
  shift
  "${SYSTEMCTL_BIN}" show "${unit}" "${@/#/--property=}" 2>/dev/null
}

# Boot uptime in microseconds, the clock systemd's monotonic stamps use here.
read_uptime_us() {
  local up _
  read -r up _ <"${UPTIME_FILE}" 2>/dev/null || return 1
  [[ "${up}" =~ ^([0-9]+)\.([0-9]{2})$ ]] || return 1
  UPTIME_US=$(( 10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 10000 ))
}

# Samples ceralive.service into SVC_*; fails when systemd cannot answer.
read_app_sample() {
  local out key val
  SVC_ACTIVE="" SVC_SUB="" SVC_RESTARTS="" SVC_ENTER="" SVC_INVOCATION=""
  SVC_WD_USEC="" SVC_WD_STAMP=""
  out="$(unit_properties "${CERALIVE_SERVICE}" ActiveState SubState NRestarts \
    ActiveEnterTimestampMonotonic InvocationID WatchdogUSec WatchdogTimestampMonotonic)" || return 1
  while IFS='=' read -r key val; do
    case "${key}" in
      ActiveState) SVC_ACTIVE="${val}" ;;
      SubState) SVC_SUB="${val}" ;;
      NRestarts) SVC_RESTARTS="${val}" ;;
      ActiveEnterTimestampMonotonic) SVC_ENTER="${val}" ;;
      InvocationID) SVC_INVOCATION="${val}" ;;
      WatchdogUSec) SVC_WD_USEC="${val}" ;;
      WatchdogTimestampMonotonic) SVC_WD_STAMP="${val}" ;;
    esac
  done <<<"${out}"
  [[ "${SVC_RESTARTS}" =~ ^[0-9]+$ && "${SVC_ENTER}" =~ ^[0-9]+$ ]]
}

# A boot counts as good, and may overwrite the other slot, only after it stayed
# up STABLE_UPTIME_SEC and the app invocation the healthcheck confirmed (named in
# its marker) still runs: mark-good active, ceralive.service active/running with
# that InvocationID and NRestarts 0, and, with a watchdog, a pulse at most
# MAX_PULSE_AGE_SEC old. Like the healthcheck's final sample, a stale pulse is
# re-sampled PULSE_POLL_SEC apart until the next one arrives, and refused once it
# is older than WatchdogSec/2 + MAX_PULSE_AGE_SEC: a frozen main loop never
# passes. InvocationIDs are random per start, so a stale marker never matches.
# check samples once, logs nothing and does not wait: a pulse that is not yet
# fresh reports boot-stability-pending. Sets BOOT_STABLE.
gate_boot_stable() {
  local mode="${1:-run}" out key val mg_state="" confirmed wd_us age_us limit_us polls=0
  BOOT_STABLE=0
  REFUSE_REASON="boot-stability-unreadable"
  read_uptime_us || return 1
  if (( UPTIME_US < STABLE_UPTIME_SEC * 1000000 )); then
    REFUSE_REASON="boot-stability-pending"
    return 1
  fi
  out="$(unit_properties "${MARK_GOOD_SERVICE}" ActiveState)" || return 1
  while IFS='=' read -r key val; do
    [[ "${key}" == ActiveState ]] && mg_state="${val}"
  done <<<"${out}"
  confirmed="$(sed -n 's/^invocation //p' "${HEALTHCHECK_MARKER}" 2>/dev/null | head -n1)"

  REFUSE_REASON="boot-unstable"
  if [[ "${mg_state}" != active || ! "${confirmed}" =~ ^[0-9a-f]{32}$ ]]; then
    [[ "${mode}" == check ]] ||
      log "boot not stable: ${MARK_GOOD_SERVICE} is ${mg_state:-unknown} and the healthcheck marker names ${confirmed:-no} confirmed invocation"
    return 1
  fi
  while :; do
    REFUSE_REASON="boot-stability-unreadable"
    read_app_sample || return 1
    # Uptime after the sample, as in the healthcheck: a slow systemd query must
    # not make an old pulse look fresh.
    read_uptime_us || return 1
    REFUSE_REASON="boot-unstable"
    if [[ "${SVC_ACTIVE}" != active || "${SVC_SUB}" != running ||
          "${SVC_INVOCATION}" != "${confirmed}" ]] || (( SVC_RESTARTS != 0 )); then
      [[ "${mode}" == check ]] ||
        log "boot not stable: ${CERALIVE_SERVICE} is ${SVC_ACTIVE:-unknown}/${SVC_SUB:-unknown}, NRestarts=${SVC_RESTARTS}, invocation ${SVC_INVOCATION:-none}, not ${confirmed} the healthcheck confirmed"
      return 1
    fi
    [[ -z "${SVC_WD_USEC}" || "${SVC_WD_USEC}" == 0 || "${SVC_WD_USEC}" == infinity ]] && break
    REFUSE_REASON="boot-stability-unreadable"
    wd_us="$(timespan_us "${SVC_WD_USEC}")" || return 1
    [[ "${SVC_WD_STAMP}" =~ ^[0-9]+$ ]] || return 1
    REFUSE_REASON="boot-unstable"
    age_us=$(( UPTIME_US - SVC_WD_STAMP ))
    limit_us=$(( wd_us / 2 + MAX_PULSE_AGE_SEC * 1000000 ))
    if (( SVC_WD_STAMP < SVC_ENTER || age_us > limit_us || polls > limit_us / (PULSE_POLL_SEC * 1000000) + 1 )); then
      [[ "${mode}" == check ]] ||
        log "boot not stable: ${CERALIVE_SERVICE} missed its watchdog pulse (last $(( age_us / 1000000 ))s ago, due every $(( wd_us / 2000000 ))s)"
      return 1
    fi
    (( age_us <= MAX_PULSE_AGE_SEC * 1000000 )) && break
    # check does not wait for the next pulse: until it arrives the boot is pending.
    if [[ "${mode}" == check ]]; then
      REFUSE_REASON="boot-stability-pending"
      return 1
    fi
    polls=$(( polls + 1 ))
    "${SLEEP_BIN}" "${PULSE_POLL_SEC}"
  done
  BOOT_STABLE=1
  REFUSE_REASON=""
  return 0
}

# The first OTA has an install record on only one slot. Check both so a
# factory-origin fallback also stays intact. RAUC metadata survives local
# copies, and version strings can repeat, so key the hold by the booted slot,
# build and both install identities. Activation timestamps change on slot
# selection and must not reset the count.
gate_fallback_hold() {
  local mode="$1" booted bootname generation source_install target_install
  local file saved="" record boot_id entry
  local -a boots=()
  local -r required=3
  REFUSE_REASON="fallback-hold-identity-unavailable"
  booted="$(booted_rootfs_slot_object)" || return 1
  bootname="$(json_field "${booted}" bootname)"
  [[ "${bootname}" =~ ^[AB]$ ]] || return 1
  source_install="$(kernel_json_object "${booted}" installed)"
  target_install="$(kernel_json_object "${OTHER_SLOT_OBJECT}" installed)"
  [[ -n "${source_install}${target_install}" ]] || return 0
  generation="$(printf '%s\0' "${bootname}" "$(current_build_id)"     "${source_install}" "$(json_field "${booted}" hash)"     "${target_install}" "$(json_field "${OTHER_SLOT_OBJECT}" hash)" |
    sha256sum)" || return 1
  generation="${generation%% *}"
  file="${UPDATE_STATE_DIR}/healthy-boots-${bootname}"
  if [[ -e "${file}" ]]; then
    REFUSE_REASON="fallback-hold-state-unavailable"
    saved="$(<"${file}")" || return 1
  fi

  record="${generation}"
  if [[ "${mode}" == confirm ]]; then
    record+=$'\n'confirmed
  else
    [[ "${saved}" != "${generation}"$'\n'confirmed ]] || return 0
    if [[ "${saved}" == "${generation}"$'\n'* ]]; then
      while IFS= read -r entry; do
        if [[ ! "${entry}" =~ ^[[:alnum:]-]{1,64}$ ||
              "${record}"$'\n' == *$'\n'"${entry}"$'\n'* ||
              "${#boots[@]}" -ge "${required}" ]]; then
          boots=()
          record="${generation}"
          break
        fi
        boots+=("${entry}")
        record+=$'\n'"${entry}"
      done <<<"${saved#*$'\n'}"
    fi

    boot_id="$(current_boot_id)"
    REFUSE_REASON="fallback-hold-identity-unavailable"
    [[ "${boot_id}" =~ ^[[:alnum:]-]{1,64}$ ]] || return 1
    # Only a boot gate_boot_stable passed counts (check only reports it).
    if [[ "${BOOT_STABLE}" -eq 1 &&
          "${#boots[@]}" -lt "${required}" &&
          "${record}"$'\n' != *$'\n'"${boot_id}"$'\n'* ]]; then
      boots+=("${boot_id}")
      record+=$'\n'"${boot_id}"
    fi
  fi

  if [[ "${mode}" != check && "${saved}" != "${record}" ]]; then
    REFUSE_REASON="fallback-hold-state-write-failed"
    mkdir -p -- "${UPDATE_STATE_DIR}" && kernel_atomic_write "${file}" "${record}" || return 1
  fi
  if [[ "${mode}" == confirm || "${#boots[@]}" -ge "${required}" ]]; then
    return 0
  fi
  REFUSE_REASON="fallback-hold"
  if [[ "${mode}" != check ]]; then
    log "fallback-hold: preserving ${OTHER_SLOT_NAME} (${#boots[@]}/${required} healthy boots)"
  fi
  return 1
}

# --- dpkg --verify comparison, filtered through prune-paths.list (todo 29) ---
# Absence of that file is a safe no-op: compare the raw --verify output.
# --- adaptive index cleanup (RAUC 1.13 layout: <data-directory>/slot.<name>/
# hash-<digest>/block-hash-index — see r_slot_get_checksum_data_directory /
# hash_index.c upstream). We do not know (and must not guess) the digest a
# future `rauc install` will key its cache under, so every hash-* subdirectory
# for this slot is removed: a missing index is generated on-demand by RAUC,
# which is the documented, safe behaviour for "no cached index available".
delete_adaptive_index() {
  local slot_name="$1" dir hashdir
  dir="${RAUC_DATA_DIR}/slot.${slot_name}"
  if [[ ! -d "${dir}" ]]; then
    log "no adaptive-index directory for slot.${slot_name} (nothing to delete)"
    return 0
  fi
  local removed=0
  for hashdir in "${dir}"/hash-*; do
    [[ -e "${hashdir}" ]] || continue
    rm -rf -- "${hashdir}" || return 1
    removed=1
    log "removed stale adaptive index: ${hashdir}"
  done
  [[ "${removed}" -eq 1 ]] || log "no stale adaptive-index entries under ${dir}"
}

write_sync_receipt() {
  local state_sha="$1" target_slot="$2" build_id image_version os_release_version="" completed_at tmp
  build_id="$(current_build_id)"
  # The strict receipt reader displays image_version; no additive key is allowed.
  if [[ -f "${OS_RELEASE_VERSION_FILE}" && -r "${OS_RELEASE_VERSION_FILE}" ]] \
    && IFS= read -r os_release_version <"${OS_RELEASE_VERSION_FILE}" \
    && [[ "${os_release_version}" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] \
    && cmp -s "${OS_RELEASE_VERSION_FILE}" <(printf '%s\n' "${os_release_version}"); then
    image_version="${os_release_version}"
  else
    image_version="$(source_bundle_version)"
  fi
  completed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "${UPDATE_STATE_DIR}"
  tmp="${SYNC_RECEIPT_FILE}.tmp.$$"
  cat >"${tmp}" <<EOF || die "writing sync receipt failed"
{
  "state_sha256": "$(json_str "${state_sha}")",
  "build_id": "$(json_str "${build_id}")",
  "image_version": "$(json_str "${image_version}")",
  "target_slot": "$(json_str "${target_slot}")",
  "completed_at": "$(json_str "${completed_at}")"
}
EOF
  "${SYNC_BIN}" "${tmp}" || die "sync receipt file fsync failed"
  mv -f "${tmp}" "${SYNC_RECEIPT_FILE}" || die "sync receipt rename failed"
  "${SYNC_BIN}" "$(dirname "${SYNC_RECEIPT_FILE}")" || die "sync receipt directory fsync failed"
}

# ---------------------------------------------------------------------------
# check — print every gate INPUT as JSON. Read-only: no locks, no mounts.
# ---------------------------------------------------------------------------
cmd_check() {
  local partlabel_bad=0 dpkg_bad=0 hawkbit_bad=0
  local other_installed=0 other_activated=0 first_reason=""

  gate_partlabel_guard || { partlabel_bad=1; [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  gate_dpkg_audit || { dpkg_bad=1; [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  gate_rauc_idle || { [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  gate_kernel_pending || { [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }

  gate_other_slot_activation check || { [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  json_has_object "${OTHER_SLOT_OBJECT}" installed && other_installed=1
  json_has_object "${OTHER_SLOT_OBJECT}" activated && other_activated=1

  gate_hawkbit_idle || { hawkbit_bad=1; [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  gate_healthy_state || { [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }
  gate_boot_stable check || { [[ -z "${first_reason}" ]] && first_reason="${REFUSE_REASON}"; }

  if [[ -z "${first_reason}" && "${OTHER_SLOT_DISPOSITION}" != failed-install && "${OTHER_SLOT_DISPOSITION}" != invalidated-install ]]; then
    gate_fallback_hold check || first_reason="${REFUSE_REASON}"
  fi
  local would_refuse=0
  [[ -z "${first_reason}" ]] || would_refuse=1

  printf '{'
  printf '"partlabel_guard_failed":%s,' "$(json_bool "${partlabel_bad}")"
  printf '"dpkg_audit_empty":%s,' "$(json_bool $(( dpkg_bad == 0 ? 1 : 0 )))"
  printf '"rauc_operation":"%s",' "$(json_str "${RAUC_OPERATION}")"
  printf '"other_slot":"%s",' "$(json_str "${OTHER_SLOT_NAME}")"
  printf '"other_slot_device":"%s",' "$(json_str "${OTHER_SLOT_DEVICE}")"
  printf '"other_slot_installed":%s,' "$(json_bool "${other_installed}")"
  printf '"other_slot_activated":%s,' "$(json_bool "${other_activated}")"
  printf '"other_slot_disposition":"%s",' "$(json_str "${OTHER_SLOT_DISPOSITION}")"
  printf '"hawkbit_updater_active":%s,' "$(json_bool "${hawkbit_bad}")"
  printf '"healthy_state_boot_id_match":%s,' "$(json_bool "${HEALTHY_STATE_BOOT_MATCH}")"
  printf '"healthy_state_dpkg_sha256_match":%s,' "$(json_bool "${HEALTHY_STATE_SHA_MATCH}")"
  printf '"healthy_state_build_id_match":%s,' "$(json_bool "${HEALTHY_STATE_BUILD_MATCH}")"
  printf '"boot_stable":%s,' "$(json_bool "${BOOT_STABLE}")"
  printf '"would_refuse":%s,' "$(json_bool "${would_refuse}")"
  printf '"refuse_reason":"%s"' "$(json_str "${first_reason}")"
  printf '}\n'
  return 0
}

# ---------------------------------------------------------------------------
# run — take both locks, evaluate every gate, mirror on unanimous pass.
# ---------------------------------------------------------------------------
refuse_exit() {
  fail "refuse: ${REFUSE_REASON}"
  exit "${EX_REFUSE}"
}

locked_preflight() {
  mkdir -p "$(dirname "${LOCK_UPDATE}")" "$(dirname "${LOCK_DPKG_FRONTEND}")" "$(dirname "${ACTIVATION_LOCK}")" 2>/dev/null || true

  if ! exec 9>"${LOCK_UPDATE}" || ! flock -n -x 9; then
    REFUSE_REASON="update-lock-busy"
    refuse_exit
  fi

  if ! exec 8>"${LOCK_DPKG_FRONTEND}" || ! flock -n -x 8; then
    REFUSE_REASON="dpkg-lock-busy"
    refuse_exit
  fi

  log "locks acquired (${LOCK_UPDATE}, ${LOCK_DPKG_FRONTEND}) — evaluating gates"

  gate_partlabel_guard || refuse_exit
  gate_dpkg_audit || refuse_exit
  gate_rauc_idle || refuse_exit
  gate_kernel_pending || refuse_exit
  gate_other_slot_activation run || refuse_exit
  gate_hawkbit_idle || refuse_exit
  gate_healthy_state || refuse_exit
}

# Run by ceralive-slot-sync-observe.timer once the boot reached STABLE_UPTIME_SEC.
cmd_observe() {
  locked_preflight
  gate_boot_stable || refuse_exit
  if ! gate_fallback_hold observe && [[ "${REFUSE_REASON}" != fallback-hold ]]; then
    refuse_exit
  fi
  return 0
}

cmd_confirm() {
  [[ "$(id -u)" == 0 ]] || die "confirmation requires root"
  locked_preflight
  gate_fallback_hold confirm || refuse_exit
  local message="fallback hold cleared for the current slot generation"
  logger -t "${PROG}" -- "${message}" 2>/dev/null || true
  log "${message}"
}

cmd_run() {
  locked_preflight
  # Never overwrite the other slot from a boot that has not proven stable,
  # whether or not a fallback hold applies.
  gate_boot_stable || refuse_exit
  if [[ "${OTHER_SLOT_DISPOSITION}" != failed-install && "${OTHER_SLOT_DISPOSITION}" != invalidated-install ]]; then
    gate_fallback_hold run || refuse_exit
  fi

  [[ -n "${OTHER_SLOT_DEVICE}" ]] || die "other slot device could not be resolved from rauc status"
  # Recheck right before the first destructive step: recording the boot synced
  # to disk, and the app may have changed meanwhile.
  gate_boot_stable || refuse_exit
  log "all gates passed — mirroring booted slot onto ${OTHER_SLOT_NAME} (${OTHER_SLOT_DEVICE})"

  "${RAUC_BIN}" status mark-bad other >/dev/null || die "rauc status mark-bad other failed"
  if [[ "${OTHER_SLOT_DISPOSITION}" == clean ]]; then
    # Left by a cut after the activation was recorded; it names no live install.
    rm -f -- "${SLOT_SYNC_INVALIDATED}" || die "cannot remove ${SLOT_SYNC_INVALIDATED}"
  else
    invalidate_install_record
  fi
  exec 7>&-
  log "other slot (${OTHER_SLOT_NAME}) marked bad — beginning destructive mirror"

  # From here on, SIGTERM must unmount and leave the slot bad rather than the
  # shell's default (immediate, no-cleanup) termination.
  trap on_sigterm TERM

  # Stale mounts from a previously killed run are a best-effort clear, not a
  # hard requirement — a genuinely busy mountpoint still fails loudly below.
  "${UMOUNT_BIN}" "${SOURCE_MNT}" 2>/dev/null || true
  "${UMOUNT_BIN}" "${TARGET_MNT}" 2>/dev/null || true

  "${FINDMNT_BIN}" -rn -S "${OTHER_SLOT_DEVICE}" >/dev/null
  local mount_rc=$?
  case "${mount_rc}" in
    0) die "refusing target repair: ${OTHER_SLOT_DEVICE} is currently mounted" ;;
    1) ;;
    *) die "cannot determine whether target ${OTHER_SLOT_DEVICE} is mounted (findmnt rc=${mount_rc})" ;;
  esac

  log "repairing unmounted target: e2fsck -fy ${OTHER_SLOT_DEVICE}"
  set -m
  "${E2FSCK_BIN}" -fy "${OTHER_SLOT_DEVICE}" &
  WORKER_PID=$!
  set +m
  wait "${WORKER_PID}"
  local repair_rc=$?
  WORKER_PID=""
  log "e2fsck -fy ${OTHER_SLOT_DEVICE} completed (rc=${repair_rc})"
  case "${repair_rc}" in
    0|1) ;;
    *) die "target filesystem repair failed (e2fsck -fy ${OTHER_SLOT_DEVICE}, rc=${repair_rc}); target slot stays bad" ;;
  esac

  mkdir -p "${SOURCE_MNT}" "${TARGET_MNT}"

  "${MOUNT_BIN}" -t ext4 -o rw "${OTHER_SLOT_DEVICE}" "${TARGET_MNT}" || die "mount ${OTHER_SLOT_DEVICE} at ${TARGET_MNT} failed"
  TARGET_MOUNTED=1

  # Non-recursive: see the header comment for why this is load-bearing.
  "${MOUNT_BIN}" --bind "${BIND_SOURCE_ROOT}" "${SOURCE_MNT}" || die "bind mount ${BIND_SOURCE_ROOT} at ${SOURCE_MNT} failed"
  SOURCE_MOUNTED=1

  local -a rsync_args=(
    -aHAXS --checksum --numeric-ids --delete
    --include=/dev/ --include=/dev/null --include=/dev/zero
    --include=/dev/console --include=/dev/tty
    --include=/dev/random --include=/dev/urandom
    "--exclude-from=${EXCLUDE_FILE}"
  )
  slot_mirror_copy_verify "${rsync_args[@]}"

  local state_sha256
  state_sha256="$(current_dpkg_status_sha256)"

  "${UMOUNT_BIN}" "${SOURCE_MNT}" || die "unmount ${SOURCE_MNT} failed"
  SOURCE_MOUNTED=0
  "${UMOUNT_BIN}" "${TARGET_MNT}" || die "unmount ${TARGET_MNT} failed"
  TARGET_MOUNTED=0

  "${E2FSCK_BIN}" -fn "${OTHER_SLOT_DEVICE}"
  local fsck_rc=$?
  [[ "${fsck_rc}" -eq 0 ]] || die "e2fsck -fn ${OTHER_SLOT_DEVICE} reported errors (rc=${fsck_rc})"
  log "e2fsck -fn clean"

  delete_adaptive_index "${OTHER_SLOT_NAME}"

  mirror_slot_overlay
  write_sync_receipt "${state_sha256}" "${OTHER_SLOT_NAME}"
  log "wrote sync receipt: ${SYNC_RECEIPT_FILE}"

  "${RAUC_BIN}" status mark-good other >/dev/null || die "rauc status mark-good other failed"
  if [[ "${OTHER_SLOT_DISPOSITION}" == clean ]]; then
    trap - TERM
  else
    trap 'TERM_PENDING=1' TERM
    consume_install_record
  fi
  log "slot-sync complete: ${OTHER_SLOT_NAME} mirrored and marked good"
  return 0
}

# rauc_uninterruptible <args> — a RAUC client that ignores SIGTERM. The unit's
# control-group stop signals every process, and an ignored disposition is the
# only one that survives exec, so the client always completes its call.
rauc_uninterruptible() {
  ( trap '' TERM; exec "${RAUC_BIN}" "$@" >/dev/null )
}

# invalidate_install_record — before any byte of the other slot changes,
# persist the identity of the install it holds. The activation helper refuses
# to arm or activate that identity, so neither it nor CeraUI can select an
# interrupted mirror as the bundle. Runs under the activation lock, with the
# slot already bad; RAUC's boot selection is left alone until the mirror is
# verified.
invalidate_install_record() {
  [[ -n "${OTHER_SLOT_INSTALL}" ]] || die "install identity of ${OTHER_SLOT_NAME} is unknown; ${OTHER_SLOT_NAME} is bad and unchanged"
  mkdir -p -- "$(dirname "${SLOT_SYNC_INVALIDATED}")" &&
    kernel_atomic_write "${SLOT_SYNC_INVALIDATED}" "${OTHER_SLOT_INSTALL}" \
    || die "cannot persist ${SLOT_SYNC_INVALIDATED}; ${OTHER_SLOT_NAME} is bad and unchanged"
  log "recorded the install on ${OTHER_SLOT_NAME} (${OTHER_SLOT_INSTALL}) as invalidated before overwriting it"
}

# consume_install_record — after the verified mirror is marked good, activate
# the target, then the booted slot again: the target's record reads activated
# at or after installed (no helper or CeraUI path treats the mirror as a
# pending bundle any more) and the booted slot stays primary. Power loss or a
# failure between the two calls can only boot the verified mirror. Both RAUC
# clients ignore SIGTERM (the unit stops its whole control group) and always
# run. The invalidation marker goes only once RAUC reads the record as clean.
consume_install_record() {
  local other_rc=0 booted_rc=0
  trap 'TERM_PENDING=1' TERM
  rauc_uninterruptible status mark-active other || other_rc=$?
  rauc_uninterruptible status mark-active booted || booted_rc=$?
  trap - TERM
  [[ "${booted_rc}" -eq 0 ]] || die "rauc status mark-active booted failed (rc=${booted_rc}); ${OTHER_SLOT_NAME} holds the verified mirror and may boot next"
  [[ "${other_rc}" -eq 0 ]] || die "rauc status mark-active other failed (rc=${other_rc}); ${OTHER_SLOT_NAME} holds the verified mirror and its install stays invalidated"
  load_rauc_status
  resolve_other_rootfs_slot || die "other slot could not be resolved again after recording its activation"
  classify_other_slot
  if [[ "${OTHER_SLOT_DISPOSITION}" != clean ]]; then
    log "RAUC still reports the install on ${OTHER_SLOT_NAME} as newer than its activation (is the clock behind the install stamp?); it stays invalidated, so the helper refuses it"
  else
    rm -f -- "${SLOT_SYNC_INVALIDATED}" && "${SYNC_BIN}" "$(dirname "${SLOT_SYNC_INVALIDATED}")" \
      || die "cannot remove ${SLOT_SYNC_INVALIDATED}"
    log "recorded the replaced install on ${OTHER_SLOT_NAME} as activated; booted slot stays primary"
  fi
  if [[ "${TERM_PENDING}" -eq 1 ]]; then
    fail "SIGTERM received while recording the activation; ${OTHER_SLOT_NAME} holds the verified mirror"
    exit 143
  fi
}

# Called only after the complete verified mirror. An invalid overlay is evidence
# of changed bytes, so acknowledgement or failed attempts must never remove it.
mirror_slot_overlay() {
  local booted other source target
  booted="$(json_field "$(booted_rootfs_slot_object)" bootname)"
  other="$(json_field "${OTHER_SLOT_OBJECT}" bootname)"
  [[ "${booted}" =~ ^[AB]$ && "${other}" =~ ^[AB]$ && "${booted}" != "${other}" ]] \
    || die "overlay slot identity invalid"
  source="${UPDATE_STATE_DIR}/slot-overlay-${booted}.json"
  target="${UPDATE_STATE_DIR}/slot-overlay-${other}.json"
  if [[ -f "${source}" ]]; then
    kernel_atomic_write "${target}" "$(<"${source}")" || die "overlay mirror failed"
  else
    rm -f -- "${target}" || die "overlay removal failed"
  fi
  "${SYNC_BIN}" "${UPDATE_STATE_DIR}" || die "overlay directory sync failed"
}

main() {
  case "${1:-}" in
    check) cmd_check ;;
    run) cmd_run ;;
    observe) cmd_observe ;;
    confirm) cmd_confirm ;;
    *)
      printf 'usage: %s check|run|observe|confirm\n' "${PROG}" >&2
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi

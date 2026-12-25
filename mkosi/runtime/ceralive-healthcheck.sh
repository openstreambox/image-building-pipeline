#!/bin/bash
#
# ceralive-healthcheck.sh — gate RAUC `mark-good` on REAL streaming health.
# Default: assess health. --mark-good: confirmation phase after boot-complete.target.
#
# THE HIGHEST-SEVERITY OPERATIONAL TRAP (decisions.md / task 29): a bad bundle
# that merely BOOTS but cannot ENCODE must NOT confirm itself. A naive "kernel
# booted → mark-good" healthcheck would permanently brick every device that
# received that update (recovery = physical reflash). So this script proves the
# streaming stack actually works before boot-complete.target permits the separate
# confirmation unit to call `rauc mark-good`; if it does not,
# the slot is left UNCONFIRMED until the bootcount adapter exhausts its
# attempts (see platform/boot/ceralive-rauc-boot-adapter.sh + ceralive-boot-state).
#
# HEALTH CHECKS, IN ORDER (ALL must pass within HEALTHCHECK_TIMEOUT):
#   1. ceralive.service is active/running, has run for HEALTHCHECK_MIN_ACTIVE_SEC
#      (at least 30 s) and has NRestarts=0 this boot — the Bun/CeraUI binary that
#      drives cerastream/srtla is up AND stays up. `is-active` alone confirmed a
#      release that crashed every 20 s: Restart=always made each probe see a fresh
#      process. A restart count never returns to 0 by waiting, so NRestarts>0
#      fails at once.
#   2. cerastream binary present + LOADS   — --version under a hard timeout must
#   3. srtla_send binary present + LOADS      exit 0; a dynamic loader failure
#                                            (missing libsrt / wrong arch) or a
#                                            crash is the canonical can't-encode
#                                            signature → hard fail.
#   4. SRT/SRTLA port reachable            — TCP connect to IRL_SERVER_HOST:PORT;
#                                            WARN only, never fatal.
#
# "REACHABLE" = a TCP connection to the SRT port succeeds. SRT/SRTLA itself is
# UDP; this is deliberately NOT a full SRT handshake (inherited wisdom + brief):
# a successful TCP connect proves the network path + that the cloud edge is
# listening, which is sufficient to confirm reach. The reach check is SKIPPED
# (non-fatal) on a fresh OFFLINE device — when IRL_SERVER_HOST is unset (not yet
# provisioned) OR no non-loopback network interface is up (no link, so no path to
# any receiver). In BOTH cases the local stack checks (service active + binaries
# load) still gate mark-good, so a can't-encode image is still caught and still
# rolls back; a healthy device with no SRT receiver can confirm itself and avoid a
# first-boot rollback loop (the highest brick risk on a single-slot image). A
# configured receiver that does not answer is only a WARN: a receiver outage, a
# captive portal, a modem without data or a UDP-only receiver says nothing about
# the slot, and three such boots would otherwise abandon a good slot.
#
# CONFIRMATION (--mark-good) first waits (bounded) until the app's current
# invocation has run for HEALTHCHECK_CONFIRM_ACTIVE_SEC (at least 60 s, and never
# less than HEALTHCHECK_MIN_ACTIVE_SEC) without a restart and the boot is past
# HEALTHCHECK_MIN_UPTIME_SEC (at least 60 s), then re-runs the storage, dpkg and
# kernel guards and samples the app once more right before `rauc mark-good`; if
# that sample's pulse went stale during the guards it re-samples the app alone
# until its next pulse, within one deadline. A restart is final. The 60 s app
# window covers a
# release that dies 45 s after READY; the uptime floor sits past the stream start
# decision (about 25 s), so a box that hangs soon after it starts streaming spends
# its attempts and falls back instead of refilling its budget on every watchdog
# lap. Later crashes and hangs are outside this gate.
#
# PROGRESS: when the app runs under a systemd watchdog, it must have sent
# WATCHDOG=1 since it became active, and the last one must be at most
# MAX_PULSE_AGE_SEC old, at the end of the confirmation wait and again at the
# sample right before RAUC. A frozen main loop keeps the unit active/running with
# NRestarts=0 until WatchdogSec expires; without this it could be confirmed in
# that gap. CeraUI pulses at least every second; an older backend that pulses
# every WatchdogSec/2 is polled (at most MAX_CONFIRM_POLL_SEC apart) until a
# fresh pulse is seen, within the deadline. After the guards only the app is
# re-sampled (PROGRESS_POLL_SEC apart): a pulse older than WatchdogSec/2 +
# MAX_PULSE_AGE_SEC there is a missed pulse and refuses. The boot assessment
# does not check pulses.
#
# TIME: every deadline and age uses boot uptime (/proc/uptime, CLOCK_BOOTTIME),
# compared with systemd's CLOCK_MONOTONIC stamps in microseconds. The two agree
# while the box never suspends, which these boxes do not. The wall clock steps
# when chrony first syncs a box without an RTC, which would expire a wall-clock
# deadline at once.
#
# CONFIG (all overridable from /data/ceralive/update.conf; never hardcoded):
#   IRL_SERVER_HOST            irl-srt-server host (empty/offline → skip reach)
#   IRL_SERVER_SRT_PORT        SRT/SRTLA port                       (default 9000)
#   HEALTHCHECK_TIMEOUT        overall seconds to reach health      (default 90);
#                              a young app may run past it until its window ends
#   HEALTHCHECK_RETRY_INTERVAL seconds between attempts             (default 5)
#   HEALTHCHECK_MIN_ACTIVE_SEC app stable window   (default 30, never below 30)
#   HEALTHCHECK_CONFIRM_ACTIVE_SEC app stable window at confirmation
#                                                  (default 60, never below 60)
#   HEALTHCHECK_MIN_UPTIME_SEC confirmation floor  (default 60, never below 60)
#
# IDEMPOTENCY is per BOOT, not per install: the bootloader spends an attempt on
# every boot, including an ordinary reboot of the same slot. /data is shared,
# so only a marker carrying this kernel boot_id can suppress repeated checks.
#
# This is a standalone DEVICE script: it does NOT source the repo lib/common.sh
# (not present on the device). setup_boot_healthcheck (customize/postinst-lib.sh)
# installs this file as is; there is no inline copy to keep in sync.
#
# NOTE: not `set -e` — the checks are EXPECTED to fail transiently and are retried;
# each is evaluated explicitly so a failing probe never aborts the retry loop.
# shellcheck shell=bash

set -uo pipefail

PROG="ceralive-healthcheck"

state_lib="$(dirname "${BASH_SOURCE[0]}")/ceralive-kernel-state-lib.sh"
[[ -f "${state_lib}" ]] || state_lib=/usr/lib/ceralive/ceralive-kernel-state-lib.sh
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-${state_lib}}"

# --- config: defaults first, then /data/ceralive/update.conf overrides them ----
CONF="${CERALIVE_HEALTHCHECK_CONF:-/data/ceralive/update.conf}"
MARKER="${CERALIVE_HEALTHCHECK_MARKER:-/data/ceralive/.slot-marked-good}"
BOOT_ID_FILE="${CERALIVE_HEALTHCHECK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
ASSESSMENT="${CERALIVE_HEALTHCHECK_ASSESSMENT:-/run/ceralive/health-assessment}"
# The first app invocation confirmed in this boot (see resolve_pinned_invocation).
PIN="${CERALIVE_HEALTHCHECK_PIN:-${ASSESSMENT%/*}/confirmed-invocation}"
PARTLABEL_FAILURE="${CERALIVE_PARTLABEL_FAILURE:-/run/ceralive/partlabel-guard.failed}"
UPDATES_DIR="${CERALIVE_DPKG_UPDATES_DIR:-/var/lib/dpkg/updates}"
DPKG_STATUS_FILE="${CERALIVE_DPKG_STATUS_FILE:-/var/lib/dpkg/status}"
HEALTHY_STATE_FILE="${CERALIVE_HEALTHY_STATE_FILE:-${CERALIVE_UPDATE_STATE_DIR:-/data/ceralive/update-state}/healthy-state.json}"
OS_RELEASE_FILE="${CERALIVE_OS_RELEASE_FILE:-/etc/os-release}"
IMAGE_VERSION_FILE="${CERALIVE_IMAGE_VERSION_FILE:-/etc/ceralive/image-build-commit}"
CMDLINE_FILE="${CERALIVE_HEALTHCHECK_CMDLINE_FILE:-/proc/cmdline}"
DEBUG_MARKER="${CERALIVE_DEBUG_MARKER:-/etc/ceralive/debug-image}"
FORCE_FAIL_MARKER="${CERALIVE_FORCE_HEALTHCHECK_FAIL:-/etc/ceralive/testing/force-healthcheck-fail}"
BOOT_ID=""
PINNED=""

CERALIVE_SERVICE="${CERALIVE_SERVICE:-ceralive.service}"
IRL_SERVER_HOST=""
IRL_SERVER_SRT_PORT="9000"
HEALTHCHECK_TIMEOUT="90"
HEALTHCHECK_RETRY_INTERVAL="5"
HEALTHCHECK_MIN_ACTIVE_SEC="30"
HEALTHCHECK_MIN_UPTIME_SEC="60"
HEALTHCHECK_CONFIRM_ACTIVE_SEC="60"
# Floors that /data/ceralive/update.conf can raise but never lower.
MIN_ACTIVE_FLOOR=30
MIN_UPTIME_FLOOR=60
CONFIRM_ACTIVE_FLOOR=60
# Oldest accepted watchdog pulse of a watchdog-supervised app (not configurable).
MAX_PULSE_AGE_SEC=10
# Confirmation polls at most this far apart, whatever HEALTHCHECK_RETRY_INTERVAL
# says, so it cannot keep missing a WatchdogSec/2 pulse cadence.
MAX_CONFIRM_POLL_SEC=5
# After the guards, a stale pulse is re-sampled this often (service state only,
# no guards) until the app's next pulse; see final_sample.
PROGRESS_POLL_SEC=1
# Set by mark_good: one deadline for the whole confirmation, in boot uptime.
CONFIRM_DEADLINE=0
UPTIME_FILE="${CERALIVE_HEALTHCHECK_UPTIME_FILE:-/proc/uptime}"
SLEEP_BIN="${CERALIVE_HEALTHCHECK_SLEEP_BIN:-sleep}"
# Set by check_service_active: the app restarted this boot (terminal), or it is
# active/running but younger than its window (worth waiting for).
SERVICE_FLAPPED=0
SERVICE_YOUNG=0
SVC_INVOCATION=""
# Also set by check_service_active when the app has a watchdog: its WatchdogUSec
# in microseconds (-1 when unreadable) and the age of its last pulse (-1 when
# it has none from this invocation). 0 / -1 without a watchdog.
SVC_WATCHDOG_US=0
SVC_PULSE_AGE_US=-1
UPTIME_NOW=0
UPTIME_US=0

# Per-probe guards (kept short so a misbehaving binary/port can never hang boot).
BIN_PROBE_TIMEOUT="${BIN_PROBE_TIMEOUT:-5}"
SRT_CONNECT_TIMEOUT="${SRT_CONNECT_TIMEOUT:-5}"

# Test seams: stubbed in the offline proof harness; the real tools on device.
RAUC_BIN="${RAUC_BIN:-rauc}"
DPKG_BIN="${DPKG_BIN:-dpkg}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
# Streaming binaries to probe (resolved via PATH; /usr/bin on device).
# cerastream replaced ceracoder as the sole streaming engine (retired 2026-06-11).
CERASTREAM_BIN="${CERASTREAM_BIN:-cerastream}"
SRTLA_SEND_BIN="${SRTLA_SEND_BIN:-srtla_send}"
# Link-state probe (iproute2); stubbed in the offline proof harness.
IP_BIN="${IP_BIN:-ip}"
# HTTP(S) control-plane probe (task 15): curl hits the browser front door
# (ceralive-button-ingress) on :80 and :443; stubbed in the offline proof harness.
CURL_BIN="${CURL_BIN:-curl}"
HTTP_PROBE_TIMEOUT="${HTTP_PROBE_TIMEOUT:-5}"
HTTP_STATUS_PATH="${HTTP_STATUS_PATH:-/status}"

ts()   { date -u +%H:%M:%SZ; }
log()  { printf '%s %s: %s\n' "$(ts)" "${PROG}" "$*"; }
# FAIL_QUIET holds back FAIL lines (the last one stays in LAST_FAIL) while the
# last sample repeats, so a healthy wait logs once, not once a second.
FAIL_QUIET=0
LAST_FAIL=""
fail() {
  LAST_FAIL="$*"
  (( FAIL_QUIET )) && return 0
  printf '%s %s: FAIL: %s\n' "$(ts)" "${PROG}" "$*" >&2
}

guard_violation() {
  fail "PARTLABEL guard: $*"
  mkdir -p "$(dirname "${PARTLABEL_FAILURE}")" &&
    printf '%s\n' "$*" >>"${PARTLABEL_FAILURE}"
  return 0
}

partlabel_guard() {
  local fstab="${CERALIVE_PARTLABEL_FSTAB:-/etc/fstab}"
  local conf="${CERALIVE_PARTLABEL_RAUC_CONF:-/etc/rauc/system.conf}"
  local lsblk_bin="${CERALIVE_PARTLABEL_LSBLK:-lsblk}"
  local findmnt_bin="${CERALIVE_PARTLABEL_FINDMNT:-findmnt}"
  local rows path parent label type line mount source disk="" expected actual
  local -A parents=() labels=() devices=()
  local -a refs=()
  rm -f -- "${PARTLABEL_FAILURE}" || return 1
  if ! rows="$("${lsblk_bin}" -P -o PATH,PKNAME,PARTLABEL,TYPE)"; then
    guard_violation 'lsblk partition inventory unavailable'; return
  fi
  while IFS= read -r line; do
    [[ "${line}" =~ ^PATH=\"([^\"]*)\"[[:space:]]PKNAME=\"([^\"]*)\"[[:space:]]PARTLABEL=\"([^\"]*)\"[[:space:]]TYPE=\"([^\"]*)\"$ ]] || {
      guard_violation "malformed lsblk row: ${line}"; return;
    }
    path="${BASH_REMATCH[1]}"; parent="${BASH_REMATCH[2]##*/}"
    label="${BASH_REMATCH[3]}"; type="${BASH_REMATCH[4]}"
    [[ "${type}" == part ]] || continue
    if [[ -z "${path}" || -z "${parent}" ]]; then
      guard_violation "partition has no device or parent disk: ${line}"; return
    fi
    parents["${path}"]="${parent}"
    devices["${path}"]="${label}"
    if [[ -n "${label}" ]]; then
      if [[ -n "${labels[${label}]:-}" && "${labels[${label}]}" != "${parent}" ]]; then
        labels["${label}"]+=" ${parent}"
      else
        labels["${label}"]="${parent}"
      fi
    fi
  done <<<"${rows}"
  if [[ ! -r "${fstab}" || ! -r "${conf}" ]]; then
    guard_violation "fstab or RAUC system.conf unavailable: ${fstab} ${conf}"; return
  fi
  local boot_mount=/boot
  if grep -qx 'bootloader=grub' "$conf"; then boot_mount=/boot/efi; fi
  for mount in "$boot_mount" /data; do
    expected="$(awk -v mount="${mount}" '$1 ~ /^PARTLABEL=/ && $2 == mount {sub(/^PARTLABEL=/,"",$1); print $1}' "${fstab}")"
    [[ -n "${expected}" && "${expected}" != *$'\n'* ]] || {
      guard_violation "fstab ${mount} PARTLABEL missing or ambiguous: ${expected}"; return;
    }
    refs+=("${expected}")
  done
  for mount in 0 1; do
    expected="$(awk -v section="[slot.rootfs.${mount}]" '$0 == section {inside=1; next} /^\[/ {inside=0} inside && /^device=\/dev\/disk\/by-partlabel\// {sub(/^device=\/dev\/disk\/by-partlabel\//, ""); print}' "${conf}")"
    [[ -n "${expected}" && "${expected}" != *$'\n'* ]] || {
      guard_violation "RAUC rootfs.${mount} PARTLABEL missing or ambiguous: ${expected}"; return;
    }
    refs+=("${expected}")
  done
  for label in "${refs[@]}"; do
    if [[ -z "${labels[${label}]:-}" ]]; then
      guard_violation "referenced PARTLABEL=${label} absent on all disks"; return
    fi
    if [[ "${labels[${label}]}" == *' '* ]]; then
      guard_violation "duplicate PARTLABEL=${label} across disks ${labels[${label}]}"; return
    fi
  done
  for mount in / "$boot_mount" /data; do
    source="$("${findmnt_bin}" -n -o SOURCE "${mount}")" || {
      guard_violation "${mount} mount source unavailable"; return;
    }
    source="$(readlink -f -- "${source}")" || {
      guard_violation "${mount} source cannot be resolved: ${source}"; return;
    }
    parent="${parents[${source}]:-}"
    [[ -n "${parent}" ]] || { guard_violation "${mount} source ${source} is not an inventoried partition"; return; }
    if [[ -n "${disk}" && "${parent}" != "${disk}" ]]; then
      guard_violation "cross-disk mount: / on ${disk}, ${mount} on ${parent} (${source})"; return
    fi
    disk="${parent}"
    if [[ "${mount}" != / ]]; then
      if [[ "${mount}" == "$boot_mount" ]]; then expected="${refs[0]}"; else expected="${refs[1]}"; fi
      actual="${devices[${source}]:-}"
      [[ "${actual}" == "${expected}" ]] || {
        guard_violation "${mount} source ${source} has PARTLABEL=${actual}, fstab expects ${expected}"; return;
      }
    else
      actual="${devices[${source}]:-}"
      [[ "${actual}" == "${refs[2]}" || "${actual}" == "${refs[3]}" ]] || {
        guard_violation "/ source ${source} has PARTLABEL=${actual}, RAUC expects ${refs[2]} or ${refs[3]}"; return;
      }
    fi
  done
  log "PARTLABEL guard: /, $boot_mount and /data on ${disk}; referenced labels unique"
}

partlabel_guard_ok() {
  if [[ -e "${PARTLABEL_FAILURE}" ]]; then
    fail "PARTLABEL guard refused mark-good: $(<"${PARTLABEL_FAILURE}")"
    return 1
  fi
}

dpkg_integrity_ok() {
  local audit
  local -a entries
  [[ -d "${UPDATES_DIR}" && -r "${DPKG_STATUS_FILE}" ]] || { fail 'dpkg database unavailable'; return 1; }
  shopt -s nullglob dotglob
  entries=("${UPDATES_DIR}"/*)
  shopt -u nullglob dotglob
  if ((${#entries[@]} > 0)); then
    fail 'dpkg updates directory is not empty'
    return 1
  fi
  if ! audit="$("${DPKG_BIN}" --audit 2>&1)" || [[ -n "${audit}" ]]; then
    fail "dpkg audit failed: ${audit}"
    return 1
  fi
}

drill_guard_ok() {
  if [[ -e "${DEBUG_MARKER}" && -e "${FORCE_FAIL_MARKER}" ]]; then
    fail 'debug-image healthcheck failure injection armed'
    return 1
  fi
}

current_build_id() {
  local id=""
  if [[ -r "${OS_RELEASE_FILE}" ]]; then
    id="$(sed -n 's/^BUILD_ID=//p' "${OS_RELEASE_FILE}" | head -n1 | tr -d '"')"
  fi
  if [[ -z "${id}" && -r "${IMAGE_VERSION_FILE}" ]]; then
    id="$(tr -d '\n' <"${IMAGE_VERSION_FILE}")"
  fi
  [[ "${id}" =~ ^[a-zA-Z0-9._:+-]+$ ]] || return 1
  printf '%s' "${id}"
}

boot_slot() {
  local cmdline token slot=""
  [[ -r "${CMDLINE_FILE}" ]] || return 1
  cmdline="$(<"${CMDLINE_FILE}")" || return 1
  for token in ${cmdline}; do
    case "${token}" in
      cera_slot=*) slot="${token#cera_slot=}" ;;
      rauc.slot=*)
        [[ -z "${slot}" || "${slot}" == "${token#rauc.slot=}" ]] || return 1
        slot="${token#rauc.slot=}"
        ;;
    esac
  done
  [[ "${slot}" == A || "${slot}" == B ]] || return 1
  printf '%s' "${slot}"
}

stage_healthy_state() {
  local slot="$1" build_id="$2" status_sha="$3" recorded_at temporary
  recorded_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  temporary="${HEALTHY_STATE_FILE}.tmp.$$"
  mkdir -p "$(dirname "${HEALTHY_STATE_FILE}")" || return 1
  if ! printf '{"boot_id":"%s","slot":"%s","build_id":"%s","dpkg_status_sha256":"%s","recorded_at":"%s"}\n' \
    "${BOOT_ID}" "${slot}" "${build_id}" "${status_sha}" "${recorded_at}" >"${temporary}" ||
    ! sync "${temporary}"; then
    rm -f "${temporary}"
    return 1
  fi
}

healthy_state_matches_boot() {
  [[ -r "${HEALTHY_STATE_FILE}" ]] || return 1
  local build_id status_sha
  build_id="$(current_build_id)" || return 1
  status_sha="$(sha256sum "${DPKG_STATUS_FILE}" | cut -d' ' -f1)" || return 1
  grep -Fq '"boot_id":"'"${BOOT_ID}"'"' "${HEALTHY_STATE_FILE}" &&
    grep -Fq '"build_id":"'"${build_id}"'"' "${HEALTHY_STATE_FILE}" &&
    grep -Fq '"dpkg_status_sha256":"'"${status_sha}"'"' "${HEALTHY_STATE_FILE}"
}

load_conf() {
  if [ -r "${CONF}" ]; then
    log "reading config from ${CONF}"
    # shellcheck disable=SC1090
    . "${CONF}"
  else
    log "no readable ${CONF} — using built-in defaults (reach check skipped if IRL_SERVER_HOST unset)"
  fi
}

# Boot uptime (CLOCK_BOOTTIME): whole seconds into UPTIME_NOW, microseconds into
# UPTIME_US. /proc/uptime has two decimals.
read_uptime() {
  local up rest sec frac
  read -r up rest <"${UPTIME_FILE}" 2>/dev/null || return 1
  [[ "${up}" =~ ^([0-9]+)(\.([0-9]{1,6}))?$ ]] || return 1
  sec="${BASH_REMATCH[1]}"
  frac="${BASH_REMATCH[3]}000000"
  UPTIME_NOW=$(( 10#${sec} ))
  UPTIME_US=$(( UPTIME_NOW * 1000000 + 10#${frac:0:6} ))
}

# The conf is sourced shell: validate what it set, and keep the floors.
enforce_limits() {
  [[ "${HEALTHCHECK_TIMEOUT}" =~ ^[0-9]+$ ]] || HEALTHCHECK_TIMEOUT=90
  [[ "${HEALTHCHECK_RETRY_INTERVAL}" =~ ^[1-9][0-9]*$ ]] || HEALTHCHECK_RETRY_INTERVAL=5
  if ! [[ "${HEALTHCHECK_MIN_ACTIVE_SEC}" =~ ^[0-9]+$ ]] ||
    (( HEALTHCHECK_MIN_ACTIVE_SEC < MIN_ACTIVE_FLOOR )); then
    HEALTHCHECK_MIN_ACTIVE_SEC="${MIN_ACTIVE_FLOOR}"
  fi
  if ! [[ "${HEALTHCHECK_MIN_UPTIME_SEC}" =~ ^[0-9]+$ ]] ||
    (( HEALTHCHECK_MIN_UPTIME_SEC < MIN_UPTIME_FLOOR )); then
    HEALTHCHECK_MIN_UPTIME_SEC="${MIN_UPTIME_FLOOR}"
  fi
  if ! [[ "${HEALTHCHECK_CONFIRM_ACTIVE_SEC}" =~ ^[0-9]+$ ]] ||
    (( HEALTHCHECK_CONFIRM_ACTIVE_SEC < CONFIRM_ACTIVE_FLOOR )); then
    HEALTHCHECK_CONFIRM_ACTIVE_SEC="${CONFIRM_ACTIVE_FLOOR}"
  fi
  # Confirmation never asks less of an invocation than the assessment did.
  if (( HEALTHCHECK_CONFIRM_ACTIVE_SEC < HEALTHCHECK_MIN_ACTIVE_SEC )); then
    HEALTHCHECK_CONFIRM_ACTIVE_SEC="${HEALTHCHECK_MIN_ACTIVE_SEC}"
  fi
}

# systemd prints WatchdogUSec as a timespan ("1min 30s", "30s", "1.500000s").
# Prints microseconds; fails on anything else.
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

# Step 1 — the primary health signal: the app that loads the streaming stack,
# up and staying up for [window] seconds (default HEALTHCHECK_MIN_ACTIVE_SEC).
# With "pulse" as the second argument (the confirmation wait) its watchdog must
# also show progress. Sets SERVICE_FLAPPED / SERVICE_YOUNG for the callers; a
# stale pulse counts as young (worth waiting for: an older backend pulses again
# within WatchdogSec/2, and a frozen app is killed by its watchdog, which then
# shows as a restart).
check_service_active() {
  local window="${1:-${HEALTHCHECK_MIN_ACTIVE_SEC}}" want_pulse="${2:-}"
  local out key val active="" sub="" restarts="" enter="" invocation="" age_us age
  local wd_usec="" wd_stamp="" pulse_age_us
  SERVICE_FLAPPED=0
  SERVICE_YOUNG=0
  SVC_WATCHDOG_US=0
  SVC_PULSE_AGE_US=-1
  if ! out="$("${SYSTEMCTL_BIN}" show "${CERALIVE_SERVICE}" -p ActiveState -p SubState \
      -p NRestarts -p ActiveEnterTimestampMonotonic -p InvocationID \
      -p WatchdogUSec -p WatchdogTimestampMonotonic 2>/dev/null)"; then
    fail "${CERALIVE_SERVICE} state unreadable"
    return 1
  fi
  while IFS='=' read -r key val; do
    case "${key}" in
      ActiveState) active="${val}" ;;
      SubState) sub="${val}" ;;
      NRestarts) restarts="${val}" ;;
      ActiveEnterTimestampMonotonic) enter="${val}" ;;
      InvocationID) invocation="${val}" ;;
      WatchdogUSec) wd_usec="${val}" ;;
      WatchdogTimestampMonotonic) wd_stamp="${val}" ;;
    esac
  done <<<"${out}"
  if ! [[ "${restarts}" =~ ^[0-9]+$ && "${enter}" =~ ^[0-9]+$ &&
    "${invocation}" =~ ^[0-9a-f]{32}$ ]]; then
    fail "${CERALIVE_SERVICE} state unreadable"
    return 1
  fi
  if (( restarts != 0 )); then
    SERVICE_FLAPPED=1
    fail "${CERALIVE_SERVICE} restarted ${restarts} time(s) this boot — a crash-looping release is not confirmed"
    return 1
  fi
  if [[ "${active}" != active || "${sub}" != running ]]; then
    fail "${CERALIVE_SERVICE} is ${active:-unknown}/${sub:-unknown}, not active/running"
    return 1
  fi
  read_uptime || { fail 'boot uptime unreadable'; return 1; }
  age_us=$(( UPTIME_US - enter ))
  age=$(( age_us / 1000000 ))
  SVC_INVOCATION="${invocation}"
  if (( age_us < window * 1000000 )); then
    SERVICE_YOUNG=1
    fail "${CERALIVE_SERVICE} active for ${age}s, needs ${window}s without a restart"
    return 1
  fi
  # WatchdogUSec is a formatted timespan ("0" or "infinity" when off). Absent
  # (an older systemd) or off: the app has no watchdog and no progress signal.
  if [[ "${want_pulse}" == pulse && -n "${wd_usec}" && "${wd_usec}" != 0 &&
    "${wd_usec}" != infinity ]]; then
    SVC_WATCHDOG_US="$(timespan_us "${wd_usec}")" || SVC_WATCHDOG_US=-1
    if ! [[ "${wd_stamp}" =~ ^[0-9]+$ ]] || (( wd_stamp < enter )); then
      SERVICE_YOUNG=1
      fail "${CERALIVE_SERVICE} watchdog has no pulse from this invocation"
      return 1
    fi
    pulse_age_us=$(( UPTIME_US - wd_stamp ))
    SVC_PULSE_AGE_US="${pulse_age_us}"
    if (( pulse_age_us > MAX_PULSE_AGE_SEC * 1000000 )); then
      SERVICE_YOUNG=1
      fail "${CERALIVE_SERVICE} last watchdog pulse $(( pulse_age_us / 1000000 ))s ago (max ${MAX_PULSE_AGE_SEC}s): main loop not progressing"
      return 1
    fi
  fi
  log "OK: ${CERALIVE_SERVICE} active/running for ${age}s, NRestarts=0, invocation ${invocation}"
  return 0
}

# One deadline for the whole confirmation. It starts at the uptime floor, so
# raising the floor in update.conf cannot leave a healthy box too little time.
set_confirm_deadline() {
  local start
  read_uptime || { fail 'boot uptime unreadable'; return 1; }
  start="${UPTIME_NOW}"
  (( start >= HEALTHCHECK_MIN_UPTIME_SEC )) || start="${HEALTHCHECK_MIN_UPTIME_SEC}"
  CONFIRM_DEADLINE=$(( start + HEALTHCHECK_TIMEOUT + HEALTHCHECK_CONFIRM_ACTIVE_SEC ))
}

# Sleep one confirmation poll, or fail once CONFIRM_DEADLINE has passed.
confirm_poll() {
  local poll="${HEALTHCHECK_RETRY_INTERVAL}"
  (( poll <= MAX_CONFIRM_POLL_SEC )) || poll="${MAX_CONFIRM_POLL_SEC}"
  read_uptime || { fail 'boot uptime unreadable'; return 1; }
  if (( UPTIME_NOW >= CONFIRM_DEADLINE )); then
    fail "${CERALIVE_SERVICE} not stable for confirmation in time — slot left unconfirmed"
    return 1
  fi
  "${SLEEP_BIN}" "${poll}"
}

# Confirmation phase: wait until the app's invocation has served the
# confirmation window with a fresh pulse and the boot is past the uptime floor.
# Bounded by CONFIRM_DEADLINE; a restart is final.
wait_confirmable() {
  local assessed="$1"
  while :; do
    if check_service_active "${HEALTHCHECK_CONFIRM_ACTIVE_SEC}" pulse; then
      if [[ -n "${assessed}" && "${SVC_INVOCATION}" != "${assessed}" ]]; then
        log "NOTE: ${CERALIVE_SERVICE} invocation changed since the assessment (${assessed} -> ${SVC_INVOCATION}); the new one passed its own window"
        assessed="${SVC_INVOCATION}"
      fi
      read_uptime || { fail 'boot uptime unreadable'; return 1; }
      if (( UPTIME_NOW >= HEALTHCHECK_MIN_UPTIME_SEC )); then
        return 0
      fi
      log "boot uptime ${UPTIME_NOW}s; confirmation waits for ${HEALTHCHECK_MIN_UPTIME_SEC}s"
    elif (( SERVICE_FLAPPED )); then
      return 1
    fi
    confirm_poll || return 1
  done
}

# Steps 2 & 3 — a streaming binary exists, is executable and starts. cerastream
# and srtla_send both answer --version with exit 0 before they open a device, a
# socket or a config, so any other exit is a binary that cannot run in this slot:
# a missing library (127), library version (1) or symbol (127), an illegal
# instruction (132). That is the real "boots but can't encode" signature.
check_binary() {
  local bin="$1"
  local path out rc
  path="$(command -v "${bin}" 2>/dev/null || true)"
  if [ -z "${path}" ] || [ ! -x "${path}" ]; then
    fail "streaming binary '${bin}' is missing or not executable"
    return 1
  fi
  out="$(timeout "${BIN_PROBE_TIMEOUT}" "${path}" --version </dev/null 2>&1)"
  rc=$?
  if [ "${rc}" -eq 124 ]; then
    fail "streaming binary '${path}' hung on probe (timed out after ${BIN_PROBE_TIMEOUT}s)"
    return 1
  fi
  if printf '%s' "${out}" | grep -qiE 'error while loading shared libraries|cannot open shared object'; then
    fail "streaming binary '${path}' cannot load its shared libraries (broken encode stack): ${out}"
    return 1
  fi
  if [ "${rc}" -ne 0 ]; then
    fail "streaming binary '${path}' does not start (--version exit ${rc}): ${out}"
    return 1
  fi
  log "OK: streaming binary '${path}' present and loads"
  return 0
}

# True when at least one non-loopback link is administratively up — i.e. there is
# some interface on which an SRT receiver could be reached. A fresh OFFLINE device
# has only `lo`, so this is false and the reach probe is skipped (see below). If
# `ip` is unavailable we conservatively report "no network" and skip rather than
# fail, because the local stack checks still gate mark-good.
network_is_up() {
  command -v "${IP_BIN}" >/dev/null 2>&1 || return 1
  "${IP_BIN}" -o link show up 2>/dev/null | grep -v ' lo:' | grep -q 'state UP'
}

# Step 4 — TCP reach to the SRT/SRTLA port (NOT a full SRT handshake; see header).
check_srt_reach() {
   if [ -z "${IRL_SERVER_HOST:-}" ]; then
     log "SKIP: IRL_SERVER_HOST unset in ${CONF} — cannot test SRT reach; relying on local stack checks"
     return 0
   fi
   if ! network_is_up; then
     log "SKIP: no non-loopback interface up (offline device) — SRT reach not testable; relying on local stack checks"
     return 0
   fi
   local host="${IRL_SERVER_HOST}"
   local port="${IRL_SERVER_SRT_PORT:-9000}"
   if command -v nc >/dev/null 2>&1; then
     if nc -z -w"${SRT_CONNECT_TIMEOUT}" "${host}" "${port}" >/dev/null 2>&1; then
       log "OK: SRT port reachable (tcp ${host}:${port})"
       return 0
     fi
   elif timeout "${SRT_CONNECT_TIMEOUT}" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
     log "OK: SRT port reachable (tcp ${host}:${port} via /dev/tcp)"
     return 0
   fi
   # Outside network state says nothing about the slot: warn, never fail.
   printf '%s %s: WARN: SRT port NOT reachable (tcp %s:%s) — receiver or uplink down; this does NOT block mark-good\n' \
     "$(ts)" "${PROG}" "${host}" "${port}" >&2
   return 0
}

# Step 5 — mDNS self-resolution (non-fatal; warns on failure but does not block mark-good).
# The ceralive-hostname.service establishes Avahi ownership before ceralive.service, so
# by the time this healthcheck runs the system and published hostnames agree. This probe
# verifies that the device can resolve its own .local hostname via mDNS, which is the
# primary discovery mechanism on the LAN. Failure is logged as a WARNING with IP-fallback
# guidance; it does NOT trigger a rollback (mDNS absence on a multicast-blocking network
# must not brick the device).
check_mdns_resolution() {
   local hostname fqdn out rc
   hostname="$(hostname 2>/dev/null || true)"
   if [ -z "${hostname}" ]; then
     printf '%s %s: WARN: cannot read hostname — skipping mDNS check\n' "$(ts)" "${PROG}" >&2
     return 0
   fi
   fqdn="${hostname}.local"
   if ! command -v avahi-resolve-host-name >/dev/null 2>&1; then
     printf '%s %s: WARN: avahi-resolve-host-name not found — mDNS resolution not testable\n' "$(ts)" "${PROG}" >&2
     return 0
   fi
   out="$(timeout 5 avahi-resolve-host-name "${fqdn}" 2>&1)"
   rc=$?
   if [ "${rc}" -eq 0 ]; then
     log "OK: mDNS self-resolution works (${fqdn})"
     return 0
   fi
   printf '%s %s: WARN: mDNS self-resolution failed for %s (rc=%d) — device may not be discoverable by .local hostname on the LAN; if the network blocks multicast, find the device by IP address instead\n' "$(ts)" "${PROG}" "${fqdn}" "${rc}" >&2
   return 0
}

# Step 6 — control-plane reachability over BOTH serving paths (task 15, SC3):
#   :80  — the browser front door (ceralive-button-ingress), which proxies to the
#          backend's fenced internal port. nginx is masked on these images.
#   :443 — the same front door, terminating TLS with the per-device certificate.
# While persistent storage is not ready and the backend is down, the storage
# status fallback (ceralive-data-diagnostic.socket) may hold :80 in place of the
# front door, so :80 answers with the status page and :443 does not answer.
# NON-FATAL by design, exactly like the mDNS probe: check_service_active already
# gates mark-good on the app being up, and the file header is emphatic that a
# can't-encode slot — not a UI/TLS hiccup — is what must roll a slot back. A
# front-door or cert transient must NOT brick a device whose backend is otherwise
# healthy, so a failure here WARNs with guidance and returns 0. -k on the 443
# probe accepts the per-device self-signed cert (SC3).
check_tls_endpoints() {
   if ! command -v "${CURL_BIN}" >/dev/null 2>&1; then
     printf '%s %s: WARN: %s not found — HTTP(S) control-plane probe skipped\n' "$(ts)" "${PROG}" "${CURL_BIN}" >&2
     return 0
   fi
   local code80 code443
   code80="$("${CURL_BIN}" -s -o /dev/null -w '%{http_code}' --max-time "${HTTP_PROBE_TIMEOUT}" \
              "http://127.0.0.1${HTTP_STATUS_PATH}" 2>/dev/null || echo 000)"
   code443="$("${CURL_BIN}" -ks -o /dev/null -w '%{http_code}' --max-time "${HTTP_PROBE_TIMEOUT}" \
               "https://127.0.0.1${HTTP_STATUS_PATH}" 2>/dev/null || echo 000)"
   if [ "${code80}" = "200" ] && [ "${code443}" = "200" ]; then
     log "OK: control plane reachable on :80 and :443 (browser front door) — both 200"
     return 0
   fi
   printf '%s %s: WARN: control-plane probe non-200 (http :80=%s, https :443=%s) — UI may be degraded; this does NOT block mark-good. Both ports go through the browser front door; if storage is not ready, the storage status fallback may hold :80 instead. Check ceralive.service, ceralive-button-ingress.service, ceralive-data-diagnostic.socket and ceralive-tls-firstboot.service\n' \
     "$(ts)" "${PROG}" "${code80}" "${code443}" >&2
   return 0
}

run_checks() {
   check_service_active   || return 1
   check_binary "${CERASTREAM_BIN}" || return 1
   check_binary "${SRTLA_SEND_BIN}" || return 1
   check_srt_reach
   check_mdns_resolution  || return 1
   check_tls_endpoints    || return 1
   return 0
}

marker_matches_boot() {
  [ -n "${BOOT_ID}" ] && [ -f "${MARKER}" ] &&
    grep -Fxq "boot-id ${BOOT_ID}" "${MARKER}"
}

data_ready_ok() {
  local helper="${CERALIVE_DATA_READY_BIN:-/usr/libexec/ceralive/ceralive-data-ready}"
  if [[ -e /etc/systemd/system/ceralive-data-ready.service && ! -x "$helper" ]]; then
    fail 'data readiness helper missing; slot left unconfirmed'
    return 1
  fi
  if [[ -x "$helper" ]]; then
    "$helper" || { fail 'persistent data is not ready; slot left unconfirmed'; return 1; }
  fi
}

# The last sample, right after the guards and right before RAUC: the invocation
# the wait approved, NRestarts still 0, active/running, inside CONFIRM_DEADLINE,
# and a pulse at most MAX_PULSE_AGE_SEC old.
#
# Guards that run longer than MAX_PULSE_AGE_SEC leave an older backend's pulse
# (every WatchdogUSec/2, 45 s on the 90 s drop-in) stale here, and repeating the
# guards would leave it stale again on every pass. So only this sample repeats,
# PROGRESS_POLL_SEC apart, until the main loop's next pulse arrives. Three things
# bound that wait. The pulse may not get older than WatchdogUSec/2 +
# MAX_PULSE_AGE_SEC: an app that misses its own pulse schedule has a stuck main
# loop, and it is refused there, well before its watchdog would kill it. The
# invocation and restart count may not change. CONFIRM_DEADLINE still holds. A
# frozen main loop never sends a fresh pulse, so it is never confirmed here; a
# live one is confirmed with a pulse at most PROGRESS_POLL_SEC old, at most
# WatchdogUSec/2 after the guards ended. The first stale sample is logged;
# repeats stay quiet unless one is refused, which logs its last reason.
final_sample() {
  local confirmed="$1" limit_us ok quiet=0
  while :; do
    LAST_FAIL=""
    ok=0
    FAIL_QUIET="${quiet}"
    check_service_active "${HEALTHCHECK_CONFIRM_ACTIVE_SEC}" pulse && ok=1
    FAIL_QUIET=0
    if (( ok )) && [[ "${SVC_INVOCATION}" == "${confirmed}" ]]; then
      if (( UPTIME_NOW >= CONFIRM_DEADLINE )); then
        fail "confirmation reached RAUC at ${UPTIME_NOW}s, past its ${CONFIRM_DEADLINE}s deadline — slot left unconfirmed"
        return 1
      fi
      return 0
    fi
    # Every refusal below first logs the reason a quiet sample held back.
    if (( SERVICE_FLAPPED || ! SERVICE_YOUNG )) ||
      [[ "${SVC_INVOCATION}" != "${confirmed}" ]]; then
      replay_quiet_fail "${quiet}"
      fail "${CERALIVE_SERVICE} changed after the confirmation wait — slot left unconfirmed"
      return 1
    fi
    # Young with the same invocation and its window served: the pulse is stale.
    if (( SVC_PULSE_AGE_US < 0 || SVC_WATCHDOG_US <= 0 )); then
      replay_quiet_fail "${quiet}"
      fail "${CERALIVE_SERVICE} watchdog interval or pulse unreadable after the guards — slot left unconfirmed"
      return 1
    fi
    limit_us=$(( SVC_WATCHDOG_US / 2 + MAX_PULSE_AGE_SEC * 1000000 ))
    if (( SVC_PULSE_AGE_US > limit_us )); then
      replay_quiet_fail "${quiet}"
      fail "${CERALIVE_SERVICE} missed its watchdog pulse: last one $(( SVC_PULSE_AGE_US / 1000000 ))s ago, due every $(( SVC_WATCHDOG_US / 2000000 ))s — main loop not progressing"
      return 1
    fi
    if (( UPTIME_NOW >= CONFIRM_DEADLINE )); then
      replay_quiet_fail "${quiet}"
      fail "${CERALIVE_SERVICE} not stable for confirmation in time — slot left unconfirmed"
      return 1
    fi
    (( quiet )) ||
      log "pulse went stale while the guards ran ($(( SVC_PULSE_AGE_US / 1000000 ))s); waiting for the app's next one, guards not repeated"
    quiet=1
    "${SLEEP_BIN}" "${PROGRESS_POLL_SEC}"
  done
}

replay_quiet_fail() {
  if (( $1 )) && [[ -n "${LAST_FAIL}" ]]; then
    fail "${LAST_FAIL}"
  fi
  return 0
}

# The first app invocation confirmed in a boot stays the one slot-sync and
# kernel staging trust: a later confirmation in the same boot (a no-op rerun, a
# receipt refresh after a package change, or a rerun after a manual RAUC install
# deleted the /data marker) never names a restarted app. It is kept in /run, apart
# from the marker, and read here, before the final sample, so the read stays
# inside the confirmation window. Sets PINNED, empty for the first confirmation.
# Refuses whenever it cannot tell: an unreadable or malformed pin, or no pin for
# this boot while the marker names this boot or cannot be read. A pin from
# another boot (only if /run outlived a reboot) says nothing about this one.
resolve_pinned_invocation() {
  local content="" rc=0 pattern
  pattern=$'^boot-id ([0-9a-f-]{36})\ninvocation ([0-9a-f]{32})$'
  PINNED=""
  if [[ -e "${PIN}" ]]; then
    if ! content="$(<"${PIN}")" || [[ ! "${content}" =~ ${pattern} ]]; then
      fail "first confirmed invocation (${PIN}) unreadable or malformed — not confirming again"
      return 1
    fi
    if [[ "${BASH_REMATCH[1]}" == "${BOOT_ID}" ]]; then
      PINNED="${BASH_REMATCH[2]}"
      return 0
    fi
  fi
  [[ -e "${MARKER}" ]] || return 0
  grep -Fxq "boot-id ${BOOT_ID}" "${MARKER}" 2>/dev/null || rc=$?
  (( rc == 1 )) && return 0
  if (( rc == 0 )); then
    fail "marker names this boot but its first confirmed invocation (${PIN}) is gone — not confirming again"
  else
    fail "marker ${MARKER} unreadable — cannot tell whether this boot was confirmed; slot left unconfirmed"
  fi
  return 1
}

mark_good() {
  # Wait first: everything below is re-validated after the wait, right before
  # RAUC, so storage or dpkg state that changes during it still refuses. Then
  # the last sample (final_sample) needs a fresh pulse from the same invocation.
  local assessed confirmed slot build_id status_sha
  assessed="$(sed -n 's/^invocation //p' "${ASSESSMENT}" 2>/dev/null | head -n1)"
  set_confirm_deadline || return 1
  wait_confirmable "${assessed}" || return 1
  confirmed="${SVC_INVOCATION}"
  grep -Fxq "${BOOT_ID}" "${ASSESSMENT}" 2>/dev/null || {
    fail 'the assessment for this boot is gone — slot left unconfirmed'
    return 1
  }
  data_ready_ok || return 1
  partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || return 1
  if [[ "${KERNEL_CONFIRM_PENDING:-0}" == 1 ]]; then
    kernel_running_identity_matches || { fail 'kernel identity mismatch'; return 1; }
  fi
  if ! slot="$(boot_slot)" || ! build_id="$(current_build_id)" ||
    ! status_sha="$(sha256sum "${DPKG_STATUS_FILE}" | cut -d' ' -f1)"; then
    fail 'cannot establish slot, image build or dpkg status digest'
    return 1
  fi
  if ! command -v "${RAUC_BIN}" >/dev/null 2>&1; then
    fail "rauc ('${RAUC_BIN}') not found — cannot mark the slot good"
    return 1
  fi
  resolve_pinned_invocation || return 1
  # Stage and flush all records before resetting the attempt budget. Only
  # publish them after RAUC succeeds: a reader must never see a false pass.
  local marker="${MARKER}.tmp.$$" healthy="${HEALTHY_STATE_FILE}.tmp.$$" pin="${PIN}.tmp.$$"
  local invocation="${PINNED:-${confirmed}}"
  if ! { [[ ! -d "${MARKER}" && ! -d "${HEALTHY_STATE_FILE}" && ! -d "${PIN}" ]] &&
    mkdir -p "$(dirname "${MARKER}")" "$(dirname "${PIN}")" &&
    printf 'boot-id %s\ninvocation %s\n' "${BOOT_ID}" "${invocation}" >"${pin}" &&
    printf 'marked-good %s\nboot-id %s\ninvocation %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${BOOT_ID}" "${invocation}" >"${marker}" &&
    sync "${pin}" "${marker}" && stage_healthy_state "${slot}" "${build_id}" "${status_sha}"; }; then
    rm -f "${pin}" "${marker}" "${healthy}"
    fail 'cannot record boot health — slot left unconfirmed'
    return 1
  fi
  if ! final_sample "${confirmed}"; then
    rm -f "${pin}" "${marker}" "${healthy}"
    return 1
  fi
  log "all health checks passed — calling '${RAUC_BIN} status mark-good'"
  if ! "${RAUC_BIN}" status mark-good; then
    rm -f "${pin}" "${marker}" "${healthy}"
    fail "'${RAUC_BIN} status mark-good' failed — slot left unconfirmed"
    return 1
  fi
  if ! { mv -fT "${pin}" "${PIN}" && mv -fT "${marker}" "${MARKER}" &&
    mv -fT "${healthy}" "${HEALTHY_STATE_FILE}"; }; then
    rm -f "${pin}" "${marker}" "${healthy}"
    fail 'slot marked good but confirmation records could not be published'
    return 1
  fi
  kernel_confirm_boot || { fail 'kernel confirmation persistence failed'; return 1; }
  log "slot marked good; wrote idempotency marker ${MARKER} and ${HEALTHY_STATE_FILE}"
  return 0
}

record_assessment() {
  local temporary="${ASSESSMENT}.tmp.$$"
  if mkdir -p "$(dirname "${ASSESSMENT}")" &&
    printf '%s\ninvocation %s\n' "${BOOT_ID}" "${SVC_INVOCATION}" >"${temporary}" &&
    mv -f "${temporary}" "${ASSESSMENT}"; then
    return 0
  fi
  rm -f "${temporary}"
  fail 'cannot record successful boot assessment'
  return 1
}

main() {
  # Never retain a passed verdict across a later failed assessment.
  if [[ "${1:-}" != --mark-good ]]; then
    rm -f "${ASSESSMENT}" || exit 1
  fi
   data_ready_ok || exit 1
   partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || exit 1
  load_conf
  enforce_limits

  if ! BOOT_ID="$(cat "${BOOT_ID_FILE}")" ||
    [[ ! ${BOOT_ID} =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
    fail "cannot establish current boot identity — slot left unconfirmed"
    exit 1
  fi
  if [[ "${1:-}" == --mark-good ]] && ! grep -Fxq "${BOOT_ID}" "${ASSESSMENT}" 2>/dev/null; then
    fail 'no successful assessment for this boot — slot left unconfirmed'
    exit 1
  fi
  if ! kernel_load_state "${CERALIVE_UPDATE_STATE_DIR:-${HEALTHY_STATE_FILE%/*}}"; then
    fail 'invalid kernel state'
    exit 1
  fi
  if [[ -n "${KERNEL_STATE}" ]]; then
    local kernel_slot
    kernel_slot="$(boot_slot)" &&
      kernel_reconcile_boot "${kernel_slot}" "${BOOT_ID}" || {
        fail 'kernel identity or reconciliation failed; slot left unconfirmed'
        exit 1
      }
  fi
  if marker_matches_boot && healthy_state_matches_boot; then
    kernel_confirm_boot || { fail 'kernel confirmation persistence failed'; exit 1; }
    [[ "${1:-}" == --mark-good ]] || record_assessment || exit 1
    log "marker ${MARKER} matches this boot — already confirmed good; no-op"
    exit 0
  fi
  if marker_matches_boot; then
    log "marker ${MARKER} names this boot but the healthy state does not match it — re-verifying current slot"
  elif [ -e "${MARKER}" ]; then
    log "marker ${MARKER} belongs to an earlier boot — re-verifying current slot"
  fi

  # The confirmation unit enters this phase only after boot-complete.target.
  # Reuse the boot identity and receipt handling without repeating the probes.
  if [[ "${1:-}" == --mark-good ]]; then
    mark_good
    exit $?
  fi

  # Boot uptime, not the wall clock: chrony may step the clock mid-assessment.
  # A young app may run past the deadline until its stable window has elapsed.
  local deadline window_deadline attempt=0
  read_uptime || { fail 'boot uptime unreadable — slot left unconfirmed'; exit 1; }
  deadline=$(( UPTIME_NOW + HEALTHCHECK_TIMEOUT ))
  window_deadline=$(( deadline + HEALTHCHECK_MIN_ACTIVE_SEC ))

  while :; do
    attempt=$(( attempt + 1 ))
    log "streaming healthcheck attempt #${attempt} (deadline in $(( deadline - UPTIME_NOW ))s)"
   if run_checks; then
        partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || exit 1
      record_assessment || exit 1
      log "all health checks passed — ready for boot completion"
      exit 0
    fi
    if (( SERVICE_FLAPPED )); then
      fail "${CERALIVE_SERVICE} restarted during this boot — NOT calling mark-good; the boot attempt remains spent"
      exit 1
    fi
    read_uptime || { fail 'boot uptime unreadable — slot left unconfirmed'; exit 1; }
    if (( UPTIME_NOW >= window_deadline )) ||
      { (( UPTIME_NOW >= deadline )) && (( SERVICE_YOUNG == 0 )); }; then
      fail "streaming health NOT reached within ${HEALTHCHECK_TIMEOUT}s — NOT calling mark-good; the boot attempt remains spent"
      exit 1
    fi
    log "retrying in ${HEALTHCHECK_RETRY_INTERVAL}s..."
    "${SLEEP_BIN}" "${HEALTHCHECK_RETRY_INTERVAL}"
  done
}

if [[ "${1:-}" == --partlabel-guard ]]; then
  partlabel_guard
else
  main "$@"
fi
